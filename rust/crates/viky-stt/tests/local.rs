#![forbid(unsafe_code)]

use viky_stt::{
    BatchStep, BatchTake, BlankRecovery, Completion, DecodeOutcome, DetectorId, Failure, Hints,
    HintsSnapshot, LanguageSupport, LocalEngine, NativeDecode, NativeWord, SpeechEvidence,
    TimeSpan, TimedWord, Transcript, code,
};

const RATE: f64 = 16_000.0;
const SECOND: usize = 16_000;

fn parakeet() -> LocalEngine {
    LocalEngine::Parakeet {
        languages: LanguageSupport::only(["en", "fr"]),
    }
}

fn cohere() -> LocalEngine {
    LocalEngine::Cohere {
        languages: LanguageSupport::only(["en", "fr"]).without_detection("en"),
    }
}

fn hints(language: Option<&str>, terms: &[&str]) -> HintsSnapshot {
    HintsSnapshot::freeze(&Hints {
        language: language.map(str::to_owned),
        context: String::new(),
        terms: terms.iter().map(|term| (*term).to_owned()).collect(),
    })
}

fn numbered_terms(count: usize) -> HintsSnapshot {
    HintsSnapshot::freeze(&Hints {
        terms: (0..count).map(|index| format!("term{index}")).collect(),
        ..Hints::default()
    })
}

fn text(text: &str) -> DecodeOutcome {
    DecodeOutcome::Decoded(NativeDecode {
        text: text.to_owned(),
        ..NativeDecode::default()
    })
}

fn blank_span(start_seconds: f64, end_seconds: f64) -> DecodeOutcome {
    DecodeOutcome::Decoded(NativeDecode {
        text: "kept".to_owned(),
        textless_spans: Some(vec![TimeSpan {
            start_seconds,
            end_seconds,
        }]),
        ..NativeDecode::default()
    })
}

fn start(engine: &LocalEngine, hints: &HintsSnapshot) -> BatchTake {
    BatchTake::start(engine, hints, SECOND, RATE, BlankRecovery::Unpromoted)
        .expect("the take is admissible")
        .0
}

fn settle(take: &mut BatchTake, outcome: DecodeOutcome) -> Completion {
    match take.on_decoded(outcome, &[0.5; SECOND], &SpeechEvidence::Unavailable) {
        BatchStep::Finish(completion) => completion,
        BatchStep::Decode(request) => panic!("the take asked to decode again: {request:?}"),
    }
}

fn transcribed(completion: Completion) -> Transcript {
    match completion {
        Completion::Transcribed(transcript) => transcript,
        other => panic!("the take did not transcribe: {other:?}"),
    }
}

fn failed(completion: Completion) -> Failure {
    match completion {
        Completion::Failed(failure) => failure,
        other => panic!("the take did not fail: {other:?}"),
    }
}

#[test]
fn each_family_receives_only_the_inputs_its_model_takes() {
    let request = |engine: &LocalEngine, hints: &HintsSnapshot| {
        BatchTake::start(engine, hints, SECOND, RATE, BlankRecovery::Unpromoted)
            .expect("the take is admissible")
            .1
    };
    let ukrainian = hints(Some("uk"), &["Voxtral"]);

    let parakeet = request(&parakeet(), &ukrainian);
    assert_eq!((parakeet.language, parakeet.prompt), (None, None));
    assert_eq!(parakeet.trailing_silence_samples, SECOND);

    let cohere = request(&cohere(), &ukrainian);
    assert_eq!(cohere.language.as_deref(), Some("en"));
    assert_eq!((cohere.prompt, cohere.trailing_silence_samples), (None, 0));

    let whisper = request(&LocalEngine::WhisperKit, &ukrainian);
    assert_eq!(whisper.language.as_deref(), Some("uk"));
    assert_eq!(
        whisper.prompt.as_deref(),
        Some("Привіт, як у тебе справи сьогодні? Voxtral")
    );
    assert_eq!(whisper.trailing_silence_samples, 0);
}

#[test]
fn inadmissible_audio_is_refused_before_the_model_runs() {
    let start = |samples: usize, rate: f64| {
        BatchTake::start(
            &parakeet(),
            &hints(None, &[]),
            samples,
            rate,
            BlankRecovery::Unpromoted,
        )
        .map(|(_, request)| request)
    };
    let short = start(4_799, RATE).expect_err("below the model minimum");
    assert_eq!(short.code, code::AUDIO_TOO_SHORT);
    assert!(start(4_800, RATE).is_ok());
    let mismatched = start(SECOND, 44_100.0).expect_err("the model takes 16 kHz");
    assert_eq!(mismatched.code, code::SAMPLE_RATE_MISMATCH);
}

