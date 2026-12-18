use std::ptr;

use viky_meeting::{
    Audio, Call, DeviceSelection, Effect, Epoch, Event, LabelRequest, LabelledWindow, LaneOutcome,
    MeetingResult, MeetingState, PassEffect, Request, Segment, Source, SourceState, SpeakerProfile,
};

use super::abi::*;
use crate::abi::VeSamples;
use crate::encode::BatchStorage;

pub(crate) struct OwnedBatch {
    batch: VeMeetingBatch,
    _storage: BatchStorage,
}

impl OwnedBatch {
    pub(crate) fn empty() -> Self {
        Self {
            batch: VeMeetingBatch::EMPTY,
            _storage: BatchStorage::default(),
        }
    }

    pub(crate) fn effects(effects: Vec<Effect>) -> Self {
        Self::encode(effects, BatchStorage::meeting_effect)
    }

    pub(crate) fn pass_effects(effects: Vec<PassEffect>) -> Self {
        Self::encode(effects, BatchStorage::pass_effect)
    }

    fn encode<T>(effects: Vec<T>, encode: fn(&mut BatchStorage, T) -> VeMeetingEffect) -> Self {
        let mut storage = BatchStorage::default();
        let records: Vec<VeMeetingEffect> = effects
            .into_iter()
            .map(|effect| encode(&mut storage, effect))
            .collect();
        Self {
            batch: VeMeetingBatch {
                effect_count: records.len() as u64,
                effects: storage.keep(records),
                ..VeMeetingBatch::EMPTY
            },
            _storage: storage,
        }
    }

    pub(crate) fn segments(segments: Vec<Segment>) -> Self {
        let mut storage = BatchStorage::default();
        let (segments, segment_count) = storage.meeting_segments(segments);
        Self {
            batch: VeMeetingBatch {
                segments,
                segment_count,
                ..VeMeetingBatch::EMPTY
            },
            _storage: storage,
        }
    }

    pub(crate) fn into_raw(self) -> VeMeetingBatch {
        let batch = self.batch;
        if batch.effect_count == 0 && batch.segment_count == 0 {
            return VeMeetingBatch::EMPTY;
        }
        VeMeetingBatch {
            storage: Box::into_raw(Box::new(self)).cast(),
            ..batch
        }
    }

    pub(crate) unsafe fn release(batch: VeMeetingBatch) {
        if !batch.storage.is_null() {
            drop(unsafe { Box::from_raw(batch.storage.cast::<OwnedBatch>()) });
        }
    }
}

