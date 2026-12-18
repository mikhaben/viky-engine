use std::collections::BTreeMap;
use std::ptr;

use super::abi::*;
use super::registry::Slot;
use super::{decode, ve_stt_close, ve_stt_create, ve_stt_encode_audio, ve_stt_form_body};
use super::{ve_stt_release, ve_stt_release_bytes, ve_stt_step};
use crate::abi::*;

const HEADER: &str = include_str!("../../../../../Bindings/Swift/Headers/VikyRecognition.h");

type Timings = Vec<(String, f64, f64)>;

struct Step {
    status: i32,
    tags: Vec<u32>,
    operations: Vec<u64>,
    texts: Vec<Option<String>>,
    failures: Vec<Option<(String, u32)>>,
    transcripts: Vec<Option<(String, u32)>>,
    words: Vec<Option<Timings>>,
}

impl Step {
    fn take(status: i32, batch: &mut VeRecognitionBatch) -> Self {
        let effects = if batch.count == 0 {
            &[][..]
        } else {
            let count = usize::try_from(batch.count).expect("the batch fits memory");
            unsafe { std::slice::from_raw_parts(batch.effects, count) }
        };
        let step = Self {
            status,
            tags: effects.iter().map(|effect| effect.tag).collect(),
            operations: effects.iter().map(|effect| effect.operation).collect(),
            texts: effects.iter().map(|effect| string(effect.text)).collect(),
            failures: effects
                .iter()
                .map(|effect| {
                    let failure = unsafe { effect.failure.as_ref() }?;
                    Some((string(failure.code)?, failure.kind))
                })
                .collect(),
            transcripts: effects
                .iter()
                .map(|effect| {
                    let transcript = unsafe { effect.transcript.as_ref() }?;
                    Some((string(transcript.text)?, transcript.state))
                })
                .collect(),
            words: effects
                .iter()
                .map(|effect| timings(unsafe { effect.transcript.as_ref() }?))
                .collect(),
        };
        unsafe {
            ve_stt_release(batch);
            ve_stt_release(batch);
        }
        assert!(batch.storage.is_null());
        step
    }
}

fn timings(transcript: &VeTranscript) -> Option<Timings> {
    if transcript.has_words == 0 {
        return None;
    }
    unsafe { crate::decode::span(transcript.words, transcript.word_count) }
        .expect("the bridge wrote a valid word span")
        .iter()
        .map(|word| Some((string(word.word)?, word.start, word.end)))
        .collect()
}

fn string(raw: VeText) -> Option<String> {
    unsafe { crate::decode::optional_text(raw) }.expect("the bridge wrote valid text")
}

fn text(value: &str) -> VeText {
    VeText {
        data: value.as_ptr(),
        count: value.len() as u64,
        present: 1,
        reserved: 0,
    }
}

fn samples(values: &[f32]) -> VeSamples {
    VeSamples {
        data: values.as_ptr(),
        count: values.len() as u64,
    }
}

fn config(take: u32, engine: u32) -> VeRecognitionConfig {
    VeRecognitionConfig {
        abi_revision: VE_ABI_REVISION,
        take,
        engine,
        join: VE_STT_JOIN_SINGLE_SPACE,
        compress: 0,
        credential_available: 1,
        detector_qualified: 0,
        reserved: 0,
        sample_rate: 16_000.0,
        samples: samples(&[]),
        hints: VeRecognitionHints {
            language: VeText::ABSENT,
            context: text(""),
            terms: ptr::null(),
            term_count: 0,
        },
        languages: VeRecognitionLanguages {
            codes: ptr::null(),
            code_count: 0,
            has_codes: 0,
            reserved: 0,
            default_code: VeText::ABSENT,
        },
        base_url: VeText::ABSENT,
        model: VeText::ABSENT,
        detector: VeText::ABSENT,
        descriptor: ptr::null(),
    }
}

fn input(tag: u32) -> VeRecognitionInput {
    VeRecognitionInput {
        tag,
        evidence: VE_STT_EVIDENCE_UNAVAILABLE,
        part: 0,
        number: 0,
        operation: 0,
        count: 0,
        jitter: 0.0,
        samples: samples(&[]),
        decode: ptr::null(),
        failure: ptr::null(),
        text: VeText::ABSENT,
        bytes: ptr::null(),
        byte_count: 0,
    }
}