#[test]
fn an_oversized_glossary_fails_parakeet_and_is_counted_for_cohere() {
    let start = |engine: &LocalEngine| {
        BatchTake::start(
            engine,
            &numbered_terms(201),
            SECOND,
            RATE,
            BlankRecovery::Unpromoted,
        )
        .map(|(take, _)| take.ignored_terms())
    };
    let failure = start(&parakeet()).expect_err("201 terms exceed the cap");
    assert_eq!(failure.code, code::VOCABULARY_TOO_LARGE);
    assert_eq!(start(&cohere()), Ok(1));
}

#[test]
fn the_final_is_corrected_and_keeps_the_scores_the_model_reported() {
    let mut take = start(&parakeet(), &hints(Some("fr"), &["Kokoro"]));
    let outcome = DecodeOutcome::Decoded(NativeDecode {
        text: " bonjour cocorro ".to_owned(),
        confidence: Some(0.75),
        ..NativeDecode::default()
    });
    let transcript = transcribed(settle(&mut take, outcome));
    assert_eq!(transcript.text, "bonjour Kokoro");
    assert_eq!(transcript.language.as_deref(), Some("fr"));
    assert_eq!(transcript.confidence, Some(0.75));

    let mut take = start(&cohere(), &hints(None, &[]));
    assert_eq!(
        transcribed(settle(&mut take, text("hello"))).confidence,
        None
    );
}

fn spoken(text: &str, words: &[(&str, f64, Option<f64>)]) -> DecodeOutcome {
    let words = words
        .iter()
        .map(|(text, start_seconds, end_seconds)| NativeWord {
            text: (*text).to_owned(),
            start_seconds: *start_seconds,
            end_seconds: *end_seconds,
            confidence: None,
        })
        .collect();
    DecodeOutcome::Decoded(NativeDecode {
        text: text.to_owned(),
        words: Some(words),
        ..NativeDecode::default()
    })
}

fn timed(text: &str, start_seconds: f64, end_seconds: f64) -> TimedWord {
    TimedWord {
        text: text.to_owned(),
        start_seconds,
        end_seconds,
    }
}

#[test]
fn a_corrected_term_spans_exactly_the_words_it_replaced() {
    let mut take = start(&parakeet(), &hints(None, &["Codex", "New York"]));
    let outcome = spoken(
        " ask code x, in new york now ",
        &[
            ("ask", 0.0, Some(0.2)),
            ("code", 0.25, Some(0.5)),
            ("x,", 0.5, Some(0.7)),
            ("in", 1.0, Some(1.1)),
            ("new", 1.25, Some(1.4)),
            ("york", 1.5, Some(1.9)),
            ("now", 2.0, Some(2.2)),
        ],
    );
    let transcript = transcribed(settle(&mut take, outcome));
    assert_eq!(transcript.text, "ask Codex, in New York now");
    assert_eq!(
        transcript.words,
        Some(vec![
            timed("ask", 0.0, 0.2),
            timed("Codex,", 0.25, 0.7),
            timed("in", 1.0, 1.1),
            timed("New", 1.25, 1.4),
            timed("York", 1.5, 1.9),
            timed("now", 2.0, 2.2),
        ])
    );
}

#[test]
fn incomplete_or_impossible_timings_are_withheld_and_never_filled_in() {
    let hear = |outcome: DecodeOutcome| {
        let mut take = start(&LocalEngine::WhisperKit, &hints(None, &[]));
        let transcript = transcribed(settle(&mut take, outcome));
        assert_eq!(transcript.text, "hello there");
        transcript.words
    };
    let there = |start: f64, end: Option<f64>| {
        spoken(
            "hello there",
            &[(" hello", 0.0, Some(0.4)), (" there", start, end)],
        )
    };
    assert_eq!(
        hear(there(0.5, Some(0.9))),
        Some(vec![timed("hello", 0.0, 0.4), timed("there", 0.5, 0.9)])
    );
    for withheld in [
        there(0.5, None),
        there(0.5, Some(0.4)),
        there(-0.5, Some(0.4)),
        there(f64::NAN, Some(0.9)),
        there(0.5, Some(f64::INFINITY)),
        spoken("hello there", &[("hello", 0.0, Some(0.4))]),
        spoken("hello there", &[]),
        text("hello there"),
    ] {
        let label = format!("{withheld:?}");
        assert_eq!(hear(withheld), None, "{label}");
    }
}

