use std::ffi::c_void;
use std::ptr;

macro_rules! bridge_constants {
    ($($name:ident: $kind:ty = $value:literal;)+) => {
        $(pub(crate) const $name: $kind = $value;)+

        #[cfg(test)]
        pub(crate) const BRIDGE_CONSTANTS: &[(&str, i64)] = &[$((stringify!($name), $value)),+];
    };
}

bridge_constants! {
    VE_ABI_REVISION: u32 = 2;

    VE_STATUS_OK: i32 = 0;
    VE_STATUS_INVALID_INPUT: i32 = 1;
    VE_STATUS_STALE_HANDLE: i32 = 2;
    VE_STATUS_INCOMPATIBLE_ABI: i32 = 3;
    VE_STATUS_POLICY_REJECTED: i32 = 4;
    VE_STATUS_CLOSED: i32 = 5;
    VE_STATUS_POISONED: i32 = 6;

    VE_CAPABILITY_AUDIO_INPUT: u32 = 1;
    VE_CAPABILITY_STT_BATCH: u32 = 2;
    VE_CAPABILITY_STT_STREAMING: u32 = 4;
    VE_CAPABILITY_TTS: u32 = 8;
    VE_CAPABILITY_AUDIO_OUTPUT: u32 = 16;

    VE_INPUT_CONFIGURE: u32 = 1;
    VE_INPUT_START_TURN: u32 = 2;
    VE_INPUT_STOP_TURN: u32 = 3;
    VE_INPUT_CANCEL_TURN: u32 = 4;
    VE_INPUT_SPEAK: u32 = 5;
    VE_INPUT_SELECT_INPUT_DEVICE: u32 = 6;
    VE_INPUT_PUSH_AUDIO: u32 = 7;
    VE_INPUT_SHUTDOWN: u32 = 8;
    VE_INPUT_PUSH_REJECTED: u32 = 9;
    VE_INPUT_CAPTURE_FAILED: u32 = 10;
    VE_INPUT_CAPTURE_ENDED: u32 = 11;
    VE_INPUT_AUDIO: u32 = 12;
    VE_INPUT_STT_RESULT: u32 = 13;
    VE_INPUT_STT_ENDED: u32 = 14;
    VE_INPUT_STT_CANCELLED: u32 = 15;
    VE_INPUT_STT_FAILED: u32 = 16;
    VE_INPUT_TIMER_FIRED: u32 = 17;
    VE_INPUT_DEVICE: u32 = 18;
    VE_INPUT_SPEECH_FAILED: u32 = 19;

    VE_EFFECT_EMIT: u32 = 1;
    VE_EFFECT_RESET_TAKE: u32 = 2;
    VE_EFFECT_ADMIT_AUDIO: u32 = 3;
    VE_EFFECT_RETAIN_TAKE: u32 = 4;
    VE_EFFECT_DISCARD_TAKE: u32 = 5;
    VE_EFFECT_START_CAPTURE: u32 = 6;
    VE_EFFECT_STOP_CAPTURE: u32 = 7;
    VE_EFFECT_BEGIN_BATCH_STT: u32 = 8;
    VE_EFFECT_BEGIN_STREAMING_STT: u32 = 9;
    VE_EFFECT_FINALIZE_STT: u32 = 10;
    VE_EFFECT_CANCEL_STT: u32 = 11;
    VE_EFFECT_START_TIMER: u32 = 12;
    VE_EFFECT_CANCEL_TIMER: u32 = 13;
    VE_EFFECT_USE_AUDIO_INPUT: u32 = 14;
    VE_EFFECT_RELEASE_MODULES: u32 = 15;
    VE_EFFECT_FINISH_EVENTS: u32 = 16;
    VE_EFFECT_USE_SPEECH: u32 = 17;

    VE_ADMIT_TO_TAKE: u32 = 1;
    VE_ADMIT_TO_STT: u32 = 2;

    VE_EVENT_SESSION_STATE: u32 = 1;
    VE_EVENT_AUDIO_LEVEL: u32 = 2;
    VE_EVENT_INPUT_DEVICE: u32 = 3;
    VE_EVENT_TURN_STARTED: u32 = 4;
    VE_EVENT_STT_PARTIAL: u32 = 5;
    VE_EVENT_TURN_COMPLETED: u32 = 6;
    VE_EVENT_TURN_FAILED: u32 = 7;
    VE_EVENT_TURN_CANCELLED: u32 = 8;
    VE_EVENT_TURN_PROGRESS: u32 = 9;
    VE_EVENT_CAPABILITY_MISSING: u32 = 10;
    VE_EVENT_ENGINE_ERROR: u32 = 11;

    VE_STATE_IDLE: u32 = 1;
    VE_STATE_CAPTURING: u32 = 2;
    VE_STATE_TRANSCRIBING: u32 = 3;
    VE_STATE_ERROR: u32 = 4;

    VE_ORIGIN_HUMAN: u32 = 1;
    VE_ORIGIN_API: u32 = 2;

    VE_CANCEL_USER: u32 = 1;
    VE_CANCEL_SUPERSEDED: u32 = 2;
    VE_CANCEL_POLICY: u32 = 3;

    VE_VERDICT_NONE: u32 = 0;
    VE_VERDICT_TOO_SHORT: u32 = 1;
    VE_VERDICT_TOO_QUIET: u32 = 2;

    VE_STAGE_CAPTURE: u32 = 1;
    VE_STAGE_STT: u32 = 2;

    VE_TRANSCRIPT_PREVIEW: u32 = 1;
    VE_TRANSCRIPT_LOCKED: u32 = 2;
    VE_TRANSCRIPT_FINAL: u32 = 3;

    VE_MODULE_AUDIO_INPUT: u32 = 1;
    VE_MODULE_AUDIO_OUTPUT: u32 = 2;
    VE_MODULE_STT: u32 = 3;
    VE_MODULE_TTS: u32 = 4;
    VE_MODULE_AEC: u32 = 5;
    VE_MODULE_SESSION: u32 = 6;

    VE_FAILURE_FATAL: u32 = 1;
    VE_FAILURE_RECOVERABLE: u32 = 2;

    VE_RETRYABLE_UNCLASSIFIED: u32 = 0;
    VE_RETRYABLE_NO: u32 = 1;
    VE_RETRYABLE_YES: u32 = 2;

    VE_DEVICE_LOST: u32 = 1;
    VE_DEVICES_CHANGED: u32 = 2;
    VE_DEVICE_UNKNOWN: u32 = 3;
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeText {
    pub(crate) data: *const u8,
    pub(crate) count: u64,
    pub(crate) present: u32,
    pub(crate) reserved: u32,
}

impl VeText {
    pub(crate) const ABSENT: Self = Self {
        data: ptr::null(),
        count: 0,
        present: 0,
        reserved: 0,
    };
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSamples {
    pub(crate) data: *const f32,
    pub(crate) count: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeFailure {
    pub(crate) module: u32,
    pub(crate) kind: u32,
    pub(crate) code: VeText,
    pub(crate) message: VeText,
    pub(crate) underlying: VeText,
    pub(crate) retry_after_seconds: f64,
    pub(crate) has_retry_after: u32,
    pub(crate) retryable: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeWord {
    pub(crate) word: VeText,
    pub(crate) start: f64,
    pub(crate) end: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeSegment {
    pub(crate) index: i64,
    pub(crate) start: f64,
    pub(crate) end: f64,
    pub(crate) text: VeText,
    pub(crate) failure: *const VeFailure,
    pub(crate) skipped_silent: u32,
    pub(crate) reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeTranscript {
    pub(crate) text: VeText,
    pub(crate) language: VeText,
    pub(crate) words: *const VeWord,
    pub(crate) word_count: u64,
    pub(crate) segments: *const VeSegment,
    pub(crate) segment_count: u64,
    pub(crate) state: u32,
    pub(crate) has_words: u32,
    pub(crate) has_segments: u32,
    pub(crate) has_confidence: u32,
    pub(crate) confidence: f32,
    pub(crate) reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeDeviceEvent {
    pub(crate) kind: u32,
    pub(crate) reserved: u32,
    pub(crate) id: VeText,
    pub(crate) name: VeText,
    pub(crate) model_id: VeText,
    pub(crate) unknown_type: VeText,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VePolicy {
    pub(crate) min_take_seconds: f64,
    pub(crate) max_take_seconds: f64,
    pub(crate) stt_timeout_seconds: f64,
    pub(crate) stt_timeout_audio_span_seconds: f64,
    pub(crate) level_event_interval: f64,
    pub(crate) stall_report_seconds: f64,
    pub(crate) speech_queue_limit: i64,
    pub(crate) silence_floor_dbfs: f32,
    pub(crate) sanitize_spoken_text: u32,
    pub(crate) retain_take_audio: u32,
    pub(crate) reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeConfig {
    pub(crate) abi_revision: u32,
    pub(crate) capabilities: u32,
    pub(crate) policy: VePolicy,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeInput {
    pub(crate) tag: u32,
    pub(crate) origin: u32,
    pub(crate) transcribe: u32,
    pub(crate) reason: u32,
    pub(crate) at_nanoseconds: u64,
    pub(crate) operation: u64,
    pub(crate) samples: VeSamples,
    pub(crate) policy: *const VePolicy,
    pub(crate) failure: *const VeFailure,
    pub(crate) transcript: *const VeTranscript,
    pub(crate) device_event: *const VeDeviceEvent,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeEvent {
    pub(crate) tag: u32,
    pub(crate) state: u32,
    pub(crate) origin: u32,
    pub(crate) reason: u32,
    pub(crate) turn: u64,
    pub(crate) stage: u32,
    pub(crate) module: u32,
    pub(crate) transcript_state: u32,
    pub(crate) verdict: u32,
    pub(crate) verdict_measured: f64,
    pub(crate) verdict_limit: f64,
    pub(crate) elapsed_seconds: f64,
    pub(crate) capture_milliseconds: f64,
    pub(crate) stt_milliseconds: f64,
    pub(crate) has_capture_milliseconds: u32,
    pub(crate) has_stt_milliseconds: u32,
    pub(crate) rms: f32,
    pub(crate) peak: f32,
    pub(crate) text: VeText,
    pub(crate) language: VeText,
    pub(crate) command: VeText,
    pub(crate) failure: *const VeFailure,
    pub(crate) transcript: *const VeTranscript,
    pub(crate) device_event: *const VeDeviceEvent,
}

impl VeEvent {
    pub(crate) const fn tagged(tag: u32) -> Self {
        Self {
            tag,
            state: 0,
            origin: 0,
            reason: 0,
            turn: 0,
            stage: 0,
            module: 0,
            transcript_state: 0,
            verdict: VE_VERDICT_NONE,
            verdict_measured: 0.0,
            verdict_limit: 0.0,
            elapsed_seconds: 0.0,
            capture_milliseconds: 0.0,
            stt_milliseconds: 0.0,
            has_capture_milliseconds: 0,
            has_stt_milliseconds: 0,
            rms: 0.0,
            peak: 0.0,
            text: VeText::ABSENT,
            language: VeText::ABSENT,
            command: VeText::ABSENT,
            failure: ptr::null(),
            transcript: ptr::null(),
            device_event: ptr::null(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeEffect {
    pub(crate) tag: u32,
    pub(crate) admission: u32,
    pub(crate) operation: u64,
    pub(crate) turn: u64,
    pub(crate) seconds: f64,
    pub(crate) event: *const VeEvent,
}

impl VeEffect {
    pub(crate) const fn tagged(tag: u32) -> Self {
        Self {
            tag,
            admission: 0,
            operation: 0,
            turn: 0,
            seconds: 0.0,
            event: ptr::null(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeBatch {
    pub(crate) effects: *const VeEffect,
    pub(crate) count: u64,
    pub(crate) storage: *mut c_void,
}

impl VeBatch {
    pub(crate) const EMPTY: Self = Self {
        effects: ptr::null(),
        count: 0,
        storage: ptr::null_mut(),
    };
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;

    const HEADER: &str = include_str!("../../../../Bindings/Swift/Headers/VikyBridge.h");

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
        let rust: BTreeMap<String, i64> = BRIDGE_CONSTANTS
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
            VeText,
            VeSamples,
            VeFailure,
            VeWord,
            VeSegment,
            VeTranscript,
            VeDeviceEvent,
            VePolicy,
            VeConfig,
            VeInput,
            VeEvent,
            VeEffect,
            VeBatch,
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
}