fn create(config: &VeRecognitionConfig) -> (u64, Step) {
    let mut take = u64::MAX;
    let mut batch = VeRecognitionBatch::EMPTY;
    let status = unsafe { ve_stt_create(config, &raw mut take, &raw mut batch) };
    (take, Step::take(status, &mut batch))
}

fn step(take: u64, input: &VeRecognitionInput) -> Step {
    let mut batch = VeRecognitionBatch::EMPTY;
    let status = unsafe { ve_stt_step(take, input, &raw mut batch) };
    Step::take(status, &mut batch)
}

fn decoded(words: &[(&str, f32)]) -> (Vec<VeRecognitionWord>, String) {
    let records = words
        .iter()
        .enumerate()
        .map(|(index, (word, confidence))| VeRecognitionWord {
            text: text(word),
            start: index as f64 * 0.5,
            end: 0.0,
            has_end: 0,
            has_confidence: 1,
            confidence: *confidence,
            reserved: 0,
        })
        .collect();
    let spoken: Vec<&str> = words.iter().map(|(word, _)| *word).collect();
    (records, spoken.join(" "))
}

fn decode_record(words: &[VeRecognitionWord], spoken: &str) -> VeRecognitionDecode {
    VeRecognitionDecode {
        text: text(spoken),
        language: VeText::ABSENT,
        words: words.as_ptr(),
        word_count: words.len() as u64,
        textless_spans: ptr::null(),
        textless_span_count: 0,
        has_words: 1,
        has_textless_spans: 0,
        has_confidence: 1,
        confidence: 0.8,
    }
}

#[test]
fn header_constants_match_rust() {
    let header: BTreeMap<String, i64> = HEADER
        .lines()
        .filter_map(|line| {
            let mut parts = line.strip_prefix("#define VE_")?.split_whitespace();
            let name = parts.next()?;
            let value = parts.next()?.trim_end_matches('u').parse().ok()?;
            Some((format!("VE_{name}"), value))
        })
        .collect();
    let rust: BTreeMap<String, i64> = RECOGNITION_CONSTANTS
        .iter()
        .map(|(name, value)| ((*name).to_owned(), *value))
        .collect();
    assert_eq!(header, rust);
}

#[test]
fn header_layouts_match_rust() {
    macro_rules! layouts {
        ($($record:ident),+ $(,)?) => {
            BTreeMap::from([$((
                stringify!($record).to_owned(),
                (size_of::<$record>(), align_of::<$record>()),
            )),+])
        };
    }
    let rust = layouts![
        VeRecognitionHints,
        VeRecognitionLanguages,
        VeRecognitionDescriptor,
        VeRecognitionConfig,
        VeRecognitionWord,
        VeRecognitionSpan,
        VeRecognitionDecode,
        VeRecognitionInput,
        VeRecognitionField,
        VeRecognitionForm,
        VeRecognitionEffect,
        VeRecognitionBatch,
        VeRecognitionBytes,
    ];
    let header: BTreeMap<String, (usize, usize)> = HEADER
        .lines()
        .filter_map(|line| {
            let arguments = line.strip_prefix("VE_LAYOUT(")?.strip_suffix(");")?;
            let mut parts = arguments.split(", ");
            Some((
                parts.next()?.to_owned(),
                (parts.next()?.parse().ok()?, parts.next()?.parse().ok()?),
            ))
        })
        .collect();
    assert_eq!(header, rust);
}

