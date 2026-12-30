use viky_core::EngineFailure;
use viky_stt::{
    AttemptId, AttemptOutcome, AudioFormat, BatchTake, BlankRecovery, CloudRoute, CloudTake,
    CloudTakeOptions, DecodeOutcome, DetectorId, Failure, FormField, Hints, HintsSnapshot,
    JoinStyle, LanguageSupport, LocalEngine, NativeDecode, NativeWord, RealtimeTake,
    RealtimeTakeOptions, SpeechEvidence, StreamingTake, StreamingTakeOptions, TimeSpan,
    VocabularyChannel, WireDescriptor,
};

use super::abi::*;
use super::take::{Effect, Recognition, Reducer};
use crate::abi::VeText;
use crate::decode::{InvalidInput, failure, flag, optional_text, record, required_text, span};

pub(super) type Decoded<T> = Result<T, InvalidInput>;

pub(super) unsafe fn start(
    config: &VeRecognitionConfig,
) -> Decoded<Result<(Recognition, Vec<Effect>), Failure>> {
    let hints = unsafe { hints(&config.hints) }?;
    let samples = unsafe { span(config.samples.data, config.samples.count) }?;
    let languages = unsafe { languages(&config.languages) }?;
    let join = join(config.join)?;
    let detector = unsafe { optional_text(config.detector) }?.map(DetectorId);
    let blank_recovery = match (flag(config.detector_qualified)?, &detector) {
        (false, _) => BlankRecovery::Unpromoted,
        (true, Some(detector)) => BlankRecovery::Qualified {
            detector: detector.clone(),
        },
        (true, None) => return Err(InvalidInput),
    };
    let credential_available = flag(config.credential_available)?;
    let started = match config.take {
        VE_STT_TAKE_BATCH => {
            let engine = match config.engine {
                VE_STT_ENGINE_PARAKEET => LocalEngine::Parakeet { languages },
                VE_STT_ENGINE_WHISPER_KIT => LocalEngine::WhisperKit,
                VE_STT_ENGINE_COHERE => LocalEngine::Cohere { languages },
                VE_STT_ENGINE_COHERE_NANO => LocalEngine::CohereNano { languages },
                _ => return Err(InvalidInput),
            };
            let sample_count = samples.len();
            BatchTake::start(
                &engine,
                &hints,
                sample_count,
                config.sample_rate,
                blank_recovery,
            )
            .map(|(take, request)| {
                let first = Effect::decode(request, sample_count);
                (Reducer::Batch { take, sample_count }, vec![first])
            })
        }
        VE_STT_TAKE_STREAMING => {
            let start = match config.engine {
                VE_STT_ENGINE_PARAKEET => StreamingTake::start,
                VE_STT_ENGINE_COHERE_NANO => StreamingTake::start_cohere_nano,
                _ => return Err(InvalidInput),
            };
            let options = StreamingTakeOptions {
                languages,
                join,
                blank_recovery,
            };
            start(&hints, config.sample_rate, options)
                .map(|take| (Reducer::Streaming(take), Vec::new()))
        }
        VE_STT_TAKE_CLOUD => {
            let options = CloudTakeOptions {
                compress: flag(config.compress)?,
                credential_available,
                join,
                blank_recovery,
            };
            unsafe { route(config, languages) }?.and_then(|route| {
                CloudTake::start(route, hints, samples, config.sample_rate, options).map(
                    |(take, effects)| {
                        let effects = effects.into_iter().map(Effect::Cloud).collect();
                        (Reducer::Cloud(take), effects)
                    },
                )
            })
        }
        VE_STT_TAKE_REALTIME => {
            if config.engine != VE_STT_ENGINE_OPENAI_REALTIME {
                return Err(InvalidInput);
            }
            RealtimeTake::start(RealtimeTakeOptions {
                model: unsafe { required_text(config.model) }?,
                language: hints.language().map(str::to_owned),
                credential_available,
                join,
            })
            .map(|(take, effects)| {
                let effects = effects.into_iter().map(Effect::Realtime).collect();
                (Reducer::Realtime(take), effects)
            })
        }
        _ => return Err(InvalidInput),
    };
    Ok(started.map(|(reducer, effects)| (Recognition::new(reducer, detector), effects)))
}

