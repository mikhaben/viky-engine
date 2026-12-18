use std::collections::{BTreeSet, VecDeque};
use std::mem;

use crate::failure::{Failure, FailureModule, code, lane_failure};
use crate::labeller::Audio;
use crate::protocol::{Event, MeetingState, ReplayRequest, Request};
use crate::segment::{Source, WindowIndex};
use crate::timeline::{Grid, seconds_at};

use super::{LANE_ORDER, Phase, Take};

#[derive(Debug)]
pub(super) struct ArchiveDecode {
    waiting: VecDeque<Source>,
    source: Option<Source>,
    step: Step,
    sample_count: u64,
    window: WindowIndex,
}

#[derive(Clone, Debug, PartialEq)]
enum Step {
    Idle,
    PreparingLanes(BTreeSet<Source>),
    Inspecting,
    Preparing,
    Reading(WindowSpan),
    Decoding,
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct WindowSpan {
    first_sample: u64,
    sample_count: u64,
}

impl ArchiveDecode {
    fn new(sources: impl IntoIterator<Item = Source>) -> Self {
        Self {
            waiting: sources.into_iter().collect(),
            source: None,
            step: Step::Idle,
            sample_count: 0,
            window: WindowIndex(0),
        }
    }
}

impl Take {
    pub(super) fn begin_replay(&mut self, request: &ReplayRequest) {
        let sources: Vec<Source> = LANE_ORDER
            .into_iter()
            .filter(|source| request.sources.contains(source))
            .collect();
        if !self.is_streaming {
            self.decode_archives(sources);
            return;
        }
        let configured = self.configured_sources();
        let preparing: BTreeSet<Source> = sources
            .iter()
            .copied()
            .filter(|source| configured.contains(source))
            .collect();
        let mut decode = ArchiveDecode::new(sources);
        decode.step = Step::PreparingLanes(preparing.clone());
        self.decode = Some(decode);
        self.phase = Phase::DecodingArchive;
        if preparing.is_empty() {
            self.begin_streaming_replay();
        }
        for source in preparing {
            self.request(Request::PrepareRecognizer { source });
        }
    }

    pub(super) fn decode_archives(&mut self, sources: Vec<Source>) {
        self.decode = Some(ArchiveDecode::new(sources));
        self.phase = Phase::DecodingArchive;
        self.decode_next_source();
    }

    pub(super) fn decoder_prepared(&mut self, source: Source, result: Result<(), Failure>) {
        if let Some(decode) = &mut self.decode
            && let Step::PreparingLanes(remaining) = &mut decode.step
        {
            remaining.remove(&source);
            let all_prepared = remaining.is_empty();
            match result {
                Err(failure) => self.fail_call(failure),
                Ok(()) if all_prepared => self.begin_streaming_replay(),
                Ok(()) => {}
            }
            return;
        }
        if !self.finish_step(source, |step| *step == Step::Preparing) {
            return;
        }
        match result {
            Ok(()) => self.read_next_window(source),
            Err(failure) => self.fail_decoding(source, &failure),
        }
    }

    pub(super) fn archive_inspected(&mut self, source: Source, result: Result<u64, Failure>) {
        if !self.finish_step(source, |step| *step == Step::Inspecting) {
            return;
        }
        let sample_count = match result {
            Ok(sample_count) => sample_count,
            Err(failure) => {
                self.fail_decoding(source, &failure);
                return;
            }
        };
        self.lane(source).archive_has_frames = Some(sample_count > 0);
        if sample_count == 0 {
            if self.is_streaming {
                self.decode_next_source();
            } else {
                let failure = lane_failure(
                    FailureModule::Stt,
                    code::DEFERRED_EMPTY_ARCHIVE,
                    source,
                    "the After-Stop audio archive is empty",
                );
                self.fail_decoding(source, &failure);
            }
            return;
        }
        if self.is_replay {
            let length = seconds_at(sample_count);
            self.duration_seconds = Some(self.duration_seconds.unwrap_or(0.0).max(length));
        }
        if let Some(decode) = &mut self.decode {
            decode.sample_count = sample_count;
            decode.window = WindowIndex(0);
        }
        if self.is_streaming {
            self.read_next_window(source);
        } else {
            self.begin_step(Step::Preparing, Request::PrepareRecognizer { source });
        }
    }

    pub(super) fn archive_read(
        &mut self,
        source: Source,
        start_sample: u64,
        result: Result<Audio, Failure>,
    ) {
        let mut asked = None;
        let is_expected = self.finish_step(source, |step| match step {
            Step::Reading(span) if span.first_sample == start_sample => {
                asked = Some(*span);
                true
            }
            _ => false,
        });
        let (true, Some(asked)) = (is_expected, asked) else {
            return;
        };
        match result {
            Ok(samples) if samples.len() as u64 == asked.sample_count => {
                self.decode_window(source, asked, samples);
            }
            Ok(samples) => {
                let failure = lane_failure(
                    FailureModule::Stt,
                    if self.is_streaming {
                        code::REPLAY_SHORT_READ
                    } else {
                        code::DEFERRED_SHORT_READ
                    },
                    source,
                    format!(
                        "the archive returned {} of {} requested samples at sample {start_sample}",
                        samples.len(),
                        asked.sample_count
                    ),
                );
                self.fail_decoding(source, &failure);
            }
            Err(failure) => self.fail_decoding(source, &failure),
        }
    }