impl BatchStorage {
    fn meeting_effect(&mut self, effect: Effect) -> VeMeetingEffect {
        match effect {
            Effect::Emit(event) => self.meeting_event(event),
            Effect::Request { epoch, request } => self.meeting_request(epoch, request),
            Effect::Returned { call, result } => VeMeetingEffect {
                call: match call {
                    Call::Start => VE_MEETING_CALL_START,
                    Call::Replay => VE_MEETING_CALL_REPLAY,
                },
                failure: result
                    .err()
                    .map_or(ptr::null(), |failure| self.failure(failure.into())),
                ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_RETURNED)
            },
            Effect::Settled(result) => VeMeetingEffect {
                result: self.meeting_result(*result),
                ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_SETTLED)
            },
        }
    }

    fn pass_effect(&mut self, effect: PassEffect) -> VeMeetingEffect {
        match effect {
            PassEffect::Request(request) => self.meeting_request(Epoch(0), request),
            PassEffect::Progress {
                labelled_samples,
                total_samples,
            } => VeMeetingEffect {
                sample: labelled_samples,
                sample_count: total_samples,
                ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_PASS_PROGRESS)
            },
            PassEffect::Failed { source, failure } => VeMeetingEffect {
                failure: self.failure(failure.into()),
                ..sourced(VE_MEETING_EFFECT_SOURCE_FAILED, source)
            },
            PassEffect::Finished { segments, speakers } => {
                let (segments, segment_count) = self.meeting_segments(segments);
                let (speakers, speaker_count) = self.meeting_speakers(speakers);
                let result = VeMeetingResult {
                    state: VE_MEETING_STATE_COMPLETED,
                    reserved: 0,
                    duration_seconds: 0.0,
                    segments,
                    segment_count,
                    windows: ptr::null(),
                    window_count: 0,
                    lanes: ptr::null(),
                    lane_count: 0,
                    speakers,
                    speaker_count,
                };
                VeMeetingEffect {
                    result: self.record(result),
                    ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_PASS_FINISHED)
                }
            }
        }
    }

    fn meeting_event(&mut self, event: Event) -> VeMeetingEffect {
        match event {
            Event::StateChanged(state) => VeMeetingEffect {
                state: meeting_state(state),
                ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_STATE_CHANGED)
            },
            Event::SourceState(source, state) => {
                let (state, failure) = match state {
                    SourceState::WaitingForSignal => {
                        (VE_MEETING_SOURCE_STATE_WAITING_FOR_SIGNAL, ptr::null())
                    }
                    SourceState::Active => (VE_MEETING_SOURCE_STATE_ACTIVE, ptr::null()),
                    SourceState::Failed(failure) => {
                        (VE_MEETING_SOURCE_STATE_FAILED, self.failure(failure.into()))
                    }
                };
                VeMeetingEffect {
                    state,
                    failure,
                    ..sourced(VE_MEETING_EFFECT_SOURCE_STATE, source)
                }
            }
            Event::SourceLevel(source, level_dbfs) => VeMeetingEffect {
                level_dbfs,
                ..sourced(VE_MEETING_EFFECT_SOURCE_LEVEL, source)
            },
            Event::TranscriptPreview(source, text) => VeMeetingEffect {
                text: self.text(text),
                ..sourced(VE_MEETING_EFFECT_TRANSCRIPT_PREVIEW, source)
            },
            Event::TranscriptSegment(segment) => {
                let source = segment.source();
                let segment = self.meeting_segment(&segment);
                VeMeetingEffect {
                    segment: self.record(segment),
                    ..sourced(VE_MEETING_EFFECT_TRANSCRIPT_SEGMENT, source)
                }
            }
            Event::WindowLabelled(window) => {
                let source = window.source;
                let window = self.meeting_window(window);
                VeMeetingEffect {
                    labelled_window: self.record(window),
                    ..sourced(VE_MEETING_EFFECT_WINDOW_LABELLED, source)
                }
            }
            Event::SpeakerRemapped { from, to, name } => VeMeetingEffect {
                text: self.text(from.as_str().to_owned()),
                detail: self.text(to.as_str().to_owned()),
                name: self.optional_text(name),
                ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_SPEAKER_REMAPPED)
            },
            Event::LabellingStopped(source, failure) => VeMeetingEffect {
                failure: self.failure(failure.into()),
                ..sourced(VE_MEETING_EFFECT_LABELLING_STOPPED, source)
            },
            Event::SourceFailed(source, failure) => VeMeetingEffect {
                failure: self.failure(failure.into()),
                ..sourced(VE_MEETING_EFFECT_SOURCE_FAILED, source)
            },
            Event::Finished(result) => VeMeetingEffect {
                result: self.meeting_result(*result),
                ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_FINISHED)
            },
        }
    }

    fn meeting_request(&mut self, epoch: Epoch, request: Request) -> VeMeetingEffect {
        let effect = match request {
            Request::PrepareRecognizer { source } => {
                sourced(VE_MEETING_EFFECT_PREPARE_RECOGNIZER, source)
            }
            Request::OpenArchive => VeMeetingEffect::tagged(VE_MEETING_EFFECT_OPEN_ARCHIVE),
            Request::AppendArchive {
                source,
                start_sample,
                samples,
            } => VeMeetingEffect {
                sample: start_sample,
                samples: self.meeting_audio(samples),
                ..sourced(VE_MEETING_EFFECT_APPEND_ARCHIVE, source)
            },
            Request::CloseArchive => VeMeetingEffect::tagged(VE_MEETING_EFFECT_CLOSE_ARCHIVE),
            Request::OpenDiarizer { source } => sourced(VE_MEETING_EFFECT_OPEN_DIARIZER, source),
            Request::Label { source, request } => self.meeting_label_request(source, request),
            Request::StartSystemCapture => {
                sourced(VE_MEETING_EFFECT_START_SYSTEM_CAPTURE, Source::System)
            }
            Request::StartMicrophoneCapture { device } => {
                let effect = sourced(
                    VE_MEETING_EFFECT_START_MICROPHONE_CAPTURE,
                    Source::Microphone,
                );
                match device {
                    DeviceSelection::SystemDefault => effect,
                    DeviceSelection::Device { uid, model_id } => VeMeetingEffect {
                        text: self.text(uid),
                        detail: self.optional_text(model_id),
                        ..effect
                    },
                }
            }
            Request::StopCapture { source } => sourced(VE_MEETING_EFFECT_STOP_CAPTURE, source),
            Request::OpenRecognition { source, window } => VeMeetingEffect {
                window: window.0,
                ..sourced(VE_MEETING_EFFECT_OPEN_RECOGNITION, source)
            },
            Request::FeedRecognition {
                source,
                window,
                samples,
            } => VeMeetingEffect {
                window: window.0,
                samples: self.meeting_audio(samples),
                ..sourced(VE_MEETING_EFFECT_FEED_RECOGNITION, source)
            },
            Request::FinishRecognition { source, window } => VeMeetingEffect {
                window: window.0,
                ..sourced(VE_MEETING_EFFECT_FINISH_RECOGNITION, source)
            },
            Request::DecodeWindow {
                source,
                window,
                samples,
            } => VeMeetingEffect {
                window: window.0,
                samples: self.meeting_audio(samples),
                ..sourced(VE_MEETING_EFFECT_DECODE_WINDOW, source)
            },
            Request::InspectArchive { source } => {
                sourced(VE_MEETING_EFFECT_INSPECT_ARCHIVE, source)
            }
            Request::ReadArchive {
                source,
                start_sample,
                sample_count,
            } => VeMeetingEffect {
                sample: start_sample,
                sample_count,
                ..sourced(VE_MEETING_EFFECT_READ_ARCHIVE, source)
            },
            Request::StartTimer { timer, seconds } => VeMeetingEffect {
                operation: timer.0,
                seconds,
                ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_START_TIMER)
            },
            Request::CancelTimer { timer } => VeMeetingEffect {
                operation: timer.0,
                ..VeMeetingEffect::tagged(VE_MEETING_EFFECT_CANCEL_TIMER)
            },
            Request::CancelRecognition { source } => {
                sourced(VE_MEETING_EFFECT_CANCEL_RECOGNITION, source)
            }
            Request::CancelLabelling { source } => {
                sourced(VE_MEETING_EFFECT_CANCEL_LABELLING, source)
            }
            Request::CancelArchiveRead { source } => {
                sourced(VE_MEETING_EFFECT_CANCEL_ARCHIVE_READ, source)
            }
            Request::CancelTake => VeMeetingEffect::tagged(VE_MEETING_EFFECT_CANCEL_TAKE),
        };
        VeMeetingEffect {
            epoch: epoch.0,
            ..effect
        }
    }

    fn meeting_label_request(&mut self, source: Source, request: LabelRequest) -> VeMeetingEffect {
        let (tag, operation, samples) = match request {
            LabelRequest::Diarize { operation, samples } => {
                (VE_MEETING_EFFECT_DIARIZE, operation, Some(samples))
            }
            LabelRequest::FinishDiarizer { operation } => {
                (VE_MEETING_EFFECT_FINISH_DIARIZER, operation, None)
            }
            LabelRequest::Embed { operation, samples } => {
                (VE_MEETING_EFFECT_EMBED, operation, Some(samples))
            }
            LabelRequest::DecodeTurn { operation, samples } => {
                (VE_MEETING_EFFECT_DECODE_TURN, operation, Some(samples))
            }
        };
        VeMeetingEffect {
            operation: operation.0,
            samples: samples.map_or(NO_SAMPLES, |samples| self.meeting_audio(samples)),
            ..sourced(tag, source)
        }
    }

    fn meeting_result(&mut self, result: MeetingResult) -> *const VeMeetingResult {
        let lanes: Vec<VeMeetingLane> = Source::ALL
            .into_iter()
            .map(|source| VeMeetingLane {
                source: source_tag(source),
                outcome: match result.lane_outcomes.get(&source) {
                    None => VE_MEETING_OUTCOME_UNREPORTED,
                    Some(LaneOutcome::Off) => VE_MEETING_OUTCOME_OFF,
                    Some(LaneOutcome::Captured) => VE_MEETING_OUTCOME_CAPTURED,
                    Some(LaneOutcome::Empty) => VE_MEETING_OUTCOME_EMPTY,
                    Some(LaneOutcome::Truncated) => VE_MEETING_OUTCOME_TRUNCATED,
                },
                archive_has_frames: fact(result.archive_contains_frames.get(&source)),
                labelling_complete: fact(result.labelling_complete.get(&source)),
                failure: result
                    .source_failures
                    .get(&source)
                    .map_or(ptr::null(), |failure| self.failure(failure.clone().into())),
            })
            .collect();
        let windows: Vec<VeMeetingWindow> = result
            .labelled_windows
            .into_iter()
            .map(|window| self.meeting_window(window))
            .collect();
        let (speakers, speaker_count) = self.meeting_speakers(result.speakers);
        let (segments, segment_count) = self.meeting_segments(result.raw_segments);
        let record = VeMeetingResult {
            state: meeting_state(result.state),
            reserved: 0,
            duration_seconds: result.duration_seconds,
            segments,
            segment_count,
            window_count: windows.len() as u64,
            windows: self.keep(windows),
            lane_count: lanes.len() as u64,
            lanes: self.keep(lanes),
            speakers,
            speaker_count,
        };
        self.record(record)
    }

    fn meeting_segments(&mut self, segments: Vec<Segment>) -> (*const VeMeetingSegment, u64) {
        let records: Vec<VeMeetingSegment> = segments
            .iter()
            .map(|segment| self.meeting_segment(segment))
            .collect();
        let count = records.len() as u64;
        (self.keep(records), count)
    }

    fn meeting_segment(&mut self, segment: &Segment) -> VeMeetingSegment {
        VeMeetingSegment {
            id: segment.id().to_bytes(),
            source: source_tag(segment.source()),
            reserved: 0,
            start_seconds: segment.start_seconds(),
            end_seconds: segment.end_seconds(),
            text: self.text(segment.text().to_owned()),
            speaker: self.optional_text(segment.speaker().map(|id| id.as_str().to_owned())),
        }
    }

    fn meeting_window(&mut self, window: LabelledWindow) -> VeMeetingWindow {
        let (segments, segment_count) = self.meeting_segments(window.segments);
        VeMeetingWindow {
            source: source_tag(window.source),
            reserved: 0,
            index: window.index.0,
            start_seconds: window.start_seconds,
            end_seconds: window.end_seconds,
            segments,
            segment_count,
        }
    }

    fn meeting_speakers(
        &mut self,
        speakers: Vec<SpeakerProfile>,
    ) -> (*const VeMeetingSpeaker, u64) {
        let records: Vec<VeMeetingSpeaker> = speakers
            .into_iter()
            .map(|speaker| self.meeting_speaker(speaker))
            .collect();
        let count = records.len() as u64;
        (self.keep(records), count)
    }

    fn meeting_speaker(&mut self, speaker: SpeakerProfile) -> VeMeetingSpeaker {
        VeMeetingSpeaker {
            id: self.text(speaker.id.as_str().to_owned()),
            name: self.optional_text(speaker.name),
            embedding: VeSamples {
                count: speaker.embedding.len() as u64,
                data: self.keep(speaker.embedding),
            },
        }
    }

    fn meeting_audio(&mut self, samples: Audio) -> VeSamples {
        let record = VeSamples {
            data: samples.as_ptr(),
            count: samples.len() as u64,
        };
        self.record(samples);
        record
    }
}

