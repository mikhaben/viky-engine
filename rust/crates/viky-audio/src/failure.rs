use std::error::Error;
use std::fmt;

use crate::activation::ActivationPhase;
use crate::budget::Overflow;
use crate::intake::GraphEpoch;
use crate::lease::{Busy, DeviceId};

#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum AudioFailure {
    Busy(Busy),
    StaleLease,
    WrongDevice {
        leased: DeviceId,
        packet: DeviceId,
    },
    StaleGraph {
        packet: GraphEpoch,
        oldest_admissible: GraphEpoch,
    },
    RepeatedPosition {
        packet: i64,
        expected: i64,
    },
    PositionOverflow {
        start_sample: i64,
        samples: usize,
    },
    ClockReversed {
        at_ns: u64,
        previous_ns: u64,
    },
    Overflow(Overflow),
    ActivationInUse {
        phase: ActivationPhase,
    },
    InvalidSpeechThreshold {
        dbfs: f32,
    },
    DeviceMissing {
        device: Option<DeviceId>,
    },
    DeviceLost {
        device: DeviceId,
    },
    PermissionDenied,
    UnsupportedFormat {
        detail: String,
    },
    Interrupted {
        detail: String,
    },
    Backend {
        detail: String,
    },
}

impl AudioFailure {
    pub fn code(&self) -> &'static str {
        match self {
            Self::Busy(_) => "input-busy",
            Self::StaleLease => "input-lease-stale",
            Self::WrongDevice { .. } => "input-device-changed",
            Self::StaleGraph { .. } => "input-graph-stale",
            Self::RepeatedPosition { .. } => "input-position-repeated",
            Self::PositionOverflow { .. } => "input-position-overflow",
            Self::ClockReversed { .. } => "input-clock-reversed",
            Self::Overflow(_) => "input-audio-overflow",
            Self::ActivationInUse { .. } => "input-activation-in-use",
            Self::InvalidSpeechThreshold { .. } => "input-activation-policy",
            Self::DeviceMissing { .. } => "input-device-missing",
            Self::DeviceLost { .. } => "input-device-lost",
            Self::PermissionDenied => "input-permission-denied",
            Self::UnsupportedFormat { .. } => "input-format-unsupported",
            Self::Interrupted { .. } => "input-interrupted",
            Self::Backend { .. } => "input-backend-failed",
        }
    }
}

impl fmt::Display for AudioFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Busy(busy) => busy.fmt(f),
            Self::StaleLease => f.write_str("this lease no longer owns an input"),
            Self::WrongDevice { leased, packet } => write!(
                f,
                "the lease covers input {leased}, but the audio came from {packet}"
            ),
            Self::StaleGraph {
                packet,
                oldest_admissible,
            } => write!(
                f,
                "graph_epoch={}, oldest_admissible_epoch={}",
                packet.0, oldest_admissible.0
            ),
            Self::RepeatedPosition { packet, expected } => write!(
                f,
                "start_sample={packet} repeats audio before expected_sample={expected}"
            ),
            Self::PositionOverflow {
                start_sample,
                samples,
            } => write!(
                f,
                "start_sample={start_sample} plus samples={samples} exceeds the sample clock"
            ),
            Self::ClockReversed { at_ns, previous_ns } => write!(
                f,
                "pause edge at_ns={at_ns} precedes the previous edge previous_ns={previous_ns}"
            ),
            Self::Overflow(overflow) => overflow.fmt(f),
            Self::ActivationInUse { phase } => {
                write!(
                    f,
                    "activation can only be armed while disarmed, not {phase:?}"
                )
            }
            Self::InvalidSpeechThreshold { dbfs } => {
                write!(f, "speech_threshold_dbfs={dbfs}, allowed finite dBFS")
            }
            Self::DeviceMissing {
                device: Some(device),
            } => write!(f, "the chosen input {device} is not connected"),
            Self::DeviceMissing { device: None } => {
                f.write_str("this computer has no default audio input")
            }
            Self::DeviceLost { device } => {
                write!(f, "the input {device} was disconnected while recording")
            }
            Self::PermissionDenied => {
                f.write_str("the system denied access to the microphone; allow it for this app")
            }
            Self::UnsupportedFormat { detail } => {
                write!(f, "the input format cannot be recorded: {detail}")
            }
            Self::Interrupted { detail } => write!(f, "the recording was interrupted: {detail}"),
            Self::Backend { detail } => write!(f, "the audio system failed: {detail}"),
        }
    }
}

impl Error for AudioFailure {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Busy(busy) => Some(busy),
            Self::Overflow(overflow) => Some(overflow),
            Self::StaleLease
            | Self::WrongDevice { .. }
            | Self::StaleGraph { .. }
            | Self::RepeatedPosition { .. }
            | Self::PositionOverflow { .. }
            | Self::ClockReversed { .. }
            | Self::ActivationInUse { .. }
            | Self::InvalidSpeechThreshold { .. }
            | Self::DeviceMissing { .. }
            | Self::DeviceLost { .. }
            | Self::PermissionDenied
            | Self::UnsupportedFormat { .. }
            | Self::Interrupted { .. }
            | Self::Backend { .. } => None,
        }
    }
}

impl From<Busy> for AudioFailure {
    fn from(busy: Busy) -> Self {
        Self::Busy(busy)
    }
}

impl From<Overflow> for AudioFailure {
    fn from(overflow: Overflow) -> Self {
        Self::Overflow(overflow)
    }
}
