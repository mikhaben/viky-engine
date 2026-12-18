use std::ptr;

use viky_tts::{
    AfterFlush, CredentialHeader, Effect, EndReason, Failure, RequestId, RunId, SpeechEvent,
    SpeechRequest, SynthesisCall, SynthesizedAudio,
};

use super::abi::*;
use crate::abi::VeSamples;
use crate::encode::BatchStorage;

pub(crate) struct SpeechBatch {
    effects: *const VeSpeechEffect,
    count: u64,
    _storage: BatchStorage,
}

impl SpeechBatch {
    pub(crate) fn encode(effects: Vec<Effect>) -> Self {
        let mut storage = BatchStorage::default();
        let records: Vec<VeSpeechEffect> = effects
            .into_iter()
            .map(|effect| encode_effect(&mut storage, effect))
            .collect();
        Self {
            count: records.len() as u64,
            effects: storage.keep(records),
            _storage: storage,
        }
    }

    pub(crate) fn into_raw(self) -> VeSpeechBatch {
        if self.count == 0 {
            return VeSpeechBatch::EMPTY;
        }
        VeSpeechBatch {
            effects: self.effects,
            count: self.count,
            storage: Box::into_raw(Box::new(self)).cast(),
        }
    }

    pub(crate) unsafe fn release(batch: VeSpeechBatch) {
        if !batch.storage.is_null() {
            drop(unsafe { Box::from_raw(batch.storage.cast::<SpeechBatch>()) });
        }
    }
}

pub(crate) fn call(planned: Result<SynthesisCall, Failure>) -> VeSpeechCall {
    let mut storage = BatchStorage::default();
    let mut record = VeSpeechCall::EMPTY;
    match planned {
        Ok(call) => {
            record.credential = match call.credential {
                CredentialHeader::AuthorizationBearer => VE_SPEECH_CREDENTIAL_AUTHORIZATION_BEARER,
                CredentialHeader::XiApiKey => VE_SPEECH_CREDENTIAL_XI_API_KEY,
                CredentialHeader::XGoogApiKey => VE_SPEECH_CREDENTIAL_X_GOOG_API_KEY,
            };
            record.timeout_seconds = call.timeout_seconds;
            record.url = storage.text(call.url);
            record.body = storage.text(call.body);
        }
        Err(failure) => record.failure = storage.failure(failure.into()),
    }
    record.storage = Box::into_raw(Box::new(storage)).cast();
    record
}

pub(crate) unsafe fn release_call(call: VeSpeechCall) {
    if !call.storage.is_null() {
        drop(unsafe { Box::from_raw(call.storage.cast::<BatchStorage>()) });
    }
}

pub(crate) fn audio(read: Result<SynthesizedAudio, Failure>) -> VeSpeechAudio {
    let mut storage = BatchStorage::default();
    let mut record = VeSpeechAudio::EMPTY;
    match read {
        Ok(SynthesizedAudio::ResponseBody { file_extension }) => {
            record.kind = VE_SPEECH_AUDIO_RESPONSE_BODY;
            record.file_extension = storage.text(file_extension.to_owned());
        }
        Ok(SynthesizedAudio::Container {
            file_extension,
            bytes,
        }) => {
            record.kind = VE_SPEECH_AUDIO_CONTAINER;
            record.file_extension = storage.text(file_extension.to_owned());
            record.byte_count = bytes.len() as u64;
            record.bytes = storage.keep(bytes);
        }
        Ok(SynthesizedAudio::Samples {
            samples,
            sample_rate,
        }) => {
            record.kind = VE_SPEECH_AUDIO_SAMPLES;
            record.sample_rate = sample_rate;
            record.samples = VeSamples {
                count: samples.len() as u64,
                data: storage.keep(samples),
            };
        }
        Err(failure) => record.failure = storage.failure(failure.into()),
    }
    record.storage = Box::into_raw(Box::new(storage)).cast();
    record
}

pub(crate) unsafe fn release_audio(audio: VeSpeechAudio) {
    if !audio.storage.is_null() {
        drop(unsafe { Box::from_raw(audio.storage.cast::<BatchStorage>()) });
    }
}

