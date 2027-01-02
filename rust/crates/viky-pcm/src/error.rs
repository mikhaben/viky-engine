use std::error::Error;
use std::fmt;

use crate::MAX_INPUT_HZ;

#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum FormatError {
    UnsupportedRate { hz: u32 },
    PartialFrame { samples: usize, channels: usize },
    NotFinite { position: usize },
    Resampler { detail: String },
}

impl FormatError {
    pub(crate) fn resampler(error: impl fmt::Display) -> Self {
        Self::Resampler {
            detail: error.to_string(),
        }
    }
}

impl fmt::Display for FormatError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnsupportedRate { hz } => {
                write!(f, "input_hz={hz}, allowed 1 to {MAX_INPUT_HZ}")
            }
            Self::PartialFrame { samples, channels } => write!(
                f,
                "samples={samples} is not a whole number of frames with channels={channels}"
            ),
            Self::NotFinite { position } => {
                write!(
                    f,
                    "the sample at position {position} is not a finite number"
                )
            }
            Self::Resampler { detail } => write!(f, "the audio could not be resampled: {detail}"),
        }
    }
}

impl Error for FormatError {}