#[test]
fn a_batch_take_crosses_the_boundary_once_and_its_handle_is_not_reused() {
    let audio = [0.5; 16_000];
    let parakeet = VeRecognitionConfig {
        samples: samples(&audio),
        ..config(VE_STT_TAKE_BATCH, VE_STT_ENGINE_PARAKEET)
    };
    let (take, started) = create(&parakeet);
    assert_eq!(started.status, VE_STATUS_OK);
    assert_eq!(started.tags, [VE_STT_EFFECT_DECODE]);

    let (words, spoken) = decoded(&[("hello", 0.9)]);
    let decode = decode_record(&words, &spoken);
    let answer = VeRecognitionInput {
        decode: &raw const decode,
        samples: samples(&audio),
        ..input(VE_STT_INPUT_DECODED)
    };
    let finished = step(take, &answer);
    assert_eq!(finished.tags, [VE_STT_EFFECT_FINISH]);
    assert_eq!(
        finished.transcripts,
        [Some(("hello".to_owned(), VE_TRANSCRIPT_FINAL))]
    );
    let late = step(take, &answer);
    assert_eq!((late.status, late.tags.len()), (VE_STATUS_CLOSED, 0));

    assert_eq!(ve_stt_close(take), VE_STATUS_OK);
    assert_eq!(ve_stt_close(take), VE_STATUS_STALE_HANDLE);
    assert_eq!(step(take, &answer).status, VE_STATUS_STALE_HANDLE);
    let (next, _) = create(&parakeet);
    assert_ne!(next, take);
    assert_eq!(ve_stt_close(next), VE_STATUS_OK);
}

#[test]
fn a_final_carries_word_timings_only_when_the_model_timed_every_word() {
    let audio = [0.5; 16_000];
    let (mut words, spoken) = decoded(&[("hello", 0.9), ("there", 0.9)]);
    let finish = |words: &[VeRecognitionWord]| {
        let (take, _) = create(&VeRecognitionConfig {
            samples: samples(&audio),
            ..config(VE_STT_TAKE_BATCH, VE_STT_ENGINE_PARAKEET)
        });
        let decode = decode_record(words, &spoken);
        let finished = step(
            take,
            &VeRecognitionInput {
                decode: &raw const decode,
                samples: samples(&audio),
                ..input(VE_STT_INPUT_DECODED)
            },
        );
        assert_eq!(ve_stt_close(take), VE_STATUS_OK);
        finished.words
    };
    (words[0].has_end, words[0].end) = (1, 0.4);
    assert_eq!(finish(&words), [None]);
    (words[1].has_end, words[1].end) = (1, 0.9);
    assert_eq!(
        finish(&words),
        [Some(vec![
            ("hello".to_owned(), 0.0, 0.4),
            ("there".to_owned(), 0.5, 0.9)
        ])]
    );
}

#[test]
fn each_word_keeps_its_own_score_across_the_boundary() {
    let enders = ["one.", "two.", "three.", "four.", "five.", "six."];
    for (low, locks) in [(3, false), (5, true)] {
        let (take, _) = create(&config(VE_STT_TAKE_STREAMING, VE_STT_ENGINE_PARAKEET));
        let scored: Vec<(&str, f32)> = enders
            .iter()
            .enumerate()
            .map(|(index, word)| (*word, if index == low { 0.2 } else { 0.9 }))
            .collect();
        let (words, spoken) = decoded(&scored);
        let decode = decode_record(&words, &spoken);
        let mut locked = None;
        for _ in 0..3 {
            let heard = step(
                take,
                &VeRecognitionInput {
                    count: 16_000,
                    ..input(VE_STT_INPUT_AUDIO)
                },
            );
            assert_eq!(heard.tags, [VE_STT_EFFECT_DECODE]);
            let folded = step(
                take,
                &VeRecognitionInput {
                    operation: heard.operations[0],
                    decode: &raw const decode,
                    ..input(VE_STT_INPUT_DECODED)
                },
            );
            locked = folded
                .transcripts
                .into_iter()
                .flatten()
                .find(|(_, state)| *state == VE_TRANSCRIPT_LOCKED);
        }
        let expected = locks.then(|| ("one. two. three. four.".to_owned(), VE_TRANSCRIPT_LOCKED));
        assert_eq!(locked, expected, "low score on word {low}");
        assert_eq!(ve_stt_close(take), VE_STATUS_OK);
    }
}

#[test]
fn a_rejected_take_names_the_reason_without_a_handle() {
    let (take, rejected) = create(&VeRecognitionConfig {
        sample_rate: 44_100.0,
        ..config(VE_STT_TAKE_STREAMING, VE_STT_ENGINE_PARAKEET)
    });
    assert_eq!(take, 0);
    assert_eq!(rejected.status, VE_STATUS_POLICY_REJECTED);
    assert_eq!(
        rejected.failures,
        [Some((
            "stt-sample-rate-mismatch".to_owned(),
            VE_FAILURE_RECOVERABLE
        ))]
    );
}