fn encode_effect(storage: &mut BatchStorage, effect: Effect) -> VeSpeechEffect {
    match effect {
        Effect::Emit(event) => {
            let event = encode_event(storage, event);
            VeSpeechEffect {
                event: storage.record(event),
                ..VeSpeechEffect::tagged(VE_SPEECH_EFFECT_EMIT)
            }
        }
        Effect::BeginSynthesis {
            run,
            request:
                SpeechRequest {
                    id,
                    adapter,
                    text,
                    voice,
                },
        } => VeSpeechEffect {
            adapter: adapter.0,
            request: storage.text(id.0),
            text: storage.text(text),
            voice: storage.optional_text(voice),
            ..running(VE_SPEECH_EFFECT_BEGIN_SYNTHESIS, run)
        },
        Effect::PullChunk { run } => running(VE_SPEECH_EFFECT_PULL_CHUNK, run),
        Effect::CancelSynthesis {
            run,
            adapter,
            request,
        } => VeSpeechEffect {
            adapter: adapter.0,
            request: storage.text(request.0),
            ..running(VE_SPEECH_EFFECT_CANCEL_SYNTHESIS, run)
        },
        Effect::OpenOutput { run, sample_rate } => VeSpeechEffect {
            sample_rate,
            ..running(VE_SPEECH_EFFECT_OPEN_OUTPUT, run)
        },
        Effect::EnqueueChunk { run } => running(VE_SPEECH_EFFECT_ENQUEUE_CHUNK, run),
        Effect::FinishOutput { run } => running(VE_SPEECH_EFFECT_FINISH_OUTPUT, run),
        Effect::FlushOutput { run, then } => VeSpeechEffect {
            stops_device: (then == AfterFlush::StopDevice).into(),
            ..running(VE_SPEECH_EFFECT_FLUSH_OUTPUT, run)
        },
        Effect::StopOutput => VeSpeechEffect::tagged(VE_SPEECH_EFFECT_STOP_OUTPUT),
        Effect::FinishEvents => VeSpeechEffect::tagged(VE_SPEECH_EFFECT_FINISH_EVENTS),
    }
}

fn encode_event(storage: &mut BatchStorage, event: SpeechEvent) -> VeSpeechEvent {
    match event {
        SpeechEvent::SpeakingChanged { speaking } => VeSpeechEvent {
            is_speaking: speaking.into(),
            ..VeSpeechEvent::tagged(VE_SPEECH_EVENT_SPEAKING_CHANGED)
        },
        SpeechEvent::Refused { request, failure } => VeSpeechEvent {
            request: storage.text(request.0),
            failure: storage.failure(failure.into()),
            ..VeSpeechEvent::tagged(VE_SPEECH_EVENT_REFUSED)
        },
        SpeechEvent::Scheduled {
            request,
            run,
            ahead,
        } => VeSpeechEvent {
            ahead: ahead as u64,
            ..about(storage, VE_SPEECH_EVENT_SCHEDULED, request, run)
        },
        SpeechEvent::Started {
            request,
            run,
            voice,
        } => VeSpeechEvent {
            voice: storage.optional_text(voice),
            ..about(storage, VE_SPEECH_EVENT_STARTED, request, run)
        },
        SpeechEvent::OutputOpened {
            request,
            run,
            sample_rate,
        } => VeSpeechEvent {
            sample_rate,
            ..about(storage, VE_SPEECH_EVENT_OUTPUT_OPENED, request, run)
        },
        SpeechEvent::FirstFrameRendered { request, run } => {
            about(storage, VE_SPEECH_EVENT_FIRST_FRAME_RENDERED, request, run)
        }
        SpeechEvent::OutputLevel { rms, peak } => VeSpeechEvent {
            rms,
            peak,
            ..VeSpeechEvent::tagged(VE_SPEECH_EVENT_OUTPUT_LEVEL)
        },
        SpeechEvent::Ended {
            request,
            run,
            reason,
            played_seconds,
            timing,
        } => {
            let (end_reason, failure) = match reason {
                EndReason::Finished => (VE_SPEECH_END_FINISHED, ptr::null()),
                EndReason::Cancelled => (VE_SPEECH_END_CANCELLED, ptr::null()),
                EndReason::Failed(failure) => {
                    (VE_SPEECH_END_FAILED, storage.failure(failure.into()))
                }
            };
            VeSpeechEvent {
                end_reason,
                failure,
                played_seconds,
                has_first_chunk_milliseconds: timing.tts_first_chunk_ms.is_some().into(),
                first_chunk_milliseconds: timing.tts_first_chunk_ms.unwrap_or(0.0),
                has_synthesis_milliseconds: timing.tts_ms.is_some().into(),
                synthesis_milliseconds: timing.tts_ms.unwrap_or(0.0),
                has_playback_milliseconds: timing.playback_ms.is_some().into(),
                playback_milliseconds: timing.playback_ms.unwrap_or(0.0),
                ..about(storage, VE_SPEECH_EVENT_ENDED, request, run)
            }
        }
        SpeechEvent::EngineError { failure } => VeSpeechEvent {
            failure: storage.failure(failure.into()),
            ..VeSpeechEvent::tagged(VE_SPEECH_EVENT_ENGINE_ERROR)
        },
    }
}

fn running(tag: u32, run: RunId) -> VeSpeechEffect {
    VeSpeechEffect {
        run: run.0,
        ..VeSpeechEffect::tagged(tag)
    }
}

fn about(storage: &mut BatchStorage, tag: u32, request: RequestId, run: RunId) -> VeSpeechEvent {
    VeSpeechEvent {
        run: run.0,
        request: storage.text(request.0),
        ..VeSpeechEvent::tagged(tag)
    }
}
