use viky_tts::{
    AdapterId, CloudProvider, CloudSelection, Failure, HostTime, Input, InputKind, RequestId,
    RunEvent, RunId, SpeakMode, SpeechPolicy, SpeechRequest,
};

use super::abi::*;
use super::registry::Refusal;
use crate::abi::VeFailure;
use crate::decode::{self, InvalidInput, flag, optional_text, record, required_text};

pub(crate) struct CloudRequest {
    pub(crate) selection: CloudSelection,
    pub(crate) text: String,
    pub(crate) voice: Option<String>,
}

pub(crate) fn policy(raw: &VeSpeechPolicy) -> Result<SpeechPolicy, Failure> {
    SpeechPolicy::new(raw.queue_limit, raw.level_interval_seconds)
}

pub(crate) unsafe fn input(raw: &VeSpeechInput) -> Result<Input, Refusal> {
    let kind = match raw.tag {
        VE_SPEECH_INPUT_SPEAK => InputKind::Speak {
            request: SpeechRequest {
                id: RequestId(unsafe { required_text(raw.request) }?),
                adapter: AdapterId(raw.adapter),
                text: unsafe { required_text(raw.text) }?,
                voice: unsafe { optional_text(raw.voice) }?,
            },
            mode: match raw.mode {
                VE_SPEECH_MODE_INTERRUPT => SpeakMode::Interrupt,
                VE_SPEECH_MODE_ENQUEUE => SpeakMode::Enqueue,
                _ => return Err(Refusal::InvalidInput),
            },
        },
        VE_SPEECH_INPUT_CANCEL => InputKind::Cancel {
            request: RequestId(unsafe { required_text(raw.request) }?),
        },
        VE_SPEECH_INPUT_CANCEL_ALL => InputKind::CancelAll,
        VE_SPEECH_INPUT_HOLD_FOR_CAPTURE => InputKind::HoldForCapture,
        VE_SPEECH_INPUT_RELEASE_CAPTURE_HOLD => InputKind::ReleaseCaptureHold,
        VE_SPEECH_INPUT_CONFIGURE => {
            let raw = unsafe { record(raw.policy) }?;
            InputKind::Configure(policy(raw).map_err(Refusal::PolicyRejected)?)
        }
        VE_SPEECH_INPUT_SHUTDOWN => InputKind::Shutdown,
        VE_SPEECH_INPUT_TERMINATE => InputKind::Terminate,
        _ => InputKind::Run {
            run: RunId(raw.run),
            event: unsafe { run_event(raw) }?,
        },
    };
    Ok(Input {
        at: HostTime {
            nanoseconds: raw.at_nanoseconds,
        },
        kind,
    })
}

unsafe fn run_event(raw: &VeSpeechInput) -> Result<RunEvent, InvalidInput> {
    Ok(match raw.tag {
        VE_SPEECH_INPUT_CHUNK_READY => RunEvent::ChunkReady {
            frames: raw.frames,
            sample_rate: raw.sample_rate,
        },
        VE_SPEECH_INPUT_SYNTHESIS_ENDED => RunEvent::SynthesisEnded,
        VE_SPEECH_INPUT_SYNTHESIS_CANCELLED => RunEvent::SynthesisCancelled,
        VE_SPEECH_INPUT_SYNTHESIS_FAILED => {
            RunEvent::SynthesisFailed(unsafe { failure(raw.failure) }?)
        }
        VE_SPEECH_INPUT_OUTPUT_OPENED => RunEvent::OutputOpened,
        VE_SPEECH_INPUT_OUTPUT_OPEN_FAILED => {
            RunEvent::OutputOpenFailed(unsafe { failure(raw.failure) }?)
        }
        VE_SPEECH_INPUT_CHUNK_ENQUEUED => RunEvent::ChunkEnqueued,
        VE_SPEECH_INPUT_ENQUEUE_FAILED => RunEvent::EnqueueFailed(unsafe { failure(raw.failure) }?),
        VE_SPEECH_INPUT_FIRST_FRAME_OBSERVED => RunEvent::FirstFrameObserved,
        VE_SPEECH_INPUT_LEVEL_MEASURED => RunEvent::LevelMeasured {
            rms: raw.rms,
            peak: raw.peak,
        },
        VE_SPEECH_INPUT_PLAYBACK_FINISHED => RunEvent::PlaybackFinished {
            played_seconds: raw.played_seconds,
        },
        VE_SPEECH_INPUT_PLAYBACK_FAILED => {
            RunEvent::PlaybackFailed(unsafe { failure(raw.failure) }?)
        }
        VE_SPEECH_INPUT_FLUSHED => RunEvent::Flushed {
            played_seconds: raw.played_seconds,
        },
        _ => return Err(InvalidInput),
    })
}

pub(crate) unsafe fn cloud_request(raw: &VeSpeechSelection) -> Result<CloudRequest, InvalidInput> {
    Ok(CloudRequest {
        selection: CloudSelection {
            provider: provider(raw.provider)?,
            model: unsafe { required_text(raw.model) }?,
            voice: unsafe { required_text(raw.voice) }?,
            style: unsafe { optional_text(raw.style) }?,
            has_api_key: flag(raw.has_api_key)?,
        },
        text: unsafe { required_text(raw.text) }?,
        voice: unsafe { optional_text(raw.requested_voice) }?,
    })
}

pub(crate) fn provider(raw: u32) -> Result<CloudProvider, InvalidInput> {
    match raw {
        VE_SPEECH_PROVIDER_OPENAI => Ok(CloudProvider::OpenAi),
        VE_SPEECH_PROVIDER_OPENROUTER => Ok(CloudProvider::OpenRouter),
        VE_SPEECH_PROVIDER_XAI => Ok(CloudProvider::XAi),
        VE_SPEECH_PROVIDER_ELEVENLABS => Ok(CloudProvider::ElevenLabs),
        VE_SPEECH_PROVIDER_GOOGLE => Ok(CloudProvider::Google),
        _ => Err(InvalidInput),
    }
}

unsafe fn failure(raw: *const VeFailure) -> Result<Failure, InvalidInput> {
    Ok(unsafe { decode::failure(raw) }?.into())
}
