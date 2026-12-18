use std::collections::{BTreeMap, VecDeque};

use crate::failure::{Failure, FailureModule, code};
use crate::labeller::{Audio, LabelMode, LabelOutput, LaneLabeller, OperationId};
use crate::pass::PassEffect;
use crate::protocol::{Completion, Request};
use crate::segment::{IdSource, LabelledWindow, Segment, Source, SpeakerProfile};
use crate::take::LANE_ORDER;
use crate::timeline::SAMPLE_RATE;

#[derive(Clone, Debug, PartialEq)]
pub struct LabellingPlan {
    pub id_seed: [u8; 16],
    pub lane_samples: BTreeMap<Source, u64>,
    pub known_speakers: Vec<SpeakerProfile>,
    pub block_seconds: f64,
    pub max_turn_seconds: f64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Awaiting {
    Diarizer,
    Block,
    Label(OperationId),
}

#[derive(Debug)]
struct Lane {
    source: Source,
    sample_count: u64,
    cursor: u64,
    labeller: LaneLabeller,
}

impl Lane {
    fn next_block(&self, block_samples: u64) -> u64 {
        block_samples.min(self.sample_count - self.cursor)
    }

    fn feed(&mut self, samples: Audio, asked_samples: u64) -> Result<Vec<LabelOutput>, Failure> {
        let start_sample = self.cursor;
        if samples.is_empty() {
            return Err(Failure::new(
                FailureModule::Stt,
                code::ARCHIVE_EMPTY_BLOCK,
                format!(
                    "archive range was empty start_sample={start_sample}, asked_samples={asked_samples}"
                ),
            ));
        }
        self.cursor = (start_sample + samples.len() as u64).min(self.sample_count);
        Ok(self.labeller.append(start_sample, samples))
    }
}

#[derive(Debug)]
pub struct OfflineLabelling {
    lanes: VecDeque<Lane>,
    awaiting: Option<Awaiting>,
    block_samples: u64,
    total_samples: u64,
    settled_samples: u64,
    segments: Vec<Segment>,
    speakers: Vec<SpeakerProfile>,
}

impl OfflineLabelling {
    pub fn new(plan: LabellingPlan) -> Self {
        let mut ids = IdSource::new(plan.id_seed);
        let mode = LabelMode::Offline {
            max_turn_seconds: plan.max_turn_seconds,
        };
        let lanes: VecDeque<Lane> = LANE_ORDER
            .into_iter()
            .filter_map(|source| {
                let sample_count = plan.lane_samples.get(&source).copied()?;
                let known_speakers = match source {
                    Source::System => plan.known_speakers.clone(),
                    Source::Microphone => Vec::new(),
                };
                (sample_count > 0).then(|| Lane {
                    source,
                    sample_count,
                    cursor: 0,
                    labeller: LaneLabeller::with_ids(source, mode, known_speakers, ids.fork()),
                })
            })
            .collect();
        Self {
            total_samples: lanes.iter().map(|lane| lane.sample_count).sum(),
            lanes,
            awaiting: None,
            block_samples: ((plan.block_seconds * SAMPLE_RATE).round() as u64).max(1),
            settled_samples: 0,
            segments: Vec::new(),
            speakers: Vec::new(),
        }
    }

    pub fn begin(&mut self) -> Vec<PassEffect> {
        let Some(lane) = self.lanes.front() else {
            let mut segments = std::mem::take(&mut self.segments);
            segments.sort_by(Segment::transcript_order);
            return vec![PassEffect::Finished {
                segments,
                speakers: std::mem::take(&mut self.speakers),
            }];
        };
        self.awaiting = Some(Awaiting::Diarizer);
        vec![PassEffect::Request(Request::OpenDiarizer {
            source: lane.source,
        })]
    }

    pub fn complete(&mut self, completion: Completion) -> Vec<PassEffect> {
        let Some(lane) = self.lanes.front_mut() else {
            return Vec::new();
        };
        let outputs = match (self.awaiting, completion) {
            (Some(Awaiting::Diarizer), Completion::DiarizerOpened { source, result })
                if source == lane.source =>
            {
                result.map(|shape| lane.labeller.opened(shape))
            }
            (
                Some(Awaiting::Block),
                Completion::ArchiveRead {
                    source,
                    start_sample,
                    result,
                },
            ) if source == lane.source && start_sample == lane.cursor => {
                let asked_samples = lane.next_block(self.block_samples);
                result.and_then(|samples| lane.feed(samples, asked_samples))
            }
            (
                Some(Awaiting::Label(expected)),
                Completion::Labelled {
                    source,
                    operation,
                    result,
                },
            ) if source == lane.source && operation == expected => {
                Ok(lane.labeller.complete(operation, result))
            }
            _ => return Vec::new(),
        };
        self.awaiting = None;
        match outputs {
            Ok(outputs) => self.absorb(outputs),
            Err(failure) => self.fail(failure),
        }
    }

    fn absorb(&mut self, outputs: Vec<LabelOutput>) -> Vec<PassEffect> {
        let mut next_request = None;
        for output in outputs {
            match output {
                LabelOutput::Request(request) => next_request = Some(request),
                LabelOutput::Segments(segments)
                | LabelOutput::Window(LabelledWindow { segments, .. }) => {
                    self.segments.extend(segments);
                }
                LabelOutput::Remap { from, to, .. } => {
                    for segment in &mut self.segments {
                        segment.rename_speaker(&from, &to);
                    }
                }
                LabelOutput::Finished { .. } => return self.settle_lane(),
                LabelOutput::Failed(failure) => return self.fail(failure),
            }
        }
        let Some(request) = next_request else {
            return self.read_on();
        };
        let Some(lane) = self.lanes.front() else {
            return Vec::new();
        };
        self.awaiting = Some(Awaiting::Label(request.operation()));
        vec![PassEffect::Request(Request::Label {
            source: lane.source,
            request,
        })]
    }

    fn read_on(&mut self) -> Vec<PassEffect> {
        let Some(lane) = self.lanes.front_mut() else {
            return Vec::new();
        };
        let mut effects = Vec::new();
        if lane.cursor > 0 {
            effects.push(PassEffect::Progress {
                labelled_samples: self.settled_samples + lane.cursor,
                total_samples: self.total_samples,
            });
        }
        if lane.cursor < lane.sample_count {
            self.awaiting = Some(Awaiting::Block);
            effects.push(PassEffect::Request(Request::ReadArchive {
                source: lane.source,
                start_sample: lane.cursor,
                sample_count: lane.next_block(self.block_samples),
            }));
        } else {
            let flushing = lane.labeller.end_input();
            effects.extend(self.absorb(flushing));
        }
        effects
    }

    fn settle_lane(&mut self) -> Vec<PassEffect> {
        if let Some(lane) = self.lanes.pop_front() {
            self.settled_samples += lane.sample_count;
            self.speakers.extend(lane.labeller.speakers());
        }
        self.begin()
    }

    fn fail(&mut self, failure: Failure) -> Vec<PassEffect> {
        let Some(lane) = self.lanes.pop_front() else {
            return Vec::new();
        };
        self.lanes.clear();
        vec![PassEffect::Failed {
            source: lane.source,
            failure,
        }]
    }
}
