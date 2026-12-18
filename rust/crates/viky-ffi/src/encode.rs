use std::any::Any;
use std::ptr;

use viky_core::{
    CancelReason, DeviceEvent, Effect, EngineEvent, EngineFailure, FailureKind, ModuleKind,
    PolicyVerdict, SessionState, Stage, Transcript, TranscriptState, TurnOrigin, TurnTiming,
};

use crate::abi::*;

pub(crate) struct OwnedBatch {
    effects: *const VeEffect,
    count: u64,
    _storage: BatchStorage,
}

#[derive(Default)]
pub(crate) struct BatchStorage {
    buffers: Vec<Box<dyn Any>>,
}

impl OwnedBatch {
    pub(crate) fn encode(effects: Vec<Effect>) -> Self {
        let mut storage = BatchStorage::default();
        let records: Vec<VeEffect> = effects
            .into_iter()
            .map(|effect| storage.effect(effect))
            .collect();
        let count = records.len() as u64;
        let effects = storage.keep(records);
        Self {
            effects,
            count,
            _storage: storage,
        }
    }

    pub(crate) fn into_raw(self) -> VeBatch {
        if self.count == 0 {
            return VeBatch::EMPTY;
        }
        VeBatch {
            effects: self.effects,
            count: self.count,
            storage: Box::into_raw(Box::new(self)).cast(),
        }
    }

    pub(crate) unsafe fn release(batch: VeBatch) {
        if !batch.storage.is_null() {
            drop(unsafe { Box::from_raw(batch.storage.cast::<OwnedBatch>()) });
        }
    }
}

