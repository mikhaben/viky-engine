use std::ops::Range;

use crate::failure::AudioFailure;

pub const SAMPLE_RATE_HZ: u32 = 16_000;
pub const NANOS_PER_SAMPLE: u64 = 1_000_000_000 / SAMPLE_RATE_HZ as u64;

pub(crate) fn whole_samples_before(start_ns: u64, edge_ns: u64, count: usize) -> usize {
    let samples = edge_ns.saturating_sub(start_ns) / NANOS_PER_SAMPLE;
    usize::try_from(samples).map_or(count, |samples| samples.min(count))
}

pub(crate) fn first_whole_sample_after(start_ns: u64, edge_ns: u64, count: usize) -> usize {
    let samples = edge_ns.saturating_sub(start_ns).div_ceil(NANOS_PER_SAMPLE);
    usize::try_from(samples).map_or(count, |samples| samples.min(count))
}

#[derive(Debug, Clone, Copy)]
struct Pause {
    began_ns: u64,
    ended_ns: Option<u64>,
    excluded_audio: bool,
}

#[derive(Debug, Default)]
pub(crate) struct PauseLedger {
    pauses: Vec<Pause>,
    settled_ns: u64,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Audible {
    pub ranges: Vec<Range<usize>>,
    pub passed_unseen_pause: bool,
}

impl PauseLedger {
    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn is_paused(&self) -> bool {
        self.pauses
            .last()
            .is_some_and(|pause| pause.ended_ns.is_none())
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn set_paused(&mut self, at_ns: u64, paused: bool) -> Result<(), AudioFailure> {
        if paused == self.is_paused() {
            return Ok(());
        }
        let previous_ns = self.latest_edge_ns();
        if at_ns < previous_ns {
            return Err(AudioFailure::ClockReversed { at_ns, previous_ns });
        }
        if paused {
            self.pauses.push(Pause {
                began_ns: at_ns,
                ended_ns: None,
                excluded_audio: false,
            });
        } else if let Some(open) = self.pauses.pop()
            && open.began_ns < at_ns
        {
            self.pauses.push(Pause {
                ended_ns: Some(at_ns),
                ..open
            });
        }
        Ok(())
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn audible(&mut self, captured_at_ns: Option<u64>, count: usize) -> Audible {
        let Some(start_ns) = captured_at_ns else {
            let ranges = if self.pauses.is_empty() && count > 0 {
                std::iter::once(0..count).collect()
            } else {
                Vec::new()
            };
            return Audible {
                ranges,
                passed_unseen_pause: false,
            };
        };
        let passed_unseen_pause = self.settle(start_ns);
        let mut ranges = Vec::new();
        let mut next = first_whole_sample_after(start_ns, self.settled_ns, count);
        for pause in &mut self.pauses {
            let end = whole_samples_before(start_ns, pause.began_ns, count);
            if next < end {
                ranges.push(next..end);
            }
            pause.excluded_audio |= end < count;
            next = match pause.ended_ns {
                Some(ended_ns) => next.max(first_whole_sample_after(start_ns, ended_ns, count)),
                None => count,
            };
        }
        if next < count {
            ranges.push(next..count);
        }
        Audible {
            ranges,
            passed_unseen_pause,
        }
    }

    fn settle(&mut self, start_ns: u64) -> bool {
        let mut passed_unseen_pause = false;
        let settled_ns = &mut self.settled_ns;
        self.pauses.retain(|pause| match pause.ended_ns {
            Some(ended_ns) if ended_ns <= start_ns => {
                *settled_ns = (*settled_ns).max(ended_ns);
                passed_unseen_pause |= !pause.excluded_audio;
                false
            }
            _ => true,
        });
        passed_unseen_pause
    }

    fn latest_edge_ns(&self) -> u64 {
        self.pauses.last().map_or(self.settled_ns, |pause| {
            pause.ended_ns.unwrap_or(pause.began_ns)
        })
    }
}
