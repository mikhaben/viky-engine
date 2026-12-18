#![forbid(unsafe_code)]

use std::collections::VecDeque;

#[path = "cloud/single_part.rs"]
mod single_part_cloud;

use viky_stt::{
    AttemptId, AttemptOutcome, AudioFormat, BlankRecovery, CloudEffect, CloudRoute, CloudTake,
    CloudTakeOptions, Completion, CredentialHeader, DetectorId, Failure, FormField, Hints,
    HintsSnapshot, HttpResponse, MAX_ATTEMPTS, MAX_CONCURRENT_SEGMENTS, SegmentOutcome,
    SpeechEvidence, Transcript, TranscriptState, UploadRequest, WireDescriptor, code, encode_pcm16,
    encode_wav, multipart_body, parse_retry_after, upload_timeout_seconds,
};

const RATE: f64 = 1_000.0;
const JITTER: f64 = 0.25;
const BASE: &str = "https://stt.example.test/v1";

struct Run {
    sends: Vec<(AttemptId, UploadRequest)>,
    waits: Vec<f64>,
    aborted: Vec<usize>,
    released: Vec<usize>,
    completion: Option<Completion>,
}

impl Run {
    fn attempts(&self, part: usize) -> usize {
        self.sends
            .iter()
            .filter(|(attempt, _)| attempt.part == part)
            .count()
    }

    fn transcript(&self) -> &Transcript {
        match &self.completion {
            Some(Completion::Transcribed(transcript)) => transcript,
            other => panic!("the take did not transcribe: {other:?}"),
        }
    }

    fn failure(&self) -> &Failure {
        match &self.completion {
            Some(Completion::Failed(failure)) => failure,
            other => panic!("the take did not fail: {other:?}"),
        }
    }

    fn failed_code(&self, part: usize) -> Option<&str> {
        let segments = self.transcript().segments.as_deref()?;
        match &segments.get(part)?.outcome {
            SegmentOutcome::Failed(failure) => Some(&failure.code),
            SegmentOutcome::Transcribed { .. } | SegmentOutcome::SkippedSilent => None,
        }
    }
}

fn snapshot(hints: &Hints) -> HintsSnapshot {
    HintsSnapshot::freeze(hints)
}

fn review_hints() -> Hints {
    Hints {
        language: Some("en".to_owned()),
        context: "A design review.".to_owned(),
        terms: vec!["SwiftUI".to_owned(), "Voxtral".to_owned()],
    }
}

fn options() -> CloudTakeOptions {
    CloudTakeOptions {
        credential_available: true,
        ..CloudTakeOptions::default()
    }
}

fn ten_second_parts() -> CloudRoute {
    let descriptor = WireDescriptor {
        segment_seconds: 10.0,
        ..WireDescriptor::custom()
    };
    CloudRoute::open_ai_compatible(descriptor, Some(BASE), "m").expect("the base URL is valid")
}

fn blocks(amplitudes: &[f32]) -> Vec<f32> {
    amplitudes
        .iter()
        .flat_map(|amplitude| {
            (0..9_500).map(move |index| match index {
                9_000.. => 0.0,
                _ if index % 2 == 0 => *amplitude,
                _ => -*amplitude,
            })
        })
        .collect()
}

fn transcribe(
    route: CloudRoute,
    hints: HintsSnapshot,
    samples: &[f32],
    options: CloudTakeOptions,
    evidence: &SpeechEvidence,
    mut answer: impl FnMut(AttemptId) -> AttemptOutcome,
) -> Run {
    let (mut take, effects) =
        CloudTake::start(route, hints, samples, RATE, options).expect("the take is admissible");
    let mut pending = VecDeque::from(effects);
    let mut run = Run {
        sends: Vec::new(),
        waits: Vec::new(),
        aborted: Vec::new(),
        released: Vec::new(),
        completion: None,
    };
    while let Some(effect) = pending.pop_front() {
        match effect {
            CloudEffect::Encode {
                attempt, samples, ..
            } => pending.extend(take.on_encoded(attempt, Ok(samples.len() as u64 * 2))),
            CloudEffect::Send {
                attempt, request, ..
            } => {
                run.sends.push((attempt, request));
                let outcome = answer(attempt);
                pending.extend(take.on_outcome(attempt, outcome, evidence, JITTER));
            }
            CloudEffect::Wait { attempt, seconds } => {
                run.waits.push(seconds);
                pending.extend(take.on_wait_elapsed(attempt));
            }
            CloudEffect::Abort { attempt } => run.aborted.push(attempt.part),
            CloudEffect::ReleasePayload { part } => run.released.push(part),
            CloudEffect::Finish(completion) => {
                assert!(run.completion.is_none(), "the take finished twice");
                run.completion = Some(completion);
            }
        }
    }
    run
}

