use std::ffi::c_void;
use std::ptr;

use crate::abi::{VeFailure, VeSamples, VeText};

macro_rules! meeting_constants {
    ($($name:ident: $kind:ty = $value:literal;)+) => {
        $(pub(crate) const $name: $kind = $value;)+

        #[cfg(test)]
        pub(crate) const MEETING_CONSTANTS: &[(&str, i64)] = &[$((stringify!($name), $value)),+];
    };
}

meeting_constants! {
    VE_MEETING_SOURCE_MICROPHONE: u32 = 1;
    VE_MEETING_SOURCE_SYSTEM: u32 = 2;

    VE_MEETING_INPUT_START: u32 = 1;
    VE_MEETING_INPUT_REPLAY: u32 = 2;
    VE_MEETING_INPUT_STOP_ARCHIVING: u32 = 3;
    VE_MEETING_INPUT_STOP: u32 = 4;
    VE_MEETING_INPUT_CANCEL: u32 = 5;
    VE_MEETING_INPUT_RECOGNIZER_PREPARED: u32 = 6;
    VE_MEETING_INPUT_CAPTURE_STARTED: u32 = 7;
    VE_MEETING_INPUT_CAPTURED: u32 = 8;
    VE_MEETING_INPUT_CAPTURE_ENDED: u32 = 9;
    VE_MEETING_INPUT_CAPTURE_STOPPED: u32 = 10;
    VE_MEETING_INPUT_ARCHIVE_APPENDED: u32 = 11;
    VE_MEETING_INPUT_ARCHIVE_CLOSED: u32 = 12;
    VE_MEETING_INPUT_DIARIZER_OPENED: u32 = 13;
    VE_MEETING_INPUT_LABEL_PROBABILITIES: u32 = 14;
    VE_MEETING_INPUT_LABEL_EMBEDDING: u32 = 15;
    VE_MEETING_INPUT_LABEL_TEXT: u32 = 16;
    VE_MEETING_INPUT_LABEL_FAILED: u32 = 17;
    VE_MEETING_INPUT_RECOGNITION_CONSUMED: u32 = 18;
    VE_MEETING_INPUT_RECOGNIZED: u32 = 19;
    VE_MEETING_INPUT_RECOGNITION_ENDED: u32 = 20;
    VE_MEETING_INPUT_ARCHIVE_INSPECTED: u32 = 21;
    VE_MEETING_INPUT_ARCHIVE_READ: u32 = 22;
    VE_MEETING_INPUT_TIMER_FIRED: u32 = 23;

    VE_MEETING_EFFECT_STATE_CHANGED: u32 = 1;
    VE_MEETING_EFFECT_SOURCE_STATE: u32 = 2;
    VE_MEETING_EFFECT_SOURCE_LEVEL: u32 = 3;
    VE_MEETING_EFFECT_TRANSCRIPT_PREVIEW: u32 = 4;
    VE_MEETING_EFFECT_TRANSCRIPT_SEGMENT: u32 = 5;
    VE_MEETING_EFFECT_WINDOW_LABELLED: u32 = 6;
    VE_MEETING_EFFECT_SPEAKER_REMAPPED: u32 = 7;
    VE_MEETING_EFFECT_LABELLING_STOPPED: u32 = 8;
    VE_MEETING_EFFECT_SOURCE_FAILED: u32 = 9;
    VE_MEETING_EFFECT_FINISHED: u32 = 10;
    VE_MEETING_EFFECT_RETURNED: u32 = 11;
    VE_MEETING_EFFECT_SETTLED: u32 = 12;
    VE_MEETING_EFFECT_PREPARE_RECOGNIZER: u32 = 13;
    VE_MEETING_EFFECT_OPEN_ARCHIVE: u32 = 14;
    VE_MEETING_EFFECT_APPEND_ARCHIVE: u32 = 15;
    VE_MEETING_EFFECT_CLOSE_ARCHIVE: u32 = 16;
    VE_MEETING_EFFECT_OPEN_DIARIZER: u32 = 17;
    VE_MEETING_EFFECT_DIARIZE: u32 = 18;
    VE_MEETING_EFFECT_FINISH_DIARIZER: u32 = 19;
    VE_MEETING_EFFECT_EMBED: u32 = 20;
    VE_MEETING_EFFECT_DECODE_TURN: u32 = 21;
    VE_MEETING_EFFECT_START_SYSTEM_CAPTURE: u32 = 22;
    VE_MEETING_EFFECT_START_MICROPHONE_CAPTURE: u32 = 23;
    VE_MEETING_EFFECT_STOP_CAPTURE: u32 = 24;
    VE_MEETING_EFFECT_OPEN_RECOGNITION: u32 = 25;
    VE_MEETING_EFFECT_FEED_RECOGNITION: u32 = 26;
    VE_MEETING_EFFECT_FINISH_RECOGNITION: u32 = 27;
    VE_MEETING_EFFECT_DECODE_WINDOW: u32 = 28;
    VE_MEETING_EFFECT_INSPECT_ARCHIVE: u32 = 29;
    VE_MEETING_EFFECT_READ_ARCHIVE: u32 = 30;
    VE_MEETING_EFFECT_START_TIMER: u32 = 31;
    VE_MEETING_EFFECT_CANCEL_TIMER: u32 = 32;
    VE_MEETING_EFFECT_CANCEL_RECOGNITION: u32 = 33;
    VE_MEETING_EFFECT_CANCEL_LABELLING: u32 = 34;
    VE_MEETING_EFFECT_CANCEL_ARCHIVE_READ: u32 = 35;
    VE_MEETING_EFFECT_CANCEL_TAKE: u32 = 36;
    VE_MEETING_EFFECT_PASS_PROGRESS: u32 = 37;
    VE_MEETING_EFFECT_PASS_FINISHED: u32 = 38;

    VE_MEETING_CALL_START: u32 = 1;
    VE_MEETING_CALL_REPLAY: u32 = 2;

    VE_MEETING_STATE_IDLE: u32 = 1;
    VE_MEETING_STATE_PREPARING: u32 = 2;
    VE_MEETING_STATE_RECORDING: u32 = 3;
    VE_MEETING_STATE_STOPPING: u32 = 4;
    VE_MEETING_STATE_TRANSCRIBING: u32 = 5;
    VE_MEETING_STATE_COMPLETED: u32 = 6;
    VE_MEETING_STATE_PARTIAL: u32 = 7;
    VE_MEETING_STATE_FAILED: u32 = 8;
    VE_MEETING_STATE_CANCELLED: u32 = 9;

    VE_MEETING_SOURCE_STATE_WAITING_FOR_SIGNAL: u32 = 1;
    VE_MEETING_SOURCE_STATE_ACTIVE: u32 = 2;
    VE_MEETING_SOURCE_STATE_FAILED: u32 = 3;

    VE_MEETING_OUTCOME_UNREPORTED: u32 = 0;
    VE_MEETING_OUTCOME_OFF: u32 = 1;
    VE_MEETING_OUTCOME_CAPTURED: u32 = 2;
    VE_MEETING_OUTCOME_EMPTY: u32 = 3;
    VE_MEETING_OUTCOME_TRUNCATED: u32 = 4;

    VE_MEETING_FACT_UNREPORTED: u32 = 0;
    VE_MEETING_FACT_NO: u32 = 1;
    VE_MEETING_FACT_YES: u32 = 2;

    VE_MEETING_TRANSCRIPT_ADD: u32 = 1;
    VE_MEETING_TRANSCRIPT_RENAME: u32 = 2;

    VE_MEETING_PASS_LABEL: u32 = 1;
    VE_MEETING_PASS_REPAIR_SEAMS: u32 = 2;
}