unsafe fn route(
    config: &VeRecognitionConfig,
    languages: LanguageSupport,
) -> Decoded<Result<CloudRoute, Failure>> {
    let model = unsafe { optional_text(config.model) }?;
    match config.engine {
        VE_STT_ENGINE_OPENAI_COMPATIBLE => {
            let base_url = unsafe { required_text(config.base_url) }?;
            let raw = unsafe { record(config.descriptor) }?;
            let descriptor = unsafe { descriptor(raw, languages) }?;
            let model = model.ok_or(InvalidInput)?;
            Ok(CloudRoute::open_ai_compatible(
                descriptor,
                Some(&base_url),
                &model,
            ))
        }
        VE_STT_ENGINE_ELEVEN_LABS => Ok(CloudRoute::eleven_labs(model.as_deref())),
        VE_STT_ENGINE_XAI => Ok(CloudRoute::xai()),
        _ => Err(InvalidInput),
    }
}

unsafe fn descriptor(
    raw: &VeRecognitionDescriptor,
    languages: LanguageSupport,
) -> Decoded<WireDescriptor> {
    let vocabulary = match raw.vocabulary {
        VE_STT_VOCABULARY_PROMPT => VocabularyChannel::Prompt,
        VE_STT_VOCABULARY_REPEATED_FIELD => VocabularyChannel::RepeatedField {
            name: unsafe { required_text(raw.vocabulary_field) }?.into(),
            limit: optional_count(raw.has_vocabulary_limit, raw.vocabulary_limit)?,
        },
        VE_STT_VOCABULARY_UNSUPPORTED => VocabularyChannel::Unsupported,
        _ => return Err(InvalidInput),
    };
    Ok(WireDescriptor {
        name: unsafe { required_text(raw.name) }?.into(),
        base_url: None,
        language_field: unsafe { required_text(raw.language_field) }?.into(),
        languages,
        prompt_field: unsafe { optional_text(raw.prompt_field) }?.map(Into::into),
        prompt_character_limit: optional_count(
            raw.has_prompt_character_limit,
            raw.prompt_character_limit,
        )?,
        vocabulary,
        upload_byte_ceiling: flag(raw.has_upload_byte_ceiling)?.then_some(raw.upload_byte_ceiling),
        requires_key: flag(raw.requires_key)?,
        segment_seconds: raw.segment_seconds,
    })
}

unsafe fn hints(raw: &VeRecognitionHints) -> Decoded<HintsSnapshot> {
    Ok(HintsSnapshot::freeze(&Hints {
        language: unsafe { optional_text(raw.language) }?,
        context: unsafe { required_text(raw.context) }?,
        terms: unsafe { texts(raw.terms, raw.term_count) }?,
    }))
}

unsafe fn languages(raw: &VeRecognitionLanguages) -> Decoded<LanguageSupport> {
    let codes = unsafe { texts(raw.codes, raw.code_count) }?;
    let support = if flag(raw.has_codes)? {
        LanguageSupport::only(codes)
    } else {
        LanguageSupport::any()
    };
    Ok(match unsafe { optional_text(raw.default_code) }? {
        Some(code) => support.without_detection(&code),
        None => support,
    })
}

unsafe fn texts(data: *const VeText, count: u64) -> Decoded<Vec<String>> {
    unsafe { span(data, count) }?
        .iter()
        .map(|text| unsafe { required_text(*text) })
        .collect()
}

fn join(raw: u32) -> Decoded<JoinStyle> {
    match raw {
        VE_STT_JOIN_SINGLE_SPACE => Ok(JoinStyle::SingleSpace),
        VE_STT_JOIN_SCRIPT_AWARE => Ok(JoinStyle::ScriptAware),
        _ => Err(InvalidInput),
    }
}

fn optional_count(present: u32, value: u64) -> Decoded<Option<usize>> {
    flag(present)?.then(|| count(value)).transpose()
}

pub(super) fn count(raw: u64) -> Decoded<usize> {
    usize::try_from(raw)
        .ok()
        .filter(|count| *count <= isize::MAX as usize)
        .ok_or(InvalidInput)
}

pub(super) fn evidence(raw: u32, detector: Option<&DetectorId>) -> Decoded<SpeechEvidence> {
    match (raw, detector) {
        (VE_STT_EVIDENCE_UNAVAILABLE, _) => Ok(SpeechEvidence::Unavailable),
        (VE_STT_EVIDENCE_NO_SPEECH, Some(detector)) => Ok(SpeechEvidence::NoSpeech {
            detector: detector.clone(),
        }),
        (VE_STT_EVIDENCE_SPEECH, Some(detector)) => Ok(SpeechEvidence::Speech {
            detector: detector.clone(),
        }),
        _ => Err(InvalidInput),
    }
}

