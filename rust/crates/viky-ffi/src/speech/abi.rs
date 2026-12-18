use std::ffi::c_void;
use std::ptr;

use crate::abi::{VeFailure, VeSamples, VeText};

macro_rules! speech_constants {
    ($($name:ident = $value:literal;)+) => {
        $(pub(crate) const $name: u32 = $value;)+

        #[cfg(test)]
        pub(crate) const SPEECH_CONSTANTS: &[(&str, u32)] = &[$((stringify!($name), $value)),+];
    };
}

speech_constants! {
    VE_SPEECH_INPUT_SPEAK = 1;
    VE_SPEECH_INPUT_CANCEL = 2;
    VE_SPEECH_INPUT_CANCEL_ALL = 3;
    VE_SPEECH_INPUT_HOLD_FOR_CAPTURE = 4;
    VE_SPEECH_INPUT_RELEASE_CAPTURE_HOLD = 5;
    VE_SPEECH_INPUT_CONFIGURE = 6;
    VE_SPEECH_INPUT_CHUNK_READY = 7;
    VE_SPEECH_INPUT_SYNTHESIS_ENDED = 8;
    VE_SPEECH_INPUT_SYNTHESIS_CANCELLED = 9;
    VE_SPEECH_INPUT_SYNTHESIS_FAILED = 10;
    VE_SPEECH_INPUT_OUTPUT_OPENED = 11;
    VE_SPEECH_INPUT_OUTPUT_OPEN_FAILED = 12;
    VE_SPEECH_INPUT_CHUNK_ENQUEUED = 13;
    VE_SPEECH_INPUT_ENQUEUE_FAILED = 14;
    VE_SPEECH_INPUT_LEVEL_MEASURED = 15;
    VE_SPEECH_INPUT_PLAYBACK_FINISHED = 16;
    VE_SPEECH_INPUT_PLAYBACK_FAILED = 17;
    VE_SPEECH_INPUT_FLUSHED = 18;
    VE_SPEECH_INPUT_SHUTDOWN = 19;
    VE_SPEECH_INPUT_TERMINATE = 20;
    VE_SPEECH_INPUT_FIRST_FRAME_OBSERVED = 21;

    VE_SPEECH_MODE_INTERRUPT = 1;
    VE_SPEECH_MODE_ENQUEUE = 2;

    VE_SPEECH_EFFECT_EMIT = 1;
    VE_SPEECH_EFFECT_BEGIN_SYNTHESIS = 2;
    VE_SPEECH_EFFECT_PULL_CHUNK = 3;
    VE_SPEECH_EFFECT_CANCEL_SYNTHESIS = 4;
    VE_SPEECH_EFFECT_OPEN_OUTPUT = 5;
    VE_SPEECH_EFFECT_ENQUEUE_CHUNK = 6;
    VE_SPEECH_EFFECT_FINISH_OUTPUT = 7;
    VE_SPEECH_EFFECT_FLUSH_OUTPUT = 8;
    VE_SPEECH_EFFECT_STOP_OUTPUT = 9;
    VE_SPEECH_EFFECT_FINISH_EVENTS = 10;

    VE_SPEECH_EVENT_SPEAKING_CHANGED = 1;
    VE_SPEECH_EVENT_REFUSED = 2;
    VE_SPEECH_EVENT_SCHEDULED = 3;
    VE_SPEECH_EVENT_STARTED = 4;
    VE_SPEECH_EVENT_OUTPUT_OPENED = 5;
    VE_SPEECH_EVENT_FIRST_FRAME_RENDERED = 6;
    VE_SPEECH_EVENT_OUTPUT_LEVEL = 7;
    VE_SPEECH_EVENT_ENDED = 8;
    VE_SPEECH_EVENT_ENGINE_ERROR = 9;

    VE_SPEECH_END_NONE = 0;
    VE_SPEECH_END_FINISHED = 1;
    VE_SPEECH_END_CANCELLED = 2;
    VE_SPEECH_END_FAILED = 3;

    VE_SPEECH_PROVIDER_OPENAI = 1;
    VE_SPEECH_PROVIDER_OPENROUTER = 2;
    VE_SPEECH_PROVIDER_XAI = 3;
    VE_SPEECH_PROVIDER_ELEVENLABS = 4;
    VE_SPEECH_PROVIDER_GOOGLE = 5;

    VE_SPEECH_CREDENTIAL_NONE = 0;
    VE_SPEECH_CREDENTIAL_AUTHORIZATION_BEARER = 1;
    VE_SPEECH_CREDENTIAL_XI_API_KEY = 2;
    VE_SPEECH_CREDENTIAL_X_GOOG_API_KEY = 3;

    VE_SPEECH_AUDIO_NONE = 0;
    VE_SPEECH_AUDIO_RESPONSE_BODY = 1;
    VE_SPEECH_AUDIO_CONTAINER = 2;
    VE_SPEECH_AUDIO_SAMPLES = 3;
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechPolicy {
    pub(crate) queue_limit: i64,
    pub(crate) level_interval_seconds: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechConfig {
    pub(crate) abi_revision: u32,
    pub(crate) reserved: u32,
    pub(crate) policy: VeSpeechPolicy,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechInput {
    pub(crate) tag: u32,
    pub(crate) mode: u32,
    pub(crate) at_nanoseconds: u64,
    pub(crate) run: u64,
    pub(crate) adapter: u64,
    pub(crate) frames: u64,
    pub(crate) sample_rate: f64,
    pub(crate) played_seconds: f64,
    pub(crate) rms: f32,
    pub(crate) peak: f32,
    pub(crate) request: VeText,
    pub(crate) text: VeText,
    pub(crate) voice: VeText,
    pub(crate) failure: *const VeFailure,
    pub(crate) policy: *const VeSpeechPolicy,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechEvent {
    pub(crate) tag: u32,
    pub(crate) is_speaking: u32,
    pub(crate) run: u64,
    pub(crate) ahead: u64,
    pub(crate) sample_rate: f64,
    pub(crate) played_seconds: f64,
    pub(crate) first_chunk_milliseconds: f64,
    pub(crate) synthesis_milliseconds: f64,
    pub(crate) playback_milliseconds: f64,
    pub(crate) has_first_chunk_milliseconds: u32,
    pub(crate) has_synthesis_milliseconds: u32,
    pub(crate) has_playback_milliseconds: u32,
    pub(crate) end_reason: u32,
    pub(crate) rms: f32,
    pub(crate) peak: f32,
    pub(crate) request: VeText,
    pub(crate) voice: VeText,
    pub(crate) failure: *const VeFailure,
}

impl VeSpeechEvent {
    pub(crate) const fn tagged(tag: u32) -> Self {
        Self {
            tag,
            is_speaking: 0,
            run: 0,
            ahead: 0,
            sample_rate: 0.0,
            played_seconds: 0.0,
            first_chunk_milliseconds: 0.0,
            synthesis_milliseconds: 0.0,
            playback_milliseconds: 0.0,
            has_first_chunk_milliseconds: 0,
            has_synthesis_milliseconds: 0,
            has_playback_milliseconds: 0,
            end_reason: VE_SPEECH_END_NONE,
            rms: 0.0,
            peak: 0.0,
            request: VeText::ABSENT,
            voice: VeText::ABSENT,
            failure: ptr::null(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechEffect {
    pub(crate) tag: u32,
    pub(crate) stops_device: u32,
    pub(crate) run: u64,
    pub(crate) adapter: u64,
    pub(crate) sample_rate: f64,
    pub(crate) request: VeText,
    pub(crate) text: VeText,
    pub(crate) voice: VeText,
    pub(crate) event: *const VeSpeechEvent,
}

impl VeSpeechEffect {
    pub(crate) const fn tagged(tag: u32) -> Self {
        Self {
            tag,
            stops_device: 0,
            run: 0,
            adapter: 0,
            sample_rate: 0.0,
            request: VeText::ABSENT,
            text: VeText::ABSENT,
            voice: VeText::ABSENT,
            event: ptr::null(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechBatch {
    pub(crate) effects: *const VeSpeechEffect,
    pub(crate) count: u64,
    pub(crate) storage: *mut c_void,
}

impl VeSpeechBatch {
    pub(crate) const EMPTY: Self = Self {
        effects: ptr::null(),
        count: 0,
        storage: ptr::null_mut(),
    };
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechSelection {
    pub(crate) provider: u32,
    pub(crate) has_api_key: u32,
    pub(crate) model: VeText,
    pub(crate) voice: VeText,
    pub(crate) style: VeText,
    pub(crate) text: VeText,
    pub(crate) requested_voice: VeText,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechCall {
    pub(crate) credential: u32,
    pub(crate) reserved: u32,
    pub(crate) timeout_seconds: f64,
    pub(crate) url: VeText,
    pub(crate) body: VeText,
    pub(crate) failure: *const VeFailure,
    pub(crate) storage: *mut c_void,
}

impl VeSpeechCall {
    pub(crate) const EMPTY: Self = Self {
        credential: VE_SPEECH_CREDENTIAL_NONE,
        reserved: 0,
        timeout_seconds: 0.0,
        url: VeText::ABSENT,
        body: VeText::ABSENT,
        failure: ptr::null(),
        storage: ptr::null_mut(),
    };
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSpeechAudio {
    pub(crate) kind: u32,
    pub(crate) reserved: u32,
    pub(crate) sample_rate: f64,
    pub(crate) samples: VeSamples,
    pub(crate) bytes: *const u8,
    pub(crate) byte_count: u64,
    pub(crate) file_extension: VeText,
    pub(crate) failure: *const VeFailure,
    pub(crate) storage: *mut c_void,
}

impl VeSpeechAudio {
    pub(crate) const EMPTY: Self = Self {
        kind: VE_SPEECH_AUDIO_NONE,
        reserved: 0,
        sample_rate: 0.0,
        samples: VeSamples {
            data: ptr::null(),
            count: 0,
        },
        bytes: ptr::null(),
        byte_count: 0,
        file_extension: VeText::ABSENT,
        failure: ptr::null(),
        storage: ptr::null_mut(),
    };
}
