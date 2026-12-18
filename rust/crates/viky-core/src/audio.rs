pub const SAMPLE_RATE: f64 = 16_000.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct HostTime {
    pub nanoseconds: u64,
}

impl HostTime {
    pub(crate) fn seconds_since(self, earlier: HostTime) -> f64 {
        self.nanoseconds.saturating_sub(earlier.nanoseconds) as f64 / 1_000_000_000.0
    }

    pub(crate) fn milliseconds_since(self, earlier: HostTime) -> f64 {
        self.nanoseconds.saturating_sub(earlier.nanoseconds) as f64 / 1_000_000.0
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct SampleClock {
    samples: u64,
}

impl SampleClock {
    pub(crate) fn advance(&mut self, count: u64) {
        self.samples = self.samples.saturating_add(count);
    }

    pub(crate) fn seconds(self) -> f64 {
        self.samples as f64 / SAMPLE_RATE
    }

    pub(crate) fn seconds_since(self, earlier: SampleClock) -> f64 {
        self.samples.saturating_sub(earlier.samples) as f64 / SAMPLE_RATE
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ChunkStats {
    pub sample_count: u64,
    pub rms: f32,
    pub peak: f32,
}

impl ChunkStats {
    pub fn measure(samples: &[f32]) -> Self {
        let mut peak = 0.0_f32;
        let mut sum_of_squares = 0.0_f64;
        for sample in samples {
            peak = peak.max(sample.abs());
            let sample = f64::from(*sample);
            sum_of_squares += sample * sample;
        }
        let rms = if samples.is_empty() {
            0.0
        } else {
            (sum_of_squares / samples.len() as f64).sqrt() as f32
        };
        Self {
            sample_count: samples.len() as u64,
            rms,
            peak,
        }
    }

    pub(crate) fn has_valid_level(self) -> bool {
        self.rms.is_finite() && self.rms >= 0.0 && self.peak.is_finite() && self.peak >= 0.0
    }
}