pub(super) fn attempt(raw: &VeRecognitionInput) -> Decoded<AttemptId> {
    Ok(AttemptId {
        part: usize::try_from(raw.part).map_err(|_| InvalidInput)?,
        number: raw.number,
    })
}

pub(super) unsafe fn decode_outcome(raw: &VeRecognitionInput) -> Decoded<DecodeOutcome> {
    match raw.tag {
        VE_STT_INPUT_DECODED => Ok(DecodeOutcome::Decoded(unsafe {
            native_decode(raw.decode)
        }?)),
        VE_STT_INPUT_DECODE_FAILED => Ok(DecodeOutcome::Failed(unsafe { native_failure(raw) }?)),
        VE_STT_INPUT_DECODE_CANCELLED => Ok(DecodeOutcome::Cancelled),
        _ => Err(InvalidInput),
    }
}

pub(super) unsafe fn attempt_outcome(raw: &VeRecognitionInput) -> Decoded<AttemptOutcome> {
    match raw.tag {
        VE_STT_INPUT_ACCEPTED => Ok(AttemptOutcome::Accepted {
            body: unsafe { bytes(raw) }?.to_vec(),
        }),
        VE_STT_INPUT_REFUSED => Ok(AttemptOutcome::Refused(unsafe { native_failure(raw) }?)),
        VE_STT_INPUT_ATTEMPT_CANCELLED => Ok(AttemptOutcome::Cancelled),
        _ => Err(InvalidInput),
    }
}

pub(super) unsafe fn bytes(raw: &VeRecognitionInput) -> Decoded<&[u8]> {
    unsafe { span(raw.bytes, raw.byte_count) }
}

unsafe fn native_failure(raw: &VeRecognitionInput) -> Decoded<Failure> {
    let EngineFailure {
        module: _,
        kind: _,
        code,
        message,
        underlying,
        retry_after_seconds,
        retryable,
    } = unsafe { failure(raw.failure) }?;
    Ok(Failure {
        code: code.into(),
        message,
        underlying,
        retry_after_seconds,
        retryable,
    })
}

unsafe fn native_decode(raw: *const VeRecognitionDecode) -> Decoded<NativeDecode> {
    let raw = unsafe { record(raw) }?;
    let words = unsafe { span(raw.words, raw.word_count) }?
        .iter()
        .map(|entry| unsafe { word(entry) })
        .collect::<Decoded<Vec<_>>>()?;
    let textless_spans = unsafe { span(raw.textless_spans, raw.textless_span_count) }?
        .iter()
        .map(|span| TimeSpan {
            start_seconds: span.start,
            end_seconds: span.end,
        })
        .collect();
    Ok(NativeDecode {
        text: unsafe { required_text(raw.text) }?,
        language: unsafe { optional_text(raw.language) }?,
        confidence: flag(raw.has_confidence)?.then_some(raw.confidence),
        words: flag(raw.has_words)?.then_some(words),
        textless_spans: flag(raw.has_textless_spans)?.then_some(textless_spans),
    })
}

unsafe fn word(raw: &VeRecognitionWord) -> Decoded<NativeWord> {
    Ok(NativeWord {
        text: unsafe { required_text(raw.text) }?,
        start_seconds: raw.start,
        end_seconds: flag(raw.has_end)?.then_some(raw.end),
        confidence: flag(raw.has_confidence)?.then_some(raw.confidence),
    })
}

pub(super) fn audio_format(raw: u32) -> Decoded<AudioFormat> {
    match raw {
        VE_STT_FORMAT_WAV => Ok(AudioFormat::Wav),
        VE_STT_FORMAT_AAC => Ok(AudioFormat::AacM4a),
        VE_STT_FORMAT_PCM16 => Ok(AudioFormat::RawPcm16),
        _ => Err(InvalidInput),
    }
}

pub(super) unsafe fn form_fields(raw: &VeRecognitionForm) -> Decoded<Vec<FormField>> {
    unsafe { span(raw.fields, raw.field_count) }?
        .iter()
        .map(|field| {
            let name = unsafe { required_text(field.name) }?;
            let value = unsafe { required_text(field.value) }?;
            Ok(FormField::new(name, &value))
        })
        .collect()
}
