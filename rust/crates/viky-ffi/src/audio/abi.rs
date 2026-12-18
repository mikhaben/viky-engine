use std::ffi::c_void;
use std::ptr;

use crate::abi::{VeSamples, VeText};

pub(super) const VE_AUDIO_STATUS_REFUSED: i32 = 16;
pub(super) const VE_AUDIO_STATUS_LEASED: i32 = 17;

pub(super) const VE_AUDIO_REFUSAL_NONE: u32 = 0;
pub(super) const VE_AUDIO_REFUSAL_OTHER: u32 = 1;
pub(super) const VE_AUDIO_REFUSAL_STALE_LEASE: u32 = 2;
pub(super) const VE_AUDIO_REFUSAL_WRONG_DEVICE: u32 = 3;
pub(super) const VE_AUDIO_REFUSAL_STALE_GRAPH: u32 = 4;

pub(super) const VE_AUDIO_EVENT_LEVEL: u32 = 1;
pub(super) const VE_AUDIO_EVENT_STARTED: u32 = 2;
pub(super) const VE_AUDIO_EVENT_AUDIO: u32 = 3;
pub(super) const VE_AUDIO_EVENT_ENDED: u32 = 4;

pub(super) const VE_AUDIO_END_SILENCE: u32 = 1;
pub(super) const VE_AUDIO_END_STOPPED: u32 = 2;
pub(super) const VE_AUDIO_END_DISARMED: u32 = 3;

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeAudioPacket {
    pub(super) device: VeText,
    pub(super) samples: VeSamples,
    pub(super) graph_epoch: u64,
    pub(super) start_sample: i64,
    pub(super) captured_at_nanoseconds: u64,
    pub(super) has_capture_time: u32,
    pub(super) reserved: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct VeAudioSegment {
    pub(super) offset: u64,
    pub(super) count: u64,
    pub(super) start_sample: i64,
    pub(super) lost_samples: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeAudioEvent {
    pub(super) tag: u32,
    pub(super) end_cause: u32,
    pub(super) at_sample: i64,
    pub(super) samples: VeSamples,
    pub(super) samples_start: i64,
    pub(super) dbfs: f32,
    pub(super) reserved: u32,
}

impl VeAudioEvent {
    pub(super) const fn tagged(tag: u32) -> Self {
        Self {
            tag,
            end_cause: 0,
            at_sample: 0,
            samples: VeSamples {
                data: ptr::null(),
                count: 0,
            },
            samples_start: 0,
            dbfs: 0.0,
            reserved: 0,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeAudioActivation {
    pub(super) speech_threshold_dbfs: f32,
    pub(super) window_samples: u32,
    pub(super) attack_samples: u64,
    pub(super) hangover_samples: u64,
    pub(super) pre_roll_samples: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub(super) struct VeAudioReply {
    pub(super) segments: *const VeAudioSegment,
    pub(super) segment_count: u64,
    pub(super) events: *const VeAudioEvent,
    pub(super) event_count: u64,
    pub(super) refusal_code: VeText,
    pub(super) refusal_message: VeText,
    pub(super) refusal: u32,
    pub(super) reserved: u32,
    pub(super) storage: *mut c_void,
}

impl VeAudioReply {
    pub(super) const EMPTY: Self = Self {
        segments: ptr::null(),
        segment_count: 0,
        events: ptr::null(),
        event_count: 0,
        refusal_code: VeText::ABSENT,
        refusal_message: VeText::ABSENT,
        refusal: VE_AUDIO_REFUSAL_NONE,
        reserved: 0,
        storage: ptr::null_mut(),
    };
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;

    const HEADER: &str = include_str!("../../../../../Bindings/Swift/Headers/VikyAudio.h");

    #[test]
    fn header_constants_match_rust() {
        macro_rules! constants {
            ($($name:ident),+ $(,)?) => {
                BTreeMap::from([$((stringify!($name).to_owned(), i64::from($name))),+])
            };
        }
        let rust = constants![
            VE_AUDIO_STATUS_REFUSED,
            VE_AUDIO_STATUS_LEASED,
            VE_AUDIO_REFUSAL_NONE,
            VE_AUDIO_REFUSAL_OTHER,
            VE_AUDIO_REFUSAL_STALE_LEASE,
            VE_AUDIO_REFUSAL_WRONG_DEVICE,
            VE_AUDIO_REFUSAL_STALE_GRAPH,
            VE_AUDIO_EVENT_LEVEL,
            VE_AUDIO_EVENT_STARTED,
            VE_AUDIO_EVENT_AUDIO,
            VE_AUDIO_EVENT_ENDED,
            VE_AUDIO_END_SILENCE,
            VE_AUDIO_END_STOPPED,
            VE_AUDIO_END_DISARMED,
        ];
        let header: BTreeMap<String, i64> = HEADER
            .lines()
            .filter_map(|line| {
                let mut parts = line.strip_prefix("#define VE_AUDIO_")?.split_whitespace();
                let name = parts.next()?;
                let value = parts.next()?.trim_end_matches('u').parse().ok()?;
                Some((format!("VE_AUDIO_{name}"), value))
            })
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
            VeAudioPacket,
            VeAudioSegment,
            VeAudioEvent,
            VeAudioActivation,
            VeAudioReply,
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