    pub(super) fn window_decoded(
        &mut self,
        source: Source,
        window: WindowIndex,
        failure: Option<Failure>,
        lost_text: bool,
    ) {
        let is_current = self
            .decode
            .as_ref()
            .is_some_and(|decode| decode.window == window);
        if !is_current || !self.finish_step(source, |step| *step == Step::Decoding) {
            return;
        }
        let failure = failure.or_else(|| {
            lost_text.then(|| {
                lane_failure(
                    FailureModule::Stt,
                    if self.is_streaming {
                        code::REPLAY_NO_FINAL
                    } else {
                        code::DEFERRED_NO_FINAL
                    },
                    source,
                    format!("decoding window {} ended without a final result", window.0),
                )
            })
        });
        if let Some(failure) = failure {
            self.fail_decoding(source, &failure);
            return;
        }
        if let Some(decode) = &mut self.decode {
            decode.window = window.next();
        }
        self.read_next_window(source);
    }

    pub(super) fn fail_decoding(&mut self, source: Source, failure: &Failure) {
        let Some(decode) = &mut self.decode else {
            return;
        };
        if decode.source != Some(source) {
            return;
        }
        match mem::replace(&mut decode.step, Step::Idle) {
            Step::Inspecting | Step::Reading(_) => {
                self.request(Request::CancelArchiveRead { source });
            }
            Step::Preparing | Step::Decoding => {
                self.request(Request::CancelRecognition { source });
            }
            Step::Idle | Step::PreparingLanes(_) => {}
        }
        self.disarm_deadline();
        let recovered = self.lane(source).recognition.abandon();
        self.release(recovered);
        self.note_failure(source, failure);
        self.decode_next_source();
    }

    pub(super) fn decode_deadline_passed(&mut self, allowed: f64) {
        let Some((source, step)) = self
            .decode
            .as_ref()
            .and_then(|decode| Some((decode.source?, decode.step.clone())))
        else {
            return;
        };
        let (operation, deferred_code, replay_code) = match step {
            Step::Inspecting | Step::Reading(_) => (
                "reading the archive",
                code::DEFERRED_DEADLINE,
                code::REPLAY_READER_DEADLINE,
            ),
            Step::Preparing => (
                "preparing the model",
                code::DEFERRED_PREPARE_DEADLINE,
                code::REPLAY_DEADLINE,
            ),
            Step::Decoding => (
                "decoding a window",
                code::DEFERRED_DEADLINE,
                code::REPLAY_DEADLINE,
            ),
            Step::Idle | Step::PreparingLanes(_) => return,
        };
        let (module, code) = if self.is_streaming {
            (FailureModule::Session, replay_code)
        } else {
            (FailureModule::Stt, deferred_code)
        };
        let failure = lane_failure(
            module,
            code,
            source,
            format!("{operation} exceeded allowed={allowed}s"),
        );
        self.fail_decoding(source, &failure);
    }

    fn begin_streaming_replay(&mut self) {
        self.emit(Event::StateChanged(MeetingState::Transcribing));
        self.decode_next_source();
    }

    fn decode_next_source(&mut self) {
        while let Some(source) = self
            .decode
            .as_mut()
            .and_then(|decode| decode.waiting.pop_front())
        {
            if !self.lane(source).is_configured {
                let failure = lane_failure(
                    FailureModule::Session,
                    code::REPLAY_SOURCE_UNAVAILABLE,
                    source,
                    "no speech recognition is configured for this lane",
                );
                self.note_failure(source, &failure);
                continue;
            }
            if let Some(decode) = &mut self.decode {
                decode.source = Some(source);
            }
            self.begin_step(Step::Inspecting, Request::InspectArchive { source });
            return;
        }
        self.decode = None;
        self.phase = Phase::ClosingArchive;
    }

    fn read_next_window(&mut self, source: Source) {
        let grid = if self.is_streaming {
            self.lane(source).grid
        } else {
            Grid::DELIVERY
        };
        let Some(decode) = &self.decode else {
            return;
        };
        let first_sample = grid.first_sample(decode.window);
        let end_sample = grid
            .first_sample(decode.window.next())
            .min(decode.sample_count);
        if first_sample >= end_sample {
            self.decode_next_source();
            return;
        }
        let span = WindowSpan {
            first_sample,
            sample_count: end_sample - first_sample,
        };
        self.begin_step(
            Step::Reading(span),
            Request::ReadArchive {
                source,
                start_sample: span.first_sample,
                sample_count: span.sample_count,
            },
        );
    }

    fn decode_window(&mut self, source: Source, span: WindowSpan, samples: Audio) {
        let Some(window) = self.decode.as_ref().map(|decode| decode.window) else {
            return;
        };
        self.lane(source)
            .recognition
            .open_complete(window, span.first_sample, &samples);
        self.begin_step(
            Step::Decoding,
            Request::DecodeWindow {
                source,
                window,
                samples,
            },
        );
    }

    fn begin_step(&mut self, step: Step, request: Request) {
        if let Some(decode) = &mut self.decode {
            decode.step = step;
        }
        self.request(request);
        self.arm_deadline();
    }

    fn finish_step(&mut self, source: Source, mut is_awaited: impl FnMut(&Step) -> bool) -> bool {
        let Some(decode) = &mut self.decode else {
            return false;
        };
        if decode.source != Some(source) || !is_awaited(&decode.step) {
            return false;
        }
        decode.step = Step::Idle;
        self.disarm_deadline();
        true
    }
}