impl BatchStorage {
    pub(crate) fn keep<T: 'static>(&mut self, items: Vec<T>) -> *const T {
        let data = items.as_ptr();
        self.buffers.push(Box::new(items));
        data
    }

    pub(crate) fn record<T: 'static>(&mut self, item: T) -> *const T {
        self.keep(vec![item])
    }

    pub(crate) fn text(&mut self, text: String) -> VeText {
        let bytes = text.into_bytes();
        VeText {
            count: bytes.len() as u64,
            data: self.keep(bytes),
            present: 1,
            reserved: 0,
        }
    }

    pub(crate) fn optional_text(&mut self, text: Option<String>) -> VeText {
        text.map_or(VeText::ABSENT, |text| self.text(text))
    }

    fn effect(&mut self, effect: Effect) -> VeEffect {
        match effect {
            Effect::Emit(event) => {
                let event = self.event(event);
                VeEffect {
                    event: self.record(event),
                    ..VeEffect::tagged(VE_EFFECT_EMIT)
                }
            }
            Effect::ResetTake => VeEffect::tagged(VE_EFFECT_RESET_TAKE),
            Effect::AdmitAudio { to_take, to_stt } => VeEffect {
                admission: if to_take { VE_ADMIT_TO_TAKE } else { 0 }
                    | if to_stt { VE_ADMIT_TO_STT } else { 0 },
                ..VeEffect::tagged(VE_EFFECT_ADMIT_AUDIO)
            },
            Effect::RetainTake { turn } => VeEffect {
                turn: turn.0,
                ..VeEffect::tagged(VE_EFFECT_RETAIN_TAKE)
            },
            Effect::DiscardTake => VeEffect::tagged(VE_EFFECT_DISCARD_TAKE),
            Effect::StartCapture { capture } => operation(VE_EFFECT_START_CAPTURE, capture.0),
            Effect::StopCapture { capture } => operation(VE_EFFECT_STOP_CAPTURE, capture.0),
            Effect::BeginBatchStt { stt } => operation(VE_EFFECT_BEGIN_BATCH_STT, stt.0),
            Effect::BeginStreamingStt { stt } => operation(VE_EFFECT_BEGIN_STREAMING_STT, stt.0),
            Effect::FinalizeStt { stt } => operation(VE_EFFECT_FINALIZE_STT, stt.0),
            Effect::CancelStt { stt } => operation(VE_EFFECT_CANCEL_STT, stt.0),
            Effect::StartTimer { timer, seconds } => VeEffect {
                seconds,
                ..operation(VE_EFFECT_START_TIMER, timer.0)
            },
            Effect::CancelTimer { timer } => operation(VE_EFFECT_CANCEL_TIMER, timer.0),
            Effect::UseAudioInput => VeEffect::tagged(VE_EFFECT_USE_AUDIO_INPUT),
            Effect::UseSpeech => VeEffect::tagged(VE_EFFECT_USE_SPEECH),
            Effect::ReleaseModules => VeEffect::tagged(VE_EFFECT_RELEASE_MODULES),
            Effect::FinishEvents => VeEffect::tagged(VE_EFFECT_FINISH_EVENTS),
        }
    }

    fn event(&mut self, event: EngineEvent) -> VeEvent {
        match event {
            EngineEvent::SessionState(state) => VeEvent {
                state: match state {
                    SessionState::Idle => VE_STATE_IDLE,
                    SessionState::Capturing => VE_STATE_CAPTURING,
                    SessionState::Transcribing => VE_STATE_TRANSCRIBING,
                    SessionState::Error => VE_STATE_ERROR,
                },
                ..VeEvent::tagged(VE_EVENT_SESSION_STATE)
            },
            EngineEvent::AudioLevel { rms, peak } => VeEvent {
                rms,
                peak,
                ..VeEvent::tagged(VE_EVENT_AUDIO_LEVEL)
            },
            EngineEvent::InputDevice(event) => {
                let event = self.device_event(event);
                VeEvent {
                    device_event: self.record(event),
                    ..VeEvent::tagged(VE_EVENT_INPUT_DEVICE)
                }
            }
            EngineEvent::TurnStarted { turn, origin } => VeEvent {
                turn: turn.0,
                origin: match origin {
                    TurnOrigin::Human => VE_ORIGIN_HUMAN,
                    TurnOrigin::Api => VE_ORIGIN_API,
                },
                ..VeEvent::tagged(VE_EVENT_TURN_STARTED)
            },
            EngineEvent::SttPartial {
                turn,
                text,
                state,
                language,
            } => VeEvent {
                turn: turn.0,
                text: self.text(text),
                transcript_state: transcript_state(state),
                language: self.optional_text(language),
                ..VeEvent::tagged(VE_EVENT_STT_PARTIAL)
            },
            EngineEvent::TurnCompleted {
                turn,
                transcript,
                timing,
            } => {
                let transcript = self.transcript(transcript);
                VeEvent {
                    turn: turn.0,
                    transcript: self.record(transcript),
                    ..timed(VE_EVENT_TURN_COMPLETED, timing)
                }
            }
            EngineEvent::TurnFailed {
                turn,
                failure,
                timing,
            } => VeEvent {
                turn: turn.0,
                failure: self.failure(failure),
                ..timed(VE_EVENT_TURN_FAILED, timing)
            },
            EngineEvent::TurnCancelled {
                turn,
                reason,
                verdict,
            } => {
                let (verdict, verdict_measured, verdict_limit) = match verdict {
                    None => (VE_VERDICT_NONE, 0.0, 0.0),
                    Some(PolicyVerdict::TooShort { seconds, minimum }) => {
                        (VE_VERDICT_TOO_SHORT, seconds, minimum)
                    }
                    Some(PolicyVerdict::TooQuiet {
                        peak_dbfs,
                        floor_dbfs,
                    }) => (VE_VERDICT_TOO_QUIET, peak_dbfs, floor_dbfs),
                };
                VeEvent {
                    turn: turn.0,
                    reason: match reason {
                        CancelReason::User => VE_CANCEL_USER,
                        CancelReason::Superseded => VE_CANCEL_SUPERSEDED,
                        CancelReason::Policy => VE_CANCEL_POLICY,
                    },
                    verdict,
                    verdict_measured,
                    verdict_limit,
                    ..VeEvent::tagged(VE_EVENT_TURN_CANCELLED)
                }
            }
            EngineEvent::TurnProgress {
                turn,
                stage,
                elapsed_seconds,
            } => VeEvent {
                turn: turn.0,
                stage: match stage {
                    Stage::Capture => VE_STAGE_CAPTURE,
                    Stage::Stt => VE_STAGE_STT,
                },
                elapsed_seconds,
                ..VeEvent::tagged(VE_EVENT_TURN_PROGRESS)
            },
            EngineEvent::CapabilityMissing {
                module: missing,
                command,
            } => VeEvent {
                module: module(missing),
                command: self.text(command.to_owned()),
                ..VeEvent::tagged(VE_EVENT_CAPABILITY_MISSING)
            },
            EngineEvent::EngineError { failure } => VeEvent {
                failure: self.failure(failure),
                ..VeEvent::tagged(VE_EVENT_ENGINE_ERROR)
            },
        }
    }

    pub(crate) fn failure(&mut self, failure: EngineFailure) -> *const VeFailure {
        let record = VeFailure {
            module: module(failure.module),
            kind: match failure.kind {
                FailureKind::Fatal => VE_FAILURE_FATAL,
                FailureKind::Recoverable => VE_FAILURE_RECOVERABLE,
            },
            code: self.text(failure.code),
            message: self.text(failure.message),
            underlying: self.optional_text(failure.underlying),
            retry_after_seconds: failure.retry_after_seconds.unwrap_or(0.0),
            has_retry_after: failure.retry_after_seconds.is_some().into(),
            retryable: match failure.retryable {
                None => VE_RETRYABLE_UNCLASSIFIED,
                Some(false) => VE_RETRYABLE_NO,
                Some(true) => VE_RETRYABLE_YES,
            },
        };
        self.record(record)
    }

    pub(crate) fn transcript(&mut self, transcript: Transcript) -> VeTranscript {
        let has_words = transcript.words.is_some().into();
        let words: Vec<VeWord> = transcript
            .words
            .unwrap_or_default()
            .into_iter()
            .map(|word| VeWord {
                word: self.text(word.word),
                start: word.start,
                end: word.end,
            })
            .collect();
        let has_segments = transcript.segments.is_some().into();
        let segments: Vec<VeSegment> = transcript
            .segments
            .unwrap_or_default()
            .into_iter()
            .map(|segment| VeSegment {
                index: segment.index,
                start: segment.start,
                end: segment.end,
                text: self.text(segment.text),
                failure: segment
                    .failure
                    .map_or(ptr::null(), |failure| self.failure(failure)),
                skipped_silent: segment.skipped_silent.into(),
                reserved: 0,
            })
            .collect();
        VeTranscript {
            text: self.text(transcript.text),
            language: self.optional_text(transcript.language),
            word_count: words.len() as u64,
            words: self.keep(words),
            segment_count: segments.len() as u64,
            segments: self.keep(segments),
            state: transcript_state(transcript.state),
            has_words,
            has_segments,
            has_confidence: transcript.confidence.is_some().into(),
            confidence: transcript.confidence.unwrap_or(0.0),
            reserved: 0,
        }
    }

    fn device_event(&mut self, event: DeviceEvent) -> VeDeviceEvent {
        let mut record = VeDeviceEvent {
            kind: VE_DEVICES_CHANGED,
            reserved: 0,
            id: VeText::ABSENT,
            name: VeText::ABSENT,
            model_id: VeText::ABSENT,
            unknown_type: VeText::ABSENT,
        };
        match event {
            DeviceEvent::DevicesChanged => {}
            DeviceEvent::Lost(device) => {
                record.kind = VE_DEVICE_LOST;
                record.id = self.text(device.id);
                record.name = self.text(device.name);
                record.model_id = self.optional_text(device.model_id);
            }
            DeviceEvent::Unknown { kind } => {
                record.kind = VE_DEVICE_UNKNOWN;
                record.unknown_type = self.text(kind);
            }
        }
        record
    }
}

