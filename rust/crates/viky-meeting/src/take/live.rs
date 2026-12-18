use std::mem;

use crate::failure::{Failure, FailureModule, code, lane_failure};
use crate::labeller::{Audio, DiarizerShape, LabelMode, LabelOutput, LaneLabeller};
use crate::protocol::{Event, Request, SourceState};
use crate::recognition::MAXIMUM_UNSETTLED_WINDOWS;
use crate::segment::{Source, WindowIndex};
use crate::timeline::{Grid, seconds_at};

use super::lane::Labelling;
use super::{Archive, Phase, Take};

const LEVEL_INTERVAL_SECONDS: f64 = 0.2;

impl Take {
    pub(super) fn open_labeller(&mut self, source: Source) {
        let known_speakers = if source == Source::System {
            mem::take(&mut self.known_speakers)
        } else {
            Vec::new()
        };
        let labeller = LaneLabeller::with_ids(
            source,
            LabelMode::Live(Grid::DELIVERY),
            known_speakers,
            self.ids.fork(),
        );
        self.lane(source).labelling = Some(Labelling::Running(Box::new(labeller)));
        self.request(Request::OpenDiarizer { source });
    }

    pub(super) fn captured(
        &mut self,
        source: Source,
        start_seconds: f64,
        end_seconds: f64,
        samples: Audio,
    ) {
        let accepts_audio = matches!(
            self.phase,
            Phase::OpeningMicrophone | Phase::Recording | Phase::StoppingCapture
        );
        if !accepts_audio || !self.lane(source).delivers_audio {
            return;
        }
        let placed = self
            .lane(source)
            .timeline
            .place(start_seconds, end_seconds, samples.len());
        let first_sample = match placed {
            Ok(first_sample) => first_sample,
            Err(error) => {
                let failure =
                    lane_failure(FailureModule::Session, code::SOURCE_FAILED, source, error);
                if self.is_streaming {
                    self.fail_lane(source, &failure);
                } else {
                    self.lose_capture(source, &failure);
                }
                return;
            }
        };
        self.captured_seconds = self
            .captured_seconds
            .max(seconds_at(first_sample + samples.len() as u64));

        if let Some(Labelling::Running(labeller)) = &mut self.lane(source).labelling {
            let outputs = labeller.append(first_sample, samples.clone());
            self.apply_labels(source, outputs);
        }
        if self.archive == Archive::Open {
            self.request(Request::AppendArchive {
                source,
                start_sample: first_sample,
                samples: samples.clone(),
            });
        }
        if self.counts_frames {
            self.lane(source).archive_has_frames = Some(true);
        }
        if self.lane(source).refuses_archive {
            return;
        }
        self.report_signal(source, end_seconds - self.started_at, &samples);
        self.recognize(source, first_sample, &samples);
    }

    fn report_signal(&mut self, source: Source, packet_end: f64, samples: &[f32]) {
        let has_signal = samples.iter().any(|&sample| sample != 0.0);
        let shows_state = self.is_streaming || self.lane(source).failures.primary().is_none();
        let lane = self.lane(source);
        lane.saw_signal |= has_signal;
        let level_is_due = lane
            .last_level_at
            .is_none_or(|last| packet_end - last >= LEVEL_INTERVAL_SECONDS);
        if level_is_due {
            lane.last_level_at = Some(packet_end);
            self.emit(Event::SourceLevel(source, level_dbfs(samples)));
        }
        if shows_state {
            let state = if has_signal {
                SourceState::Active
            } else {
                SourceState::WaitingForSignal
            };
            self.emit_source_state(source, state);
        }
    }

    fn recognize(&mut self, source: Source, first_sample: u64, samples: &Audio) {
        let grid = self.lane(source).grid;
        let mut offset = 0;
        while offset < samples.len() {
            let Some(current) = self.lane(source).recognition.feeding_window() else {
                return;
            };
            let part_start = first_sample + offset as u64;
            let window = grid.window_at(part_start).max(current);
            if window > current && !self.advance_window(source, window) {
                return;
            }
            let until_edge = (grid.first_sample(window.next()) - part_start) as usize;
            let count = until_edge.min(samples.len() - offset);
            let part: Audio = if count == samples.len() {
                samples.clone()
            } else {
                Audio::from(&samples[offset..offset + count])
            };
            let recognition = &mut self.lane(source).recognition;
            if let Err(failure) = recognition.reserve(window, count) {
                self.fail_lane(source, &failure);
                return;
            }
            recognition.record_audio(part_start, &part);
            self.request(Request::FeedRecognition {
                source,
                window,
                samples: part,
            });
            offset += count;
        }
    }