pub(crate) const NO_SAMPLES: VeSamples = VeSamples {
    data: ptr::null(),
    count: 0,
};

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingConfig {
    pub(crate) abi_revision: u32,
    pub(crate) system_streaming: u32,
    pub(crate) has_microphone: u32,
    pub(crate) microphone_streaming: u32,
    pub(crate) labels_speakers: u32,
    pub(crate) has_finalization_deadline: u32,
    pub(crate) system_window_seconds: f64,
    pub(crate) microphone_window_seconds: f64,
    pub(crate) finalization_deadline_seconds: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingSegment {
    pub(crate) id: [u8; 16],
    pub(crate) source: u32,
    pub(crate) reserved: u32,
    pub(crate) start_seconds: f64,
    pub(crate) end_seconds: f64,
    pub(crate) text: VeText,
    pub(crate) speaker: VeText,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingWindow {
    pub(crate) source: u32,
    pub(crate) reserved: u32,
    pub(crate) index: u64,
    pub(crate) start_seconds: f64,
    pub(crate) end_seconds: f64,
    pub(crate) segments: *const VeMeetingSegment,
    pub(crate) segment_count: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingSpeaker {
    pub(crate) id: VeText,
    pub(crate) name: VeText,
    pub(crate) embedding: VeSamples,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingStart {
    pub(crate) archives_audio: u32,
    pub(crate) has_device: u32,
    pub(crate) device_uid: VeText,
    pub(crate) device_model: VeText,
    pub(crate) speakers: *const VeMeetingSpeaker,
    pub(crate) speaker_count: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingDiarizer {
    pub(crate) slot_count: u64,
    pub(crate) frame_seconds: f64,
    pub(crate) embeds_voices: u32,
    pub(crate) reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingArchiveLane {
    pub(crate) source: u32,
    pub(crate) has_frame_count: u32,
    pub(crate) frame_count: u64,
    pub(crate) failure: *const VeFailure,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingInput {
    pub(crate) tag: u32,
    pub(crate) source: u32,
    pub(crate) text_state: u32,
    pub(crate) sources: u32,
    pub(crate) epoch: u64,
    pub(crate) now_seconds: f64,
    pub(crate) window: u64,
    pub(crate) operation: u64,
    pub(crate) sample: u64,
    pub(crate) start_seconds: f64,
    pub(crate) end_seconds: f64,
    pub(crate) id_seed: [u8; 16],
    pub(crate) samples: VeSamples,
    pub(crate) text: VeText,
    pub(crate) failure: *const VeFailure,
    pub(crate) start: *const VeMeetingStart,
    pub(crate) diarizer: *const VeMeetingDiarizer,
    pub(crate) archive_lanes: *const VeMeetingArchiveLane,
    pub(crate) archive_lane_count: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingLane {
    pub(crate) source: u32,
    pub(crate) outcome: u32,
    pub(crate) archive_has_frames: u32,
    pub(crate) labelling_complete: u32,
    pub(crate) failure: *const VeFailure,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingResult {
    pub(crate) state: u32,
    pub(crate) reserved: u32,
    pub(crate) duration_seconds: f64,
    pub(crate) segments: *const VeMeetingSegment,
    pub(crate) segment_count: u64,
    pub(crate) windows: *const VeMeetingWindow,
    pub(crate) window_count: u64,
    pub(crate) lanes: *const VeMeetingLane,
    pub(crate) lane_count: u64,
    pub(crate) speakers: *const VeMeetingSpeaker,
    pub(crate) speaker_count: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingEffect {
    pub(crate) tag: u32,
    pub(crate) source: u32,
    pub(crate) epoch: u64,
    pub(crate) window: u64,
    pub(crate) operation: u64,
    pub(crate) sample: u64,
    pub(crate) sample_count: u64,
    pub(crate) seconds: f64,
    pub(crate) state: u32,
    pub(crate) call: u32,
    pub(crate) level_dbfs: f32,
    pub(crate) reserved: u32,
    pub(crate) samples: VeSamples,
    pub(crate) text: VeText,
    pub(crate) detail: VeText,
    pub(crate) name: VeText,
    pub(crate) failure: *const VeFailure,
    pub(crate) segment: *const VeMeetingSegment,
    pub(crate) labelled_window: *const VeMeetingWindow,
    pub(crate) result: *const VeMeetingResult,
}

impl VeMeetingEffect {
    pub(crate) const fn tagged(tag: u32) -> Self {
        Self {
            tag,
            source: 0,
            epoch: 0,
            window: 0,
            operation: 0,
            sample: 0,
            sample_count: 0,
            seconds: 0.0,
            state: 0,
            call: 0,
            level_dbfs: 0.0,
            reserved: 0,
            samples: NO_SAMPLES,
            text: VeText::ABSENT,
            detail: VeText::ABSENT,
            name: VeText::ABSENT,
            failure: ptr::null(),
            segment: ptr::null(),
            labelled_window: ptr::null(),
            result: ptr::null(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingBatch {
    pub(crate) effects: *const VeMeetingEffect,
    pub(crate) effect_count: u64,
    pub(crate) segments: *const VeMeetingSegment,
    pub(crate) segment_count: u64,
    pub(crate) storage: *mut c_void,
}

impl VeMeetingBatch {
    pub(crate) const EMPTY: Self = Self {
        effects: ptr::null(),
        effect_count: 0,
        segments: ptr::null(),
        segment_count: 0,
        storage: ptr::null_mut(),
    };
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingTranscriptInput {
    pub(crate) tag: u32,
    pub(crate) reserved: u32,
    pub(crate) segments: *const VeMeetingSegment,
    pub(crate) segment_count: u64,
    pub(crate) windows: *const VeMeetingWindow,
    pub(crate) window_count: u64,
    pub(crate) from: VeText,
    pub(crate) to: VeText,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct VeMeetingPass {
    pub(crate) abi_revision: u32,
    pub(crate) tag: u32,
    pub(crate) id_seed: [u8; 16],
    pub(crate) block_seconds: f64,
    pub(crate) max_turn_seconds: f64,
    pub(crate) grid_seconds: f64,
    pub(crate) archive_lanes: *const VeMeetingArchiveLane,
    pub(crate) archive_lane_count: u64,
    pub(crate) speakers: *const VeMeetingSpeaker,
    pub(crate) speaker_count: u64,
    pub(crate) segments: *const VeMeetingSegment,
    pub(crate) segment_count: u64,
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;

    const HEADER: &str = include_str!("../../../../../Bindings/Swift/Headers/VikyMeeting.h");

    #[test]
    fn header_constants_match_rust() {
        let header: BTreeMap<String, i64> = HEADER
            .lines()
            .filter_map(|line| {
                let mut parts = line
                    .strip_prefix("#define ")
                    .filter(|definition| definition.starts_with("VE_MEETING_"))?
                    .split_whitespace();
                let name = parts.next()?;
                let value = parts.next()?.trim_end_matches('u').parse().ok()?;
                Some((name.to_owned(), value))
            })
            .collect();
        let rust: BTreeMap<String, i64> = MEETING_CONSTANTS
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
            VeMeetingConfig,
            VeMeetingSegment,
            VeMeetingWindow,
            VeMeetingSpeaker,
            VeMeetingStart,
            VeMeetingDiarizer,
            VeMeetingArchiveLane,
            VeMeetingInput,
            VeMeetingLane,
            VeMeetingResult,
            VeMeetingEffect,
            VeMeetingBatch,
            VeMeetingTranscriptInput,
            VeMeetingPass,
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