fn operation(tag: u32, operation: u64) -> VeEffect {
    VeEffect {
        operation,
        ..VeEffect::tagged(tag)
    }
}

fn timed(tag: u32, timing: TurnTiming) -> VeEvent {
    VeEvent {
        has_capture_milliseconds: timing.capture_ms.is_some().into(),
        capture_milliseconds: timing.capture_ms.unwrap_or(0.0),
        has_stt_milliseconds: timing.stt_ms.is_some().into(),
        stt_milliseconds: timing.stt_ms.unwrap_or(0.0),
        ..VeEvent::tagged(tag)
    }
}

fn transcript_state(state: TranscriptState) -> u32 {
    match state {
        TranscriptState::Preview => VE_TRANSCRIPT_PREVIEW,
        TranscriptState::Locked => VE_TRANSCRIPT_LOCKED,
        TranscriptState::Final => VE_TRANSCRIPT_FINAL,
    }
}

fn module(module: ModuleKind) -> u32 {
    match module {
        ModuleKind::AudioInput => VE_MODULE_AUDIO_INPUT,
        ModuleKind::AudioOutput => VE_MODULE_AUDIO_OUTPUT,
        ModuleKind::Stt => VE_MODULE_STT,
        ModuleKind::Tts => VE_MODULE_TTS,
        ModuleKind::Aec => VE_MODULE_AEC,
        ModuleKind::Session => VE_MODULE_SESSION,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decode;

    #[test]
    fn standalone_batch_preserves_present_empty_failure_text() {
        let expected = EngineFailure {
            underlying: Some(String::new()),
            ..EngineFailure::recoverable(ModuleKind::Stt, "provider-busy", "Try again")
        };
        let decoded = {
            let mut storage = BatchStorage::default();
            let record = storage.failure(expected.clone());
            unsafe { decode::failure(record) }.unwrap()
        };
        assert_eq!(decoded, expected);
    }
}