fn sourced(tag: u32, source: Source) -> VeMeetingEffect {
    VeMeetingEffect {
        source: source_tag(source),
        ..VeMeetingEffect::tagged(tag)
    }
}

fn source_tag(source: Source) -> u32 {
    match source {
        Source::Microphone => VE_MEETING_SOURCE_MICROPHONE,
        Source::System => VE_MEETING_SOURCE_SYSTEM,
    }
}

fn fact(value: Option<&bool>) -> u32 {
    match value {
        None => VE_MEETING_FACT_UNREPORTED,
        Some(false) => VE_MEETING_FACT_NO,
        Some(true) => VE_MEETING_FACT_YES,
    }
}

fn meeting_state(state: MeetingState) -> u32 {
    match state {
        MeetingState::Idle => VE_MEETING_STATE_IDLE,
        MeetingState::Preparing => VE_MEETING_STATE_PREPARING,
        MeetingState::Recording => VE_MEETING_STATE_RECORDING,
        MeetingState::Stopping => VE_MEETING_STATE_STOPPING,
        MeetingState::Transcribing => VE_MEETING_STATE_TRANSCRIBING,
        MeetingState::Completed => VE_MEETING_STATE_COMPLETED,
        MeetingState::Partial => VE_MEETING_STATE_PARTIAL,
        MeetingState::Failed => VE_MEETING_STATE_FAILED,
        MeetingState::Cancelled => VE_MEETING_STATE_CANCELLED,
    }
}