#[test]
fn a_cloud_take_is_admitted_only_at_rates_the_encoder_accepts() {
    let audio = [0.5; 1_000];
    let above = f64::from(u32::MAX) + 1.0;
    for (rate, admitted) in [
        (0.5, false),
        (1.0, true),
        (f64::from(u32::MAX), true),
        (above, false),
        (f64::NAN, false),
    ] {
        let (take, started) = create(&VeRecognitionConfig {
            sample_rate: rate,
            samples: samples(&audio),
            ..config(VE_STT_TAKE_CLOUD, VE_STT_ENGINE_XAI)
        });
        let mut encoded = VeRecognitionBytes::EMPTY;
        let encoding = unsafe {
            ve_stt_encode_audio(VE_STT_FORMAT_WAV, samples(&audio), rate, &raw mut encoded)
        };
        unsafe { ve_stt_release_bytes(&raw mut encoded) };
        if admitted {
            assert_eq!(
                (started.status, encoding),
                (VE_STATUS_OK, VE_STATUS_OK),
                "{rate}"
            );
            assert_eq!(ve_stt_close(take), VE_STATUS_OK);
        } else {
            assert_eq!(
                (take, started.status, encoding),
                (0, VE_STATUS_POLICY_REJECTED, VE_STATUS_INVALID_INPUT),
                "{rate}"
            );
            let reason = (
                "stt-sample-rate-mismatch".to_owned(),
                VE_FAILURE_RECOVERABLE,
            );
            assert_eq!(started.failures, [Some(reason)], "{rate}");
        }
    }
}

#[test]
fn malformed_records_are_refused_and_leave_the_take_usable() {
    let streaming = config(VE_STT_TAKE_STREAMING, VE_STT_ENGINE_PARAKEET);
    let newer = VeRecognitionConfig {
        abi_revision: VE_ABI_REVISION + 1,
        ..streaming
    };
    assert_eq!(create(&newer).1.status, VE_STATUS_INCOMPATIBLE_ABI);
    for malformed in [
        config(VE_STT_TAKE_STREAMING, VE_STT_ENGINE_COHERE),
        config(VE_STT_TAKE_CLOUD, VE_STT_ENGINE_OPENAI_COMPATIBLE),
        config(99, VE_STT_ENGINE_PARAKEET),
        VeRecognitionConfig {
            detector_qualified: 1,
            ..streaming
        },
    ] {
        let (take, refused) = create(&malformed);
        assert_eq!((take, refused.status), (0, VE_STATUS_INVALID_INPUT));
    }

    let (take, _) = create(&streaming);
    let unexplained_speech = VeRecognitionInput {
        evidence: VE_STT_EVIDENCE_SPEECH,
        ..input(VE_STT_INPUT_AUDIO)
    };
    for malformed in [
        input(VE_STT_INPUT_DECODED),
        input(VE_STT_INPUT_ENCODED),
        input(99),
        unexplained_speech,
    ] {
        assert_eq!(step(take, &malformed).status, VE_STATUS_INVALID_INPUT);
    }
    let cancelled = step(take, &input(VE_STT_INPUT_CANCEL));
    assert_eq!(cancelled.status, VE_STATUS_OK);
    assert_eq!(cancelled.tags, [VE_STT_EFFECT_FINISH]);
    assert_eq!(ve_stt_close(take), VE_STATUS_OK);
}

#[test]
fn a_panic_settles_the_take_once_and_poisons_it() {
    let streaming = config(VE_STT_TAKE_STREAMING, VE_STT_ENGINE_PARAKEET);
    let started = unsafe { decode::start(&streaming) }.expect("the records are valid");
    let (recognition, _) = started.expect("the take is admissible");
    let mut slot = Slot::new(recognition);

    let (status, settlement) = slot.run(|_| panic!("injected"));
    let settled = Step::take(status, &mut settlement.into_raw());
    assert_eq!(settled.status, VE_STATUS_POISONED);
    assert_eq!(settled.tags, [VE_STT_EFFECT_FINISH]);
    assert_eq!(
        settled.failures,
        [Some((
            "stt-recognition-poisoned".to_owned(),
            VE_FAILURE_FATAL
        ))]
    );

    let (status, silence) = slot.run(|_| Ok(Vec::new()));
    let silenced = Step::take(status, &mut silence.into_raw());
    assert_eq!(
        (silenced.status, silenced.tags.len()),
        (VE_STATUS_POISONED, 0)
    );
}