fn parts(amplitudes: &[f32], answer: impl FnMut(AttemptId) -> AttemptOutcome) -> Run {
    transcribe(
        ten_second_parts(),
        snapshot(&Hints::default()),
        &blocks(amplitudes),
        options(),
        &SpeechEvidence::Unavailable,
        answer,
    )
}

fn spoken(attempt: AttemptId) -> AttemptOutcome {
    accepted(&format!(r#"{{"text":" p{} "}}"#, attempt.part))
}

fn accepted(body: &str) -> AttemptOutcome {
    AttemptOutcome::Accepted {
        body: body.as_bytes().to_vec(),
    }
}

fn answered(status: u16, retry_after: Option<&str>, body: &str) -> AttemptOutcome {
    AttemptOutcome::Response(HttpResponse {
        status,
        retry_after: retry_after.map(str::to_owned),
        received_at_unix_seconds: 0.0,
        body: body.as_bytes().to_vec(),
    })
}

fn field_pairs(fields: &[FormField]) -> Vec<(&str, &str)> {
    fields
        .iter()
        .map(|field| (field.name(), field.value()))
        .collect()
}

fn request(route: &CloudRoute, hints: &Hints) -> UploadRequest {
    route.request(&snapshot(hints), AudioFormat::Wav, true)
}

fn compatible(descriptor: WireDescriptor) -> CloudRoute {
    CloudRoute::open_ai_compatible(descriptor, None, "m").expect("the preset URL is valid")
}

#[test]
fn each_provider_receives_exactly_its_documented_fields() {
    let hints = review_hints();
    let primer = "Hello there, how's your day going so far?";
    let context = format!("{primer} A design review.");
    let full = format!("{context} SwiftUI, Voxtral");
    let custom = CloudRoute::open_ai_compatible(WireDescriptor::custom(), Some(BASE), "m")
        .expect("the base URL is valid");
    let eleven_labs = CloudRoute::eleven_labs(None).expect("the endpoint is valid");
    let xai = CloudRoute::xai().expect("the endpoint is valid");

    let cases = [
        (
            compatible(WireDescriptor::open_ai()),
            "https://api.openai.com/v1/audio/transcriptions",
            vec![
                ("model", "m"),
                ("languages[]", "en"),
                ("prompt", context.as_str()),
                ("keywords[]", "SwiftUI"),
                ("keywords[]", "Voxtral"),
            ],
        ),
        (
            compatible(WireDescriptor::groq()),
            "https://api.groq.com/openai/v1/audio/transcriptions",
            vec![
                ("model", "m"),
                ("language", "en"),
                ("prompt", full.as_str()),
            ],
        ),
        (
            compatible(WireDescriptor::mistral()),
            "https://api.mistral.ai/v1/audio/transcriptions",
            vec![
                ("model", "m"),
                ("language", "en"),
                ("context_bias", "SwiftUI"),
                ("context_bias", "Voxtral"),
            ],
        ),
        (
            compatible(WireDescriptor::open_router()),
            "https://openrouter.ai/api/v1/audio/transcriptions",
            vec![("model", "m"), ("language", "en")],
        ),
        (
            compatible(WireDescriptor::fireworks()),
            "https://api.fireworks.ai/inference/v1/audio/transcriptions",
            vec![
                ("model", "m"),
                ("language", "en"),
                ("prompt", full.as_str()),
            ],
        ),
        (
            custom,
            "https://stt.example.test/v1/audio/transcriptions",
            vec![
                ("model", "m"),
                ("language", "en"),
                ("prompt", full.as_str()),
            ],
        ),
        (
            eleven_labs,
            "https://api.elevenlabs.io/v1/speech-to-text",
            vec![
                ("model_id", "scribe_v2"),
                ("language_code", "en"),
                ("file_format", "pcm_s16le_16"),
                ("keyterms", "SwiftUI"),
                ("keyterms", "Voxtral"),
            ],
        ),
        (
            xai,
            "https://api.x.ai/v1/stt",
            vec![
                ("language", "en"),
                ("keyterm", "SwiftUI"),
                ("keyterm", "Voxtral"),
            ],
        ),
    ];
    for (route, url, fields) in cases {
        let request = request(&route, &hints);
        assert_eq!(request.endpoint.url(), url);
        assert_eq!(field_pairs(&request.fields), fields, "{}", route.name());
        let header = if route.name() == "ElevenLabs" {
            CredentialHeader::XiApiKey
        } else {
            CredentialHeader::AuthorizationBearer
        };
        assert_eq!(request.credential, Some(header), "{}", route.name());
    }
}

#[test]
fn an_unsupported_language_is_left_to_detection() {
    let hints = Hints {
        language: Some("uk".to_owned()),
        ..Hints::default()
    };
    let mistral = request(&compatible(WireDescriptor::mistral()), &hints);
    assert_eq!(field_pairs(&mistral.fields), [("model", "m")]);
    let groq = request(&compatible(WireDescriptor::groq()), &hints);
    assert_eq!(
        field_pairs(&groq.fields),
        [("model", "m"), ("language", "uk")]
    );
}

#[test]
fn repeated_terms_are_deduplicated_before_the_provider_cap() {
    let terms: Vec<String> = ["TERM1".to_owned(), " ".to_owned()]
        .into_iter()
        .chain((1..=150).map(|index| format!("term{index}")))
        .collect();
    let hints = Hints {
        terms,
        ..Hints::default()
    };
    let eleven_labs = CloudRoute::eleven_labs(Some("scribe_v3")).expect("the endpoint is valid");
    for (route, name) in [
        (compatible(WireDescriptor::mistral()), "context_bias"),
        (eleven_labs, "keyterms"),
        (CloudRoute::xai().expect("the endpoint is valid"), "keyterm"),
    ] {
        let request = request(&route, &hints);
        let sent: Vec<&str> = request
            .fields
            .iter()
            .filter(|field| field.name() == name)
            .map(FormField::value)
            .collect();
        assert_eq!(sent.len(), 100, "{name}");
        assert_eq!(sent.first(), Some(&"TERM1"), "{name}");
        assert_eq!(sent.last(), Some(&"term100"), "{name}");
    }
}

#[test]
fn keyterms_the_provider_rejects_never_reach_it() {
    let overlong = "a".repeat(51);
    let terms = [
        "SwiftUI",
        "swiftui",
        overlong.as_str(),
        "one two three four five six",
        "a[b",
        "Vo{xtral}",
        "Combine",
    ]
    .map(str::to_owned)
    .to_vec();
    let hints = Hints {
        terms,
        ..Hints::default()
    };
    let xai = CloudRoute::xai().expect("the endpoint is valid");
    assert_eq!(
        field_pairs(&request(&xai, &hints).fields),
        [("keyterm", "SwiftUI"), ("keyterm", "Combine")]
    );
}

#[test]
fn a_custom_endpoint_gains_the_transcription_path_exactly_once() {
    for (base, expected) in [
        (
            "https://api.example.com/v1/",
            "https://api.example.com/v1/audio/transcriptions",
        ),
        (
            "https://api.example.com/v1/audio/transcriptions/",
            "https://api.example.com/v1/audio/transcriptions",
        ),
        (
            "https://api.example.com/v1/Audio/Transcriptions",
            "https://api.example.com/v1/Audio/Transcriptions",
        ),
        (
            "HTTPS://api.example.com/v1",
            "https://api.example.com/v1/audio/transcriptions",
        ),
        (
            "http://localhost:8080",
            "http://localhost:8080/audio/transcriptions",
        ),
        (
            "https://x.example.com/d/audio/transcriptions?api-version=2026-01-01",
            "https://x.example.com/d/audio/transcriptions?api-version=2026-01-01",
        ),
    ] {
        let route = CloudRoute::open_ai_compatible(WireDescriptor::custom(), Some(base), "m")
            .expect("the base URL is valid");
        assert_eq!(route.endpoint().url(), expected);
    }
    for base in [
        "",
        "stt.example.com",
        "file:///tmp/a",
        "https://",
        "https://a b",
    ] {
        let failure = CloudRoute::open_ai_compatible(WireDescriptor::custom(), Some(base), "m")
            .expect_err("the base URL is not usable");
        assert_eq!(failure.code, code::INVALID_URL, "{base}");
    }
}

#[test]
fn only_a_self_hosted_endpoint_runs_without_a_key() {
    let keyless = CloudTakeOptions::default();
    let start = |route: CloudRoute| {
        CloudTake::start(
            route,
            snapshot(&Hints::default()),
            &[0.5; 1_000],
            16_000.0,
            keyless.clone(),
        )
    };
    for route in [
        compatible(WireDescriptor::groq()),
        CloudRoute::eleven_labs(None).expect("the endpoint is valid"),
        CloudRoute::xai().expect("the endpoint is valid"),
    ] {
        let failure = start(route).expect_err("a hosted provider needs a key");
        assert_eq!(failure.code, code::MISSING_API_KEY);
    }
    assert!(start(ten_second_parts()).is_ok());
    let request = ten_second_parts().request(&snapshot(&Hints::default()), AudioFormat::Wav, false);
    assert_eq!(request.credential, None);
}

#[test]
fn headerless_audio_at_another_rate_is_refused() {
    let route = CloudRoute::eleven_labs(None).expect("the endpoint is valid");
    let failure = CloudTake::start(
        route,
        snapshot(&Hints::default()),
        &[0.5; 1_000],
        44_100.0,
        options(),
    )
    .expect_err("the declared PCM rate is 16 kHz");
    assert_eq!(failure.code, code::SAMPLE_RATE_MISMATCH);
    assert!(failure.message.contains("16000"));
    assert!(failure.message.contains("44100"));
}

#[test]
fn a_rate_no_upload_can_declare_is_refused_before_anything_is_encoded() {
    let begin = |rate: f64| {
        CloudTake::start(
            ten_second_parts(),
            snapshot(&Hints::default()),
            &[0.5; 1_000],
            rate,
            options(),
        )
        .map(|(_, effects)| effects.len())
    };
    let above = f64::from(u32::MAX) + 1.0;
    for rate in [0.0, 0.5, -16_000.0, above, f64::INFINITY, f64::NAN] {
        let failure = begin(rate).expect_err("the rate does not fit a WAV header");
        assert_eq!(failure.code, code::SAMPLE_RATE_MISMATCH, "{rate}");
        assert!(
            failure.message.contains("from 1 to 4294967295 Hz"),
            "{rate}"
        );
        assert!(failure.message.contains(&format!("at {rate} Hz")), "{rate}");
    }
    for rate in [1.0, 44_100.0, f64::from(u32::MAX)] {
        assert!(begin(rate).is_ok(), "{rate}");
    }
}

#[test]
fn parts_join_in_take_order_and_at_most_four_are_in_flight() {
    let samples = blocks(&[0.1, 0.2, 0.3, 0.4, 0.5, 0.6]);
    let (mut take, effects) = CloudTake::start(
        ten_second_parts(),
        snapshot(&Hints::default()),
        &samples,
        RATE,
        options(),
    )
    .expect("the take is admissible");
    let started: Vec<AttemptId> = effects
        .iter()
        .filter_map(|effect| match effect {
            CloudEffect::Encode { attempt, .. } => Some(*attempt),
            _ => None,
        })
        .collect();
    assert_eq!(started.len(), MAX_CONCURRENT_SEGMENTS);

    let mut in_flight = started;
    let mut completion = None;
    while let Some(attempt) = in_flight.pop() {
        take.on_encoded(attempt, Ok(1));
        for effect in take.on_outcome(attempt, spoken(attempt), &SpeechEvidence::Unavailable, 0.0) {
            match effect {
                CloudEffect::Encode { attempt, .. } => in_flight.push(attempt),
                CloudEffect::Finish(finished) => completion = Some(finished),
                _ => {}
            }
        }
        assert!(in_flight.len() <= MAX_CONCURRENT_SEGMENTS);
    }
    let Some(Completion::Transcribed(transcript)) = completion else {
        panic!("the take did not transcribe");
    };
    assert_eq!(transcript.text, "p0 p1 p2 p3 p4 p5");
}

#[test]
fn queued_and_retried_parts_keep_the_hints_frozen_at_the_start() {
    let mut hints = Hints {
        language: Some("fr".to_owned()),
        context: String::new(),
        terms: vec!["Voxtral".to_owned()],
    };
    let frozen = snapshot(&hints);
    let run = transcribe(
        ten_second_parts(),
        frozen,
        &blocks(&[0.1, 0.2, 0.3, 0.4, 0.5]),
        options(),
        &SpeechEvidence::Unavailable,
        |attempt| {
            hints.language = Some("es".to_owned());
            hints.terms = vec!["Rewritten".to_owned()];
            if attempt == (AttemptId { part: 0, number: 1 }) {
                answered(503, None, "")
            } else {
                spoken(attempt)
            }
        },
    );
    assert_eq!(run.sends.len(), 6);
    for (_, request) in &run.sends {
        assert_eq!(
            field_pairs(&request.fields),
            [
                ("model", "m"),
                ("language", "fr"),
                ("prompt", "Bonjour, comment se passe ta journée ? Voxtral"),
            ]
        );
    }
}

#[test]
fn conflicting_languages_keep_their_own_span_and_the_first_names_the_take() {
    let run = parts(&[0.1, 0.2, 0.3], |attempt| {
        accepted(
            [
                r#"{"text":"one"}"#,
                r#"{"text":"два","language":"uk"}"#,
                r#"{"text":"three","language":"en"}"#,
            ][attempt.part],
        )
    });
    let transcript = run.transcript();
    assert_eq!(transcript.text, "one два three");
    assert_eq!(transcript.language.as_deref(), Some("uk"));
    let languages: Vec<Option<&str>> = transcript
        .segments
        .iter()
        .flatten()
        .map(|segment| match &segment.outcome {
            SegmentOutcome::Transcribed { language, .. } => language.as_deref(),
            SegmentOutcome::Failed(_) | SegmentOutcome::SkippedSilent => None,
        })
        .collect();
    assert_eq!(languages, [None, Some("uk"), Some("en")]);
}

#[test]
fn a_transient_rejection_is_retried_with_backoff_until_the_last_attempt() {
    let run = parts(&[0.1, 0.2, 0.3], |attempt| match attempt.part {
        1 => answered(503, None, ""),
        _ => spoken(attempt),
    });
    assert_eq!(run.attempts(1), MAX_ATTEMPTS as usize);
    assert_eq!(run.waits, [5.25, 15.25]);
    assert_eq!(run.failed_code(1), Some("http-503"));
    assert_eq!(run.transcript().text, "p0 [untranscribed 0:09–0:18] p2");
}

#[test]
fn a_provider_wait_is_honoured_up_to_the_bound() {
    for (retry_after, waits) in [
        ("3", vec![5.25]),
        ("20", vec![20.25]),
        ("60", vec![60.25]),
        ("60.5", vec![]),
    ] {
        let run = parts(&[0.1, 0.2], |attempt| {
            match (attempt.part, attempt.number) {
                (1, 1) => answered(429, Some(retry_after), ""),
                _ => spoken(attempt),
            }
        });
        assert_eq!(run.waits, waits, "Retry-After: {retry_after}");
        let expected = waits.is_empty().then_some("http-429");
        assert_eq!(run.failed_code(1), expected, "Retry-After: {retry_after}");
    }
}

#[test]
fn an_attempt_that_may_have_reached_the_provider_is_never_replayed() {
    let refused_in_transit = Failure {
        retryable: Some(true),
        ..Failure::new(code::NETWORK, "dropped")
    };
    let lost = AttemptOutcome::ConnectionLost {
        detail: "reset".to_owned(),
    };
    for (outcome, expected) in [
        (lost, code::NETWORK),
        (AttemptOutcome::TimedOut, code::TIMEOUT),
        (AttemptOutcome::Cancelled, code::CANCELLED),
        (AttemptOutcome::NotHttp, code::BAD_RESPONSE),
        (AttemptOutcome::Refused(refused_in_transit), code::NETWORK),
        (answered(302, None, ""), "http-302"),
        (answered(408, Some("10"), ""), "http-408"),
        (answered(500, Some("10"), ""), "http-500"),
        (answered(502, Some("10"), ""), "http-502"),
        (answered(504, Some("10"), ""), "http-504"),
        (accepted("<html>portal</html>"), code::BAD_RESPONSE),
        (
            accepted(r#"{"text":"p1","duration":01}"#),
            code::BAD_RESPONSE,
        ),
        (
            accepted(r#"{"text":"p1","duration":1.}"#),
            code::BAD_RESPONSE,
        ),
        (
            accepted(r#"{"text":"p1","duration":1e999}"#),
            code::BAD_RESPONSE,
        ),
    ] {
        let run = parts(&[0.1, 0.2, 0.3], |attempt| match attempt.part {
            1 => outcome.clone(),
            _ => spoken(attempt),
        });
        assert_eq!(run.attempts(1), 1, "{expected}");
        assert!(run.waits.is_empty(), "{expected}");
        assert_eq!(run.failed_code(1), Some(expected));
        assert_eq!(run.transcript().state, TranscriptState::Final);
        assert_eq!(run.transcript().text, "p0 [untranscribed 0:09–0:18] p2");
    }
}

#[test]
fn a_request_that_never_left_or_was_refused_as_transient_is_replayed() {
    let refused = Failure {
        retryable: Some(true),
        ..Failure::new("http-503", "busy")
    };
    let unsent = AttemptOutcome::NotSent {
        detail: "offline".to_owned(),
    };
    for outcome in [
        unsent,
        answered(498, None, ""),
        AttemptOutcome::Refused(refused),
    ] {
        let run = parts(&[0.1, 0.2], |attempt| {
            match (attempt.part, attempt.number) {
                (1, 1) => outcome.clone(),
                _ => spoken(attempt),
            }
        });
        assert_eq!(run.attempts(1), 2);
        assert_eq!(run.transcript().text, "p0 p1");
        assert_eq!(run.waits, [5.25]);
    }
}

#[test]
fn a_rejected_key_or_spent_quota_ends_the_take_and_names_the_part() {
    for (status, body, reason) in [
        (
            401,
            r#"{"error":{"message":"Incorrect API key provided"}}"#,
            "Incorrect API key provided",
        ),
        (
            429,
            r#"{"error":{"message":"Request failed","code":"insufficient_quota"}}"#,
            "Request failed",
        ),
    ] {
        let run = parts(&[0.1, 0.2, 0.3], |attempt| match attempt.part {
            1 => answered(status, None, body),
            _ => spoken(attempt),
        });
        let failure = run.failure();
        assert_eq!(failure.code, format!("http-{status}"));
        assert_eq!(
            failure.message,
            format!("Part 2 of 3 (0:09–0:18): {reason}")
        );
        assert_eq!(run.aborted, [2]);
        assert_eq!(run.waits, Vec::<f64>::new());
    }
}

#[test]
fn half_the_parts_may_fail_but_not_more() {
    let failing = |first_failure: usize| {
        parts(&[0.1, 0.2, 0.3, 0.4], move |attempt| {
            if attempt.part >= first_failure {
                answered(400, None, r#"{"message":"bad audio"}"#)
            } else {
                spoken(attempt)
            }
        })
    };
    assert_eq!(failing(2).failed_code(3), Some("http-400"));
    assert_eq!(
        failing(1).failure().message,
        "3 of 4 parts failed — part 2 (0:09–0:18): bad audio"
    );
}

#[test]
fn a_silent_part_is_skipped_without_a_request() {
    let run = parts(&[0.1, 0.001, 0.3], spoken);
    assert_eq!(run.attempts(1), 0);
    assert_eq!(run.transcript().text, "p0 p2");
    let segments = run.transcript().segments.as_deref().unwrap_or_default();
    assert_eq!(segments[1].outcome, SegmentOutcome::SkippedSilent);
}

#[test]
fn a_single_part_cloud_take_keeps_an_unsegmented_result() {
    let run = parts(&[0.1], |_| answered(503, None, ""));
    assert_eq!(run.sends.len(), 1);
    assert_eq!(run.failure().code, "http-503");
    assert_eq!(run.released, [0]);

    let run = parts(&[0.1], |_| {
        accepted(r#"{"text":"  hello there  ","language":"en"}"#)
    });
    let transcript = run.transcript();
    assert_eq!(transcript.text, "hello there");
    assert_eq!(transcript.language.as_deref(), Some("en"));
    assert_eq!(transcript.segments, None);
}

#[test]
fn only_qualified_speech_turns_a_blank_part_into_a_gap() {
    let detector = DetectorId("fixture".to_owned());
    let speech = SpeechEvidence::Speech {
        detector: detector.clone(),
    };
    let qualified = BlankRecovery::Qualified { detector };
    let other = SpeechEvidence::Speech {
        detector: DetectorId("energy".to_owned()),
    };
    for (recovery, evidence, gap) in [
        (&qualified, &speech, true),
        (&BlankRecovery::Unpromoted, &speech, false),
        (&qualified, &other, false),
        (
            &qualified,
            &SpeechEvidence::LoudnessOnly { peak: 0.9 },
            false,
        ),
        (&qualified, &SpeechEvidence::Unavailable, false),
    ] {
        let run = transcribe(
            ten_second_parts(),
            snapshot(&Hints::default()),
            &blocks(&[0.1, 0.2, 0.3]),
            CloudTakeOptions {
                blank_recovery: recovery.clone(),
                ..options()
            },
            evidence,
            |attempt| match attempt.part {
                1 => accepted(r#"{"text":"  "}"#),
                _ => spoken(attempt),
            },
        );
        let expected = gap.then_some(code::SUSPICIOUS_BLANK);
        assert_eq!(run.failed_code(1), expected, "{evidence:?}");
        assert_eq!(run.attempts(1), 1);
    }
}

#[test]
fn a_failed_compression_falls_back_to_wav() {
    let (mut take, effects) = CloudTake::start(
        compatible(WireDescriptor::groq()),
        snapshot(&Hints::default()),
        &vec![0.5; 8 * 16_000],
        16_000.0,
        CloudTakeOptions {
            compress: true,
            ..options()
        },
    )
    .expect("the take is admissible");
    let attempt = AttemptId { part: 0, number: 1 };
    let encode = |format| CloudEffect::Encode {
        attempt,
        samples: 0..8 * 16_000,
        format,
    };
    assert_eq!(effects, [encode(AudioFormat::AacM4a)]);
    let effects = take.on_encoded(attempt, Err("no encoder".to_owned()));
    assert_eq!(effects, [encode(AudioFormat::Wav)]);
    assert!(matches!(
        take.on_encoded(attempt, Ok(256_044)).as_slice(),
        [CloudEffect::Send { request, timeout_seconds: 47, .. }]
            if request.format == AudioFormat::Wav
    ));
}

#[test]
fn the_upload_ceiling_binds_to_the_byte_and_names_both_sizes() {
    let ceiling = 25 * 1024 * 1024;
    let encoded = |bytes: u64| {
        let (mut take, _) = CloudTake::start(
            compatible(WireDescriptor::groq()),
            snapshot(&Hints::default()),
            &[0.5; 16_000],
            16_000.0,
            options(),
        )
        .expect("the take is admissible");
        take.on_encoded(AttemptId { part: 0, number: 1 }, Ok(bytes))
    };
    assert!(matches!(
        encoded(ceiling).as_slice(),
        [CloudEffect::Send { .. }]
    ));
    let effects = encoded(ceiling + 1);
    let Some(CloudEffect::Finish(Completion::Failed(failure))) = effects.last() else {
        panic!("an oversized upload was not refused: {effects:?}");
    };
    assert_eq!(failure.code, code::UPLOAD_TOO_LARGE);
    assert!(failure.message.contains("26214400"));
    assert!(failure.message.contains("26214401"));
}

#[test]
fn cancelling_aborts_every_active_part_and_ignores_late_answers() {
    let (mut take, _) = CloudTake::start(
        ten_second_parts(),
        snapshot(&Hints::default()),
        &blocks(&[0.1, 0.2]),
        RATE,
        options(),
    )
    .expect("the take is admissible");
    let first = AttemptId { part: 0, number: 1 };
    let second = AttemptId { part: 1, number: 1 };
    take.on_encoded(first, Ok(1));
    assert_eq!(
        take.cancel(),
        [
            CloudEffect::Abort { attempt: first },
            CloudEffect::ReleasePayload { part: 0 },
            CloudEffect::Abort { attempt: second },
            CloudEffect::Finish(Completion::Cancelled),
        ]
    );
    assert!(
        take.on_outcome(first, spoken(first), &SpeechEvidence::Unavailable, 0.0)
            .is_empty()
    );
    assert!(take.cancel().is_empty());
}

#[test]
fn a_failure_never_carries_the_endpoint_credentials() {
    let secret_base = "https://user:fake-pass@stt.example.test/v1?key=fake-query";
    let route = CloudRoute::open_ai_compatible(WireDescriptor::custom(), Some(secret_base), "m")
        .expect("the base URL is valid");
    let shown = format!("{route:?}");
    let run = transcribe(
        route,
        snapshot(&Hints::default()),
        &blocks(&[0.1]),
        options(),
        &SpeechEvidence::Unavailable,
        |_| answered(500, None, ""),
    );
    let failure = run.failure();
    assert_eq!(
        failure.message,
        "https://stt.example.test/v1/audio/transcriptions is having trouble (HTTP 500)"
    );
    for text in [shown, format!("{failure:?}")] {
        assert!(!text.contains("fake-"), "{text}");
    }
}

#[test]
fn a_retry_header_is_read_as_seconds_or_as_a_date() {
    let received = 1_792_567_560.0;
    for (header, expected) in [
        ("7", Some(7.0)),
        (" 1.5 ", Some(1.5)),
        ("Wed, 21 Oct 2026 07:28:00 GMT", Some(120.0)),
        ("Wed, 21 Oct 2026 07:20:00 GMT", Some(0.0)),
        ("garbage", None),
        ("-5", None),
        ("", None),
    ] {
        assert_eq!(parse_retry_after(header, received), expected, "{header}");
    }
}

#[test]
fn the_upload_deadline_grows_with_the_payload_up_to_its_bound() {
    for (bytes, seconds) in [
        (0, 45),
        (100_000, 46),
        (2_300_000, 68),
        (1_000_000_000, 300),
    ] {
        assert_eq!(upload_timeout_seconds(bytes), seconds);
    }
}

#[test]
fn the_multipart_body_frames_fields_before_the_audio() {
    let hints = Hints {
        terms: vec!["one\r\nContent-Disposition: injected".to_owned()],
        ..Hints::default()
    };
    let xai = CloudRoute::xai().expect("the endpoint is valid");
    let body = multipart_body(
        "edge",
        &request(&xai, &hints).fields,
        AudioFormat::RawPcm16,
        b"\x01\x02",
    );
    let expected = b"--edge\r\nContent-Disposition: form-data; name=\"keyterm\"\r\n\r\n\
        one Content-Disposition: injected\r\n\
        --edge\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.pcm\"\r\n\
        Content-Type: application/octet-stream\r\n\r\n\x01\x02\r\n--edge--\r\n";
    assert_eq!(body, expected);
}

#[test]
fn samples_are_clamped_and_framed_as_mono_sixteen_bit_wav() {
    let levels: Vec<i16> = encode_pcm16(&[1.0, -1.0, 0.0, f32::NAN, 2.0])
        .as_chunks::<2>()
        .0
        .iter()
        .copied()
        .map(i16::from_le_bytes)
        .collect();
    assert_eq!(levels, [32_767, -32_767, 0, 0, 32_767]);

    let wav = encode_wav(&[0.0, 1.0], 16_000.0);
    let expected = b"RIFF\x28\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\
        \x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data\x04\x00\x00\x00\x00\x00\xff\x7f";
    assert_eq!(wav, expected);
}
