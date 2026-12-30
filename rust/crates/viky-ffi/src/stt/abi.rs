use std::ffi::c_void;
use std::ptr;

use crate::abi::{VeFailure, VeSamples, VeText, VeTranscript};

macro_rules! recognition_constants {
    ($($name:ident: $kind:ty = $value:literal;)+) => {
        $(pub(super) const $name: $kind = $value;)+

        #[cfg(test)]
        pub(super) const RECOGNITION_CONSTANTS: &[(&str, i64)] = &[$((stringify!($name), $value)),+];
    };
}

recognition_constants! {
    VE_STT_TAKE_BATCH: u32 = 1;
    VE_STT_TAKE_STREAMING: u32 = 2;
    VE_STT_TAKE_CLOUD: u32 = 3;
    VE_STT_TAKE_REALTIME: u32 = 4;

    VE_STT_ENGINE_PARAKEET: u32 = 1;
    VE_STT_ENGINE_WHISPER_KIT: u32 = 2;
    VE_STT_ENGINE_COHERE: u32 = 3;
    VE_STT_ENGINE_OPENAI_COMPATIBLE: u32 = 4;
    VE_STT_ENGINE_ELEVEN_LABS: u32 = 5;
    VE_STT_ENGINE_XAI: u32 = 6;
    VE_STT_ENGINE_OPENAI_REALTIME: u32 = 7;
    VE_STT_ENGINE_COHERE_NANO: u32 = 8;

    VE_STT_JOIN_SINGLE_SPACE: u32 = 1;
    VE_STT_JOIN_SCRIPT_AWARE: u32 = 2;

    VE_STT_VOCABULARY_PROMPT: u32 = 1;
    VE_STT_VOCABULARY_REPEATED_FIELD: u32 = 2;
    VE_STT_VOCABULARY_UNSUPPORTED: u32 = 3;

    VE_STT_FORMAT_WAV: u32 = 1;
    VE_STT_FORMAT_AAC: u32 = 2;
    VE_STT_FORMAT_PCM16: u32 = 3;

    VE_STT_CREDENTIAL_NONE: u32 = 0;
    VE_STT_CREDENTIAL_BEARER: u32 = 1;
    VE_STT_CREDENTIAL_XI_API_KEY: u32 = 2;

    VE_STT_EVIDENCE_UNAVAILABLE: u32 = 0;
    VE_STT_EVIDENCE_NO_SPEECH: u32 = 1;
    VE_STT_EVIDENCE_SPEECH: u32 = 2;

    VE_STT_INPUT_AUDIO: u32 = 1;
    VE_STT_INPUT_AUDIO_ENDED: u32 = 2;
    VE_STT_INPUT_DECODED: u32 = 3;
    VE_STT_INPUT_DECODE_FAILED: u32 = 4;
    VE_STT_INPUT_DECODE_CANCELLED: u32 = 5;
    VE_STT_INPUT_ENCODED: u32 = 6;
    VE_STT_INPUT_ENCODE_FAILED: u32 = 7;
    VE_STT_INPUT_ACCEPTED: u32 = 8;
    VE_STT_INPUT_REFUSED: u32 = 9;
    VE_STT_INPUT_ATTEMPT_CANCELLED: u32 = 10;
    VE_STT_INPUT_WAIT_ELAPSED: u32 = 11;
    VE_STT_INPUT_TEXT_FRAME: u32 = 12;
    VE_STT_INPUT_PCM16: u32 = 13;
    VE_STT_INPUT_TRANSPORT_FAILED: u32 = 14;
    VE_STT_INPUT_CANCEL: u32 = 15;

    VE_STT_EFFECT_DECODE: u32 = 1;
    VE_STT_EFFECT_ABORT_DECODE: u32 = 2;
    VE_STT_EFFECT_DISCARD_AUDIO: u32 = 3;
    VE_STT_EFFECT_UPDATE: u32 = 4;
    VE_STT_EFFECT_ENCODE: u32 = 5;
    VE_STT_EFFECT_SEND: u32 = 6;
    VE_STT_EFFECT_WAIT: u32 = 7;
    VE_STT_EFFECT_ABORT_ATTEMPT: u32 = 8;
    VE_STT_EFFECT_RELEASE_PAYLOAD: u32 = 9;
    VE_STT_EFFECT_OPEN: u32 = 10;
    VE_STT_EFFECT_SEND_TEXT: u32 = 11;
    VE_STT_EFFECT_START_AUDIO: u32 = 12;
    VE_STT_EFFECT_CLOSE: u32 = 13;
    VE_STT_EFFECT_FINISH: u32 = 14;

    VE_STT_COMPLETION_NONE: u32 = 0;
    VE_STT_COMPLETION_TRANSCRIBED: u32 = 1;
    VE_STT_COMPLETION_FAILED: u32 = 2;
    VE_STT_COMPLETION_CANCELLED: u32 = 3;
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionHints {
    pub(super) language: VeText,
    pub(super) context: VeText,
    pub(super) terms: *const VeText,
    pub(super) term_count: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionLanguages {
    pub(super) codes: *const VeText,
    pub(super) code_count: u64,
    pub(super) has_codes: u32,
    pub(super) reserved: u32,
    pub(super) default_code: VeText,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionDescriptor {
    pub(super) name: VeText,
    pub(super) language_field: VeText,
    pub(super) prompt_field: VeText,
    pub(super) vocabulary_field: VeText,
    pub(super) prompt_character_limit: u64,
    pub(super) vocabulary_limit: u64,
    pub(super) upload_byte_ceiling: u64,
    pub(super) segment_seconds: f64,
    pub(super) vocabulary: u32,
    pub(super) has_prompt_character_limit: u32,
    pub(super) has_vocabulary_limit: u32,
    pub(super) has_upload_byte_ceiling: u32,
    pub(super) requires_key: u32,
    pub(super) reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionConfig {
    pub(super) abi_revision: u32,
    pub(super) take: u32,
    pub(super) engine: u32,
    pub(super) join: u32,
    pub(super) compress: u32,
    pub(super) credential_available: u32,
    pub(super) detector_qualified: u32,
    pub(super) reserved: u32,
    pub(super) sample_rate: f64,
    pub(super) samples: VeSamples,
    pub(super) hints: VeRecognitionHints,
    pub(super) languages: VeRecognitionLanguages,
    pub(super) base_url: VeText,
    pub(super) model: VeText,
    pub(super) detector: VeText,
    pub(super) descriptor: *const VeRecognitionDescriptor,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionWord {
    pub(super) text: VeText,
    pub(super) start: f64,
    pub(super) end: f64,
    pub(super) has_end: u32,
    pub(super) has_confidence: u32,
    pub(super) confidence: f32,
    pub(super) reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionSpan {
    pub(super) start: f64,
    pub(super) end: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionDecode {
    pub(super) text: VeText,
    pub(super) language: VeText,
    pub(super) words: *const VeRecognitionWord,
    pub(super) word_count: u64,
    pub(super) textless_spans: *const VeRecognitionSpan,
    pub(super) textless_span_count: u64,
    pub(super) has_words: u32,
    pub(super) has_textless_spans: u32,
    pub(super) has_confidence: u32,
    pub(super) confidence: f32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionInput {
    pub(super) tag: u32,
    pub(super) evidence: u32,
    pub(super) part: u32,
    pub(super) number: u32,
    pub(super) operation: u64,
    pub(super) count: u64,
    pub(super) jitter: f64,
    pub(super) samples: VeSamples,
    pub(super) decode: *const VeRecognitionDecode,
    pub(super) failure: *const VeFailure,
    pub(super) text: VeText,
    pub(super) bytes: *const u8,
    pub(super) byte_count: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionField {
    pub(super) name: VeText,
    pub(super) value: VeText,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionForm {
    pub(super) boundary: VeText,
    pub(super) fields: *const VeRecognitionField,
    pub(super) field_count: u64,
    pub(super) audio: *const u8,
    pub(super) audio_count: u64,
    pub(super) format: u32,
    pub(super) reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionEffect {
    pub(super) tag: u32,
    pub(super) part: u32,
    pub(super) number: u32,
    pub(super) format: u32,
    pub(super) credential: u32,
    pub(super) completion: u32,
    pub(super) operation: u64,
    pub(super) sample_start: u64,
    pub(super) sample_end: u64,
    pub(super) trailing_silence: u64,
    pub(super) seconds: f64,
    pub(super) sample_rate: f64,
    pub(super) language: VeText,
    pub(super) prompt: VeText,
    pub(super) text: VeText,
    pub(super) fields: *const VeRecognitionField,
    pub(super) field_count: u64,
    pub(super) transcript: *const VeTranscript,
    pub(super) failure: *const VeFailure,
}

impl VeRecognitionEffect {
    pub(super) const fn tagged(tag: u32) -> Self {
        Self {
            tag,
            part: 0,
            number: 0,
            format: 0,
            credential: VE_STT_CREDENTIAL_NONE,
            completion: VE_STT_COMPLETION_NONE,
            operation: 0,
            sample_start: 0,
            sample_end: 0,
            trailing_silence: 0,
            seconds: 0.0,
            sample_rate: 0.0,
            language: VeText::ABSENT,
            prompt: VeText::ABSENT,
            text: VeText::ABSENT,
            fields: ptr::null(),
            field_count: 0,
            transcript: ptr::null(),
            failure: ptr::null(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionBatch {
    pub(super) effects: *const VeRecognitionEffect,
    pub(super) count: u64,
    pub(super) storage: *mut c_void,
}

impl VeRecognitionBatch {
    pub(super) const EMPTY: Self = Self {
        effects: ptr::null(),
        count: 0,
        storage: ptr::null_mut(),
    };
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeRecognitionBytes {
    pub(super) data: *const u8,
    pub(super) count: u64,
    pub(super) storage: *mut c_void,
}

impl VeRecognitionBytes {
    pub(super) const EMPTY: Self = Self {
        data: ptr::null(),
        count: 0,
        storage: ptr::null_mut(),
    };
}