#[test]
fn a_custom_endpoint_request_leaves_without_any_secret() {
    let audio = [0.5; 16_000];
    let descriptor = VeRecognitionDescriptor {
        name: text("Custom"),
        language_field: text("language"),
        prompt_field: text("prompt"),
        vocabulary_field: VeText::ABSENT,
        prompt_character_limit: 0,
        vocabulary_limit: 0,
        upload_byte_ceiling: 0,
        segment_seconds: 600.0,
        vocabulary: VE_STT_VOCABULARY_PROMPT,
        has_prompt_character_limit: 0,
        has_vocabulary_limit: 0,
        has_upload_byte_ceiling: 0,
        requires_key: 1,
        reserved: 0,
    };
    let (take, started) = create(&VeRecognitionConfig {
        samples: samples(&audio),
        base_url: text("https://stt.example.test/v1"),
        model: text("m"),
        descriptor: &raw const descriptor,
        ..config(VE_STT_TAKE_CLOUD, VE_STT_ENGINE_OPENAI_COMPATIBLE)
    });
    assert_eq!(started.tags, [VE_STT_EFFECT_ENCODE]);
    let first = VeRecognitionInput {
        number: 1,
        count: 32_044,
        ..input(VE_STT_INPUT_ENCODED)
    };
    let sending = step(take, &first);
    assert_eq!(sending.tags, [VE_STT_EFFECT_SEND]);
    assert_eq!(
        sending.texts,
        [Some(
            "https://stt.example.test/v1/audio/transcriptions".to_owned()
        )]
    );
    let body = br#"{"text":"hello"}"#;
    let finished = step(
        take,
        &VeRecognitionInput {
            number: 1,
            bytes: body.as_ptr(),
            byte_count: body.len() as u64,
            ..input(VE_STT_INPUT_ACCEPTED)
        },
    );
    assert_eq!(finished.tags.last(), Some(&VE_STT_EFFECT_FINISH));
    assert_eq!(
        finished.transcripts.last(),
        Some(&Some(("hello".to_owned(), VE_TRANSCRIPT_FINAL)))
    );
    assert_eq!(ve_stt_close(take), VE_STATUS_OK);
}

#[test]
fn encoded_bytes_are_owned_until_released_once() {
    let mut encoded = VeRecognitionBytes::EMPTY;
    let status = unsafe {
        ve_stt_encode_audio(
            VE_STT_FORMAT_PCM16,
            samples(&[0.0, 1.0]),
            16_000.0,
            &raw mut encoded,
        )
    };
    assert_eq!(status, VE_STATUS_OK);

    let form = VeRecognitionForm {
        boundary: text("edge"),
        fields: ptr::null(),
        field_count: 0,
        audio: encoded.data,
        audio_count: encoded.count,
        format: VE_STT_FORMAT_PCM16,
        reserved: 0,
    };
    let mut body = VeRecognitionBytes::EMPTY;
    let status = unsafe { ve_stt_form_body(&raw const form, &raw mut body) };
    assert_eq!(status, VE_STATUS_OK);
    let count = usize::try_from(body.count).expect("the body fits memory");
    let sent = unsafe { std::slice::from_raw_parts(body.data, count) };
    assert!(sent.ends_with(b"\r\n\r\n\x00\x00\xff\x7f\r\n--edge--\r\n"));

    for bytes in [&raw mut encoded, &raw mut body] {
        unsafe {
            ve_stt_release_bytes(bytes);
            ve_stt_release_bytes(bytes);
            assert!((*bytes).storage.is_null());
        }
    }
    let status = unsafe {
        ve_stt_encode_audio(
            VE_STT_FORMAT_AAC,
            samples(&[0.0]),
            16_000.0,
            &raw mut encoded,
        )
    };
    assert_eq!(status, VE_STATUS_INVALID_INPUT);
}
