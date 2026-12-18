use std::fmt;

use crate::segment::WindowIndex;

pub const SAMPLE_RATE: f64 = 16_000.0;

pub(crate) fn seconds_at(sample: u64) -> f64 {
    sample as f64 / SAMPLE_RATE
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Grid {
    seconds: f64,
}

impl Grid {
    pub const DELIVERY: Grid = Grid { seconds: 30.0 };

    pub fn new(seconds: f64) -> Option<Self> {
        (seconds.is_finite() && seconds * SAMPLE_RATE >= 1.0).then_some(Self { seconds })
    }

    pub fn seconds(self) -> f64 {
        self.seconds
    }

    pub(crate) fn edge(self, index: WindowIndex) -> f64 {
        index.0 as f64 * self.seconds
    }

    pub(crate) fn first_sample(self, index: WindowIndex) -> u64 {
        (self.edge(index) * SAMPLE_RATE).round() as u64
    }

    pub(crate) fn window_at(self, sample: u64) -> WindowIndex {
        let nearest = WindowIndex((seconds_at(sample) / self.seconds).round() as u64);
        if self.first_sample(nearest) <= sample {
            nearest
        } else {
            WindowIndex(nearest.0 - 1)
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TimelineError {
    InvalidRange,
    BeforeOrigin,
    ReversedOrOverlapping,
}

impl fmt::Display for TimelineError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            TimelineError::InvalidRange => "the packet ends before it starts",
            TimelineError::BeforeOrigin => "the packet was captured before the meeting started",
            TimelineError::ReversedOrOverlapping => {
                "the packet overlaps audio this lane already delivered"
            }
        })
    }
}

impl std::error::Error for TimelineError {}

#[derive(Clone, Copy, Debug)]
struct LaneEnd {
    host_sample: i64,
    cursor: i64,
}

#[derive(Clone, Debug)]
pub struct LaneTimeline {
    origin_seconds: f64,
    end: Option<LaneEnd>,
}

impl LaneTimeline {
    const QUANTIZATION_OVERLAP_SAMPLES: i64 = 2;

    pub fn new(origin_seconds: f64) -> Self {
        Self {
            origin_seconds,
            end: None,
        }
    }

    pub fn place(
        &mut self,
        start_seconds: f64,
        end_seconds: f64,
        sample_count: usize,
    ) -> Result<u64, TimelineError> {
        if !start_seconds.is_finite() || !end_seconds.is_finite() || end_seconds < start_seconds {
            return Err(TimelineError::InvalidRange);
        }
        if start_seconds < self.origin_seconds {
            return Err(TimelineError::BeforeOrigin);
        }
        let mapped = ((start_seconds - self.origin_seconds) * SAMPLE_RATE).round() as i64;
        let duration = sample_count as i64;
        let mut start = mapped;
        let mut host_sample = mapped.saturating_add(duration);
        if let Some(previous) = self.end {
            if previous.host_sample - mapped > Self::QUANTIZATION_OVERLAP_SAMPLES {
                return Err(TimelineError::ReversedOrOverlapping);
            }
            start = mapped.max(previous.cursor);
            host_sample = host_sample.max(previous.host_sample);
        }
        self.end = Some(LaneEnd {
            host_sample,
            cursor: start.saturating_add(duration),
        });
        Ok(start as u64)
    }
}
