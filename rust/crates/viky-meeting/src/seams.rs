use std::collections::{BTreeSet, VecDeque};

use crate::labeller::{LabelRequest, LabelResult, OperationId};
use crate::pass::PassEffect;
use crate::protocol::{Completion, Request};
use crate::segment::{Segment, Source};
use crate::timeline::{Grid, SAMPLE_RATE};

const OUTPUT_FRAME_AND_ROUNDING_SECONDS: f64 = 0.011;

#[derive(Clone, Debug, PartialEq)]
pub struct RepairPlan {
    pub segments: Vec<Segment>,
    pub archived: BTreeSet<Source>,
    pub grid: Option<Grid>,
    pub max_turn_seconds: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Awaiting {
    Audio,
    Text(OperationId),
}

#[derive(Debug)]
struct Span {
    first: Segment,
    rest: Vec<Segment>,
}

impl Span {
    fn new(first: Segment) -> Self {
        Self {
            first,
            rest: Vec::new(),
        }
    }

    fn last(&self) -> &Segment {
        self.rest.last().unwrap_or(&self.first)
    }

    fn continues_with(&self, next: &Segment, grid: Grid, max_turn_seconds: f64) -> bool {
        touch_at_seam(self.last(), next, grid)
            && next.end_seconds() - self.first.start_seconds() <= max_turn_seconds
    }

    fn start_sample(&self) -> u64 {
        sample_at(self.first.start_seconds())
    }

    fn sample_count(&self) -> u64 {
        sample_at(self.last().end_seconds()).saturating_sub(self.start_sample())
    }

    fn joined(&self, text: &str) -> Option<Segment> {
        Segment::new(
            self.first.id(),
            self.first.source(),
            self.first.start_seconds(),
            self.last().end_seconds(),
            text,
            self.first.speaker().cloned(),
        )
    }

    fn into_pieces(self) -> impl Iterator<Item = Segment> {
        std::iter::once(self.first).chain(self.rest)
    }
}

#[derive(Debug)]
pub struct SeamRepair {
    settled: Vec<Segment>,
    split: VecDeque<Span>,
    awaiting: Option<Awaiting>,
    next_operation: u64,
}

impl SeamRepair {
    pub fn new(plan: RepairPlan) -> Self {
        let mut segments = plan.segments;
        segments.sort_by(Segment::transcript_order);
        let mut settled = Vec::new();
        let mut split = VecDeque::new();
        for source in Source::ALL {
            let lane = segments
                .iter()
                .filter(|segment| segment.source() == source)
                .cloned();
            let Some(grid) = plan.grid.filter(|_| plan.archived.contains(&source)) else {
                settled.extend(lane);
                continue;
            };
            for span in spans(lane, grid, plan.max_turn_seconds) {
                if span.rest.is_empty() {
                    settled.push(span.first);
                } else {
                    split.push_back(span);
                }
            }
        }
        Self {
            settled,
            split,
            awaiting: None,
            next_operation: 0,
        }
    }

    pub fn begin(&mut self) -> Vec<PassEffect> {
        let Some(span) = self.split.front() else {
            let mut segments = std::mem::take(&mut self.settled);
            segments.sort_by(Segment::transcript_order);
            return vec![PassEffect::Finished {
                segments,
                speakers: Vec::new(),
            }];
        };
        self.awaiting = Some(Awaiting::Audio);
        vec![PassEffect::Request(Request::ReadArchive {
            source: span.first.source(),
            start_sample: span.start_sample(),
            sample_count: span.sample_count(),
        })]
    }

    pub fn complete(&mut self, completion: Completion) -> Vec<PassEffect> {
        let Some(span) = self.split.front() else {
            return Vec::new();
        };
        let joined = match (self.awaiting, completion) {
            (
                Some(Awaiting::Audio),
                Completion::ArchiveRead {
                    source,
                    start_sample,
                    result,
                },
            ) if source == span.first.source() && start_sample == span.start_sample() => {
                match result {
                    Ok(samples) if samples.len() as u64 == span.sample_count() => {
                        let operation = OperationId(self.next_operation);
                        self.next_operation += 1;
                        self.awaiting = Some(Awaiting::Text(operation));
                        return vec![PassEffect::Request(Request::Label {
                            source,
                            request: LabelRequest::DecodeTurn { operation, samples },
                        })];
                    }
                    Ok(_) | Err(_) => None,
                }
            }
            (
                Some(Awaiting::Text(expected)),
                Completion::Labelled {
                    source,
                    operation,
                    result,
                },
            ) if source == span.first.source() && operation == expected => match result {
                Ok(LabelResult::Text(text)) => span.joined(&text),
                Ok(_) | Err(_) => None,
            },
            _ => return Vec::new(),
        };
        self.awaiting = None;
        if let Some(span) = self.split.pop_front() {
            match joined {
                Some(segment) => self.settled.push(segment),
                None => self.settled.extend(span.into_pieces()),
            }
        }
        self.begin()
    }
}

fn spans(ordered: impl Iterator<Item = Segment>, grid: Grid, max_turn_seconds: f64) -> Vec<Span> {
    let mut spans: Vec<Span> = Vec::new();
    for segment in ordered {
        match spans.last_mut() {
            Some(span) if span.continues_with(&segment, grid, max_turn_seconds) => {
                span.rest.push(segment);
            }
            _ => spans.push(Span::new(segment)),
        }
    }
    spans
}

fn touch_at_seam(left: &Segment, right: &Segment, grid: Grid) -> bool {
    let near = |one: f64, other: f64| (one - other).abs() <= OUTPUT_FRAME_AND_ROUNDING_SECONDS;
    let edge = (left.end_seconds() / grid.seconds()).round() * grid.seconds();
    left.speaker().is_some()
        && left.speaker() == right.speaker()
        && edge > 0.0
        && near(right.start_seconds(), left.end_seconds())
        && near(left.end_seconds(), edge)
        && near(right.start_seconds(), edge)
}

fn sample_at(seconds: f64) -> u64 {
    (seconds * SAMPLE_RATE).round() as u64
}
