use std::collections::VecDeque;
use std::num::NonZeroUsize;

use crate::budget::{Overflow, Reservation, SampleBudget};
use crate::intake::Clip;

#[derive(Debug)]
pub(crate) struct PreRoll {
    capacity: usize,
    samples: VecDeque<f32>,
    end_sample: i64,
    _reservation: Reservation,
}

impl PreRoll {
    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn new(capacity: NonZeroUsize, budget: &SampleBudget) -> Result<Self, Overflow> {
        let capacity = capacity.get();
        let reservation = budget.reserve(capacity)?;
        Ok(Self {
            capacity,
            samples: VecDeque::with_capacity(capacity),
            end_sample: 0,
            _reservation: reservation,
        })
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn push(&mut self, samples: &[f32], end_sample: i64) {
        let newest = &samples[samples.len().saturating_sub(self.capacity)..];
        let excess = (self.samples.len() + newest.len()).saturating_sub(self.capacity);
        self.samples.drain(..excess);
        self.samples.extend(newest);
        self.end_sample = end_sample;
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn take(&mut self) -> Option<Clip> {
        if self.samples.is_empty() {
            return None;
        }
        let samples: Vec<f32> = self.samples.drain(..).collect();
        Some(Clip {
            start_sample: self.end_sample - samples.len() as i64,
            samples,
            gap: None,
        })
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn clear(&mut self) {
        self.samples.clear();
    }
}