    fn advance_window(&mut self, source: Source, window: WindowIndex) -> bool {
        let unsettled = self.lane(source).recognition.unsettled_windows();
        if unsettled >= MAXIMUM_UNSETTLED_WINDOWS {
            let failure = lane_failure(
                FailureModule::Session,
                code::WINDOW_BACKLOG,
                source,
                format!(
                    "recognition fell behind the recording; max_unsettled_windows={MAXIMUM_UNSETTLED_WINDOWS}, buffered_windows={unsettled}, asked_windows={}",
                    unsettled + 1
                ),
            );
            self.fail_lane(source, &failure);
            return false;
        }
        self.finish_feeding(source);
        self.open_window(source, window);
        true
    }

    pub(super) fn open_window(&mut self, source: Source, window: WindowIndex) {
        let lane = self.lane(source);
        let first_sample = lane.grid.first_sample(window);
        let end_sample = lane.grid.first_sample(window.next());
        lane.recognition.open(window, first_sample, end_sample);
        self.request(Request::OpenRecognition { source, window });
    }

    pub(super) fn finish_feeding(&mut self, source: Source) {
        if let Some(window) = self.lane(source).recognition.stop_feeding() {
            self.request(Request::FinishRecognition { source, window });
        }
    }

    pub(super) fn recognition_ended(
        &mut self,
        source: Source,
        window: WindowIndex,
        failure: Option<Failure>,
    ) {
        if !self.accepts_text() {
            return;
        }
        let Some(end) = self.lane(source).recognition.end_stream(window) else {
            return;
        };
        self.release(end.segments);
        if self.decode.is_some() {
            self.window_decoded(source, window, failure, end.lost_text);
            return;
        }
        let failure = failure.or_else(|| {
            end.lost_text.then(|| {
                lane_failure(
                    FailureModule::Stt,
                    code::NO_FINAL,
                    source,
                    format!(
                        "recognition of window {} ended without a final result",
                        window.0
                    ),
                )
            })
        });
        if let Some(failure) = failure {
            self.fail_lane(source, &failure);
        }
    }

    pub(super) fn diarizer_opened(
        &mut self,
        source: Source,
        result: Result<DiarizerShape, Failure>,
    ) {
        if !self.accepts_text() {
            return;
        }
        let Some(Labelling::Running(labeller)) = &mut self.lane(source).labelling else {
            return;
        };
        match result {
            Ok(shape) => {
                let outputs = labeller.opened(shape);
                self.apply_labels(source, outputs);
            }
            Err(failure) => self.stop_labelling(source, failure),
        }
    }

    pub(super) fn apply_labels(&mut self, source: Source, outputs: Vec<LabelOutput>) {
        for output in outputs {
            match output {
                LabelOutput::Request(request) => self.request(Request::Label { source, request }),
                LabelOutput::Window(window) => {
                    self.labelled_windows.push(window.clone());
                    self.emit(Event::WindowLabelled(window));
                }
                LabelOutput::Segments(_) => {}
                LabelOutput::Remap { from, to, name } => {
                    for window in &mut self.labelled_windows {
                        window.rename_speaker(&from, &to);
                    }
                    self.emit(Event::SpeakerRemapped { from, to, name });
                }
                LabelOutput::Finished { end_seconds } => {
                    let finished = Labelling::Finished { end_seconds };
                    let previous = self.lane(source).labelling.replace(finished);
                    if source == Source::System
                        && let Some(Labelling::Running(labeller)) = previous
                    {
                        self.speakers = labeller.speakers();
                    }
                }
                LabelOutput::Failed(failure) => self.stop_labelling(source, failure),
            }
        }
    }

    pub(super) fn stop_labelling(&mut self, source: Source, failure: Failure) {
        if !self.lane(source).labels_are_running() {
            return;
        }
        self.lane(source).labelling = Some(Labelling::Stopped);
        self.request(Request::CancelLabelling { source });
        self.emit(Event::LabellingStopped(source, failure));
    }

    pub(super) fn abandon_recognition(&mut self, source: Source, allowed: f64) {
        let recognition = &mut self.lane(source).recognition;
        if !recognition.has_open_streams() {
            return;
        }
        let has_unsettled_text = recognition.unsettled_windows() > 0;
        let recovered = recognition.abandon();
        self.request(Request::CancelRecognition { source });
        self.release(recovered);
        if has_unsettled_text && self.lane(source).failures.primary().is_none() {
            let failure = lane_failure(
                FailureModule::Session,
                code::STT_DEADLINE,
                source,
                format!("speech recognition finalization exceeded allowed={allowed}s"),
            );
            self.note_failure(source, &failure);
        }
    }
}

fn level_dbfs(samples: &[f32]) -> f32 {
    const SILENCE_RMS: f64 = 1e-7;
    let energy: f64 = samples
        .iter()
        .map(|&sample| f64::from(sample) * f64::from(sample))
        .sum();
    let rms = if samples.is_empty() {
        0.0
    } else {
        (energy / samples.len() as f64).sqrt()
    };
    (20.0 * rms.max(SILENCE_RMS).log10()).clamp(-160.0, 0.0) as f32
}
