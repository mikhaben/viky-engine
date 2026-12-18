use std::ops::Range;

use crate::clock::{NANOS_PER_SAMPLE, PauseLedger};
use crate::failure::AudioFailure;
use crate::lease::Lease;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct GraphEpoch(pub u64);

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Packet<'a> {
    pub device: &'a str,
    pub epoch: GraphEpoch,
    pub start_sample: i64,
    pub captured_at_ns: Option<u64>,
    pub samples: &'a [f32],
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Gap {
    pub paused: bool,
    pub graph_changed: bool,
    pub lost_samples: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Segment {
    pub start_sample: i64,
    pub captured_at_ns: Option<u64>,
    pub range: Range<usize>,
    pub gap: Option<Gap>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Clip {
    pub start_sample: i64,
    pub samples: Vec<f32>,
    pub gap: Option<Gap>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Admitted<'a> {
    lease: Lease,
    samples: &'a [f32],
    segments: Vec<Segment>,
}

impl<'a> Admitted<'a> {
    pub(crate) fn new(lease: Lease, samples: &'a [f32], segments: Vec<Segment>) -> Self {
        Self {
            lease,
            samples,
            segments,
        }
    }

    pub fn lease(&self) -> Lease {
        self.lease
    }

    pub fn segments(&self) -> &[Segment] {
        &self.segments
    }

    pub fn audio(&self) -> impl Iterator<Item = (&Segment, &'a [f32])> {
        let samples = self.samples;
        self.segments
            .iter()
            .map(move |segment| (segment, &samples[segment.range.clone()]))
    }
}

#[derive(Debug, Default)]
pub(crate) struct Intake {
    pauses: PauseLedger,
    oldest_admissible: GraphEpoch,
    current: Option<GraphEpoch>,
    next_sample: Option<i64>,
    pending_gap: Gap,
}

impl Intake {
    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn set_paused(&mut self, at_ns: u64, paused: bool) -> Result<(), AudioFailure> {
        self.pauses.set_paused(at_ns, paused)
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn is_paused(&self) -> bool {
        self.pauses.is_paused()
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn retire_graph(&mut self, epoch: GraphEpoch) {
        self.oldest_admissible = self
            .oldest_admissible
            .max(GraphEpoch(epoch.0.saturating_add(1)));
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn retire_current_graph(&mut self) {
        if let Some(current) = self.current {
            self.retire_graph(current);
        }
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn require_live_graph(&self, epoch: GraphEpoch) -> Result<(), AudioFailure> {
        if epoch < self.oldest_admissible {
            return Err(AudioFailure::StaleGraph {
                packet: epoch,
                oldest_admissible: self.oldest_admissible,
            });
        }
        Ok(())
    }

    #[expect(
        unreachable_pub,
        reason = "frozen when this crate joined the workspace lints"
    )]
    pub fn admit(&mut self, packet: &Packet<'_>) -> Result<Vec<Segment>, AudioFailure> {
        self.require_live_graph(packet.epoch)?;
        let count = packet.samples.len();
        let end_sample = i64::try_from(count)
            .ok()
            .and_then(|count| packet.start_sample.checked_add(count))
            .ok_or(AudioFailure::PositionOverflow {
                start_sample: packet.start_sample,
                samples: count,
            })?;
        let expected = self.next_sample.unwrap_or(packet.start_sample);
        if packet.start_sample < expected {
            return Err(AudioFailure::RepeatedPosition {
                packet: packet.start_sample,
                expected,
            });
        }

        let gap = &mut self.pending_gap;
        gap.lost_samples = gap
            .lost_samples
            .saturating_add(packet.start_sample.abs_diff(expected));
        gap.graph_changed |= self.current.is_some_and(|current| current != packet.epoch);
        self.current = Some(packet.epoch);
        self.oldest_admissible = packet.epoch;
        self.next_sample = Some(end_sample);

        let audible = self.pauses.audible(packet.captured_at_ns, count);
        gap.paused |= audible.passed_unseen_pause;
        let mut cursor = 0;
        let mut segments = Vec::with_capacity(audible.ranges.len());
        for range in audible.ranges {
            gap.paused |= range.start > cursor;
            cursor = range.end;
            let reported = std::mem::take(gap);
            segments.push(Segment {
                start_sample: packet.start_sample + range.start as i64,
                captured_at_ns: packet
                    .captured_at_ns
                    .map(|start| start.saturating_add(range.start as u64 * NANOS_PER_SAMPLE)),
                gap: (reported != Gap::default()).then_some(reported),
                range,
            });
        }
        gap.paused |= cursor < count;
        Ok(segments)
    }
}