#[test]
fn a_prompted_decode_that_lost_audible_speech_runs_once_more_without_the_prompt() {
    let mut take = start(&LocalEngine::WhisperKit, &hints(Some("en"), &["Voxtral"]));
    let loud = vec![0.1; 3 * SECOND];
    let step = take.on_decoded(blank_span(1.0, 2.0), &loud, &SpeechEvidence::Unavailable);
    let BatchStep::Decode(retry) = step else {
        panic!("lost speech was accepted: {step:?}");
    };
    assert_eq!(retry.prompt, None);
    assert_eq!(retry.language.as_deref(), Some("en"));

    let step = take.on_decoded(blank_span(1.0, 2.0), &loud, &SpeechEvidence::Unavailable);
    assert!(matches!(
        step,
        BatchStep::Finish(Completion::Transcribed(transcript)) if transcript.text == "kept"
    ));
}

#[test]
fn only_an_audible_or_unmeasurable_textless_span_counts_as_lost() {
    let mut samples = vec![0.1; 2 * SECOND];
    samples.resize(4 * SECOND, 0.0);
    for (start_seconds, end_seconds, lost) in [
        (2.0, 4.0, false),
        (0.0, 2.0, true),
        (1.0, 3.0, true),
        (0.0, 0.0, true),
        (9.0, 12.0, true),
    ] {
        let mut take = start(&LocalEngine::WhisperKit, &hints(None, &["Voxtral"]));
        let step = take.on_decoded(
            blank_span(start_seconds, end_seconds),
            &samples,
            &SpeechEvidence::Unavailable,
        );
        assert_eq!(
            matches!(step, BatchStep::Decode(_)),
            lost,
            "{start_seconds}–{end_seconds}"
        );
    }
    let mut unprompted = start(&LocalEngine::WhisperKit, &hints(None, &[]));
    let step = unprompted.on_decoded(blank_span(0.0, 2.0), &samples, &SpeechEvidence::Unavailable);
    assert!(matches!(step, BatchStep::Finish(_)));
}

#[test]
fn a_transcript_that_repeats_the_prompt_is_not_speech() {
    let terms = ["SwiftUI", "Voxtral", "Kokoro", "Parakeet"];
    let hear = |terms: &[&str], spoken: &str| {
        let mut take = start(&LocalEngine::WhisperKit, &hints(None, terms));
        settle(&mut take, text(spoken))
    };
    let echo = failed(hear(&terms, "swiftui, voxtral, kokoro, parakeet"));
    assert_eq!(echo.code, code::PROMPT_ECHO);
    let genuine = "compare Kokoro with Parakeet please";
    assert_eq!(transcribed(hear(&terms, genuine)).text, genuine);
    let three = "SwiftUI, Voxtral, Kokoro";
    assert_eq!(transcribed(hear(&terms[..3], three)).text, three);
}

#[test]
fn a_blank_result_fails_only_on_qualified_speech() {
    let detector = DetectorId("fixture".to_owned());
    let hear = |recovery: BlankRecovery, evidence: SpeechEvidence, spoken: &str| {
        let (mut take, _) =
            BatchTake::start(&parakeet(), &hints(None, &[]), SECOND, RATE, recovery)
                .expect("the take is admissible");
        match take.on_decoded(text(spoken), &[0.5; SECOND], &evidence) {
            BatchStep::Finish(completion) => completion,
            BatchStep::Decode(request) => panic!("unexpected second decode: {request:?}"),
        }
    };
    let qualified = || BlankRecovery::Qualified {
        detector: detector.clone(),
    };
    let speech = || SpeechEvidence::Speech {
        detector: detector.clone(),
    };
    let silence = SpeechEvidence::NoSpeech {
        detector: detector.clone(),
    };
    assert_eq!(
        failed(hear(qualified(), speech(), "  ")).code,
        code::SUSPICIOUS_BLANK
    );
    assert_eq!(transcribed(hear(qualified(), speech(), "hi")).text, "hi");
    for (recovery, evidence) in [
        (BlankRecovery::Unpromoted, speech()),
        (qualified(), silence),
        (qualified(), SpeechEvidence::Unavailable),
        (qualified(), SpeechEvidence::LoudnessOnly { peak: 1.0 }),
    ] {
        let label = format!("{recovery:?} {evidence:?}");
        assert_eq!(
            transcribed(hear(recovery, evidence, "")).text,
            "",
            "{label}"
        );
    }
}

#[test]
fn a_model_failure_reaches_the_caller_unchanged() {
    let native = Failure::new("parakeet-transcribe-failed", "the model stopped");
    let mut take = start(&parakeet(), &hints(None, &[]));
    assert_eq!(
        failed(settle(&mut take, DecodeOutcome::Failed(native.clone()))),
        native
    );
    let mut take = start(&parakeet(), &hints(None, &[]));
    assert_eq!(
        failed(settle(&mut take, DecodeOutcome::Cancelled)).code,
        code::CANCELLED
    );
}
