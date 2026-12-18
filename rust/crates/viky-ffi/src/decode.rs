use std::slice;
use std::str;

use viky_core::{
    AudioDevice, CancelReason, Capabilities, ChunkStats, DeviceEvent, EngineFailure, FailureKind,
    HostTime, Input, InputKind, ModuleKind, OperationId, SessionPolicy, SttMode, Transcript,
    TranscriptSegment, TranscriptState, TurnOrigin, WordTiming,
};

use crate::abi::*;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct InvalidInput;

pub(crate) type Decoded<T> = Result<T, InvalidInput>;

pub(crate) fn capabilities(flags: u32) -> Decoded<Capabilities> {
    let known = VE_CAPABILITY_AUDIO_INPUT
        | VE_CAPABILITY_STT_BATCH
        | VE_CAPABILITY_STT_STREAMING
        | VE_CAPABILITY_TTS
        | VE_CAPABILITY_AUDIO_OUTPUT;
    if flags & !known != 0 {
        return Err(InvalidInput);
    }
    let has_batch = flags & VE_CAPABILITY_STT_BATCH != 0;
    let has_streaming = flags & VE_CAPABILITY_STT_STREAMING != 0;
    let stt = match (has_batch, has_streaming) {
        (false, false) => None,
        (true, false) => Some(SttMode::Batch),
        (false, true) => Some(SttMode::Streaming),
        (true, true) => return Err(InvalidInput),
    };
    Ok(Capabilities {
        audio_input: flags & VE_CAPABILITY_AUDIO_INPUT != 0,
        audio_output: flags & VE_CAPABILITY_AUDIO_OUTPUT != 0,
        stt,
        tts: flags & VE_CAPABILITY_TTS != 0,
    })
}

pub(crate) fn policy(raw: &VePolicy) -> Decoded<SessionPolicy> {
    Ok(SessionPolicy {
        silence_floor_dbfs: raw.silence_floor_dbfs,
        min_take_seconds: raw.min_take_seconds,
        max_take_seconds: raw.max_take_seconds,
        stt_timeout_seconds: raw.stt_timeout_seconds,
        stt_timeout_audio_span_seconds: raw.stt_timeout_audio_span_seconds,
        level_event_interval: raw.level_event_interval,
        speech_queue_limit: raw.speech_queue_limit,
        sanitize_spoken_text: flag(raw.sanitize_spoken_text)?,
        retain_take_audio: flag(raw.retain_take_audio)?,
        stall_report_seconds: raw.stall_report_seconds,
    })
}

pub(crate) unsafe fn input(raw: &VeInput) -> Decoded<Input> {
    let operation = OperationId(raw.operation);
    let kind = match raw.tag {
        VE_INPUT_CONFIGURE => InputKind::Configure(policy(unsafe { record(raw.policy) }?)?),
        VE_INPUT_START_TURN => InputKind::StartTurn {
            origin: origin(raw.origin)?,
            transcribe: flag(raw.transcribe)?,
        },
        VE_INPUT_STOP_TURN => InputKind::StopTurn,
        VE_INPUT_CANCEL_TURN => InputKind::CancelTurn {
            reason: reason(raw.reason)?,
        },
        VE_INPUT_SPEAK => InputKind::Speak,
        VE_INPUT_SELECT_INPUT_DEVICE => InputKind::SelectInputDevice,
        VE_INPUT_PUSH_AUDIO => InputKind::PushAudio,
        VE_INPUT_SHUTDOWN => InputKind::Shutdown,
        VE_INPUT_PUSH_REJECTED => InputKind::PushRejected,
        VE_INPUT_CAPTURE_FAILED => InputKind::CaptureFailed {
            capture: operation,
            failure: unsafe { failure(raw.failure) }?,
        },
        VE_INPUT_CAPTURE_ENDED => InputKind::CaptureEnded { capture: operation },
        VE_INPUT_AUDIO => InputKind::Audio {
            capture: operation,
            stats: ChunkStats::measure(unsafe { span(raw.samples.data, raw.samples.count) }?),
        },
        VE_INPUT_STT_RESULT => InputKind::SttResult {
            stt: operation,
            transcript: unsafe { transcript(raw.transcript) }?,
        },
        VE_INPUT_STT_ENDED => InputKind::SttEnded { stt: operation },
        VE_INPUT_STT_CANCELLED => InputKind::SttCancelled { stt: operation },
        VE_INPUT_STT_FAILED => InputKind::SttFailed {
            stt: operation,
            failure: unsafe { failure(raw.failure) }?,
        },
        VE_INPUT_TIMER_FIRED => InputKind::TimerFired { timer: operation },
        VE_INPUT_DEVICE => InputKind::Device(unsafe { device_event(raw.device_event) }?),
        VE_INPUT_SPEECH_FAILED => InputKind::SpeechFailed {
            failure: unsafe { failure(raw.failure) }?,
        },
        _ => return Err(InvalidInput),
    };
    Ok(Input {
        at: HostTime {
            nanoseconds: raw.at_nanoseconds,
        },
        kind,
    })
}

pub(crate) unsafe fn failure(raw: *const VeFailure) -> Decoded<EngineFailure> {
    let raw = unsafe { record(raw) }?;
    Ok(EngineFailure {
        module: module(raw.module)?,
        kind: match raw.kind {
            VE_FAILURE_FATAL => FailureKind::Fatal,
            VE_FAILURE_RECOVERABLE => FailureKind::Recoverable,
            _ => return Err(InvalidInput),
        },
        code: unsafe { required_text(raw.code) }?,
        message: unsafe { required_text(raw.message) }?,
        underlying: unsafe { optional_text(raw.underlying) }?,
        retry_after_seconds: flag(raw.has_retry_after)?.then_some(raw.retry_after_seconds),
        retryable: match raw.retryable {
            VE_RETRYABLE_UNCLASSIFIED => None,
            VE_RETRYABLE_NO => Some(false),
            VE_RETRYABLE_YES => Some(true),
            _ => return Err(InvalidInput),
        },
    })
}

pub(crate) unsafe fn transcript(raw: *const VeTranscript) -> Decoded<Transcript> {
    let raw = unsafe { record(raw) }?;
    let words = if flag(raw.has_words)? {
        let words = unsafe { span(raw.words, raw.word_count) }?
            .iter()
            .map(|entry| unsafe { word(entry) })
            .collect::<Decoded<Vec<_>>>()?;
        Some(words)
    } else {
        None
    };
    let segments = if flag(raw.has_segments)? {
        let segments = unsafe { span(raw.segments, raw.segment_count) }?
            .iter()
            .map(|part| unsafe { segment(part) })
            .collect::<Decoded<Vec<_>>>()?;
        Some(segments)
    } else {
        None
    };
    Ok(Transcript {
        text: unsafe { required_text(raw.text) }?,
        state: match raw.state {
            VE_TRANSCRIPT_PREVIEW => TranscriptState::Preview,
            VE_TRANSCRIPT_LOCKED => TranscriptState::Locked,
            VE_TRANSCRIPT_FINAL => TranscriptState::Final,
            _ => return Err(InvalidInput),
        },
        language: unsafe { optional_text(raw.language) }?,
        confidence: flag(raw.has_confidence)?.then_some(raw.confidence),
        words,
        segments,
    })
}

unsafe fn word(raw: &VeWord) -> Decoded<WordTiming> {
    Ok(WordTiming {
        word: unsafe { required_text(raw.word) }?,
        start: raw.start,
        end: raw.end,
    })
}

unsafe fn segment(raw: &VeSegment) -> Decoded<TranscriptSegment> {
    let failure = if raw.failure.is_null() {
        None
    } else {
        Some(unsafe { failure(raw.failure) }?)
    };
    Ok(TranscriptSegment {
        index: raw.index,
        start: raw.start,
        end: raw.end,
        text: unsafe { required_text(raw.text) }?,
        failure,
        skipped_silent: flag(raw.skipped_silent)?,
    })
}

unsafe fn device_event(raw: *const VeDeviceEvent) -> Decoded<DeviceEvent> {
    let raw = unsafe { record(raw) }?;
    match raw.kind {
        VE_DEVICE_LOST => Ok(DeviceEvent::Lost(AudioDevice {
            id: unsafe { required_text(raw.id) }?,
            name: unsafe { required_text(raw.name) }?,
            model_id: unsafe { optional_text(raw.model_id) }?,
        })),
        VE_DEVICES_CHANGED => Ok(DeviceEvent::DevicesChanged),
        VE_DEVICE_UNKNOWN => Ok(DeviceEvent::Unknown {
            kind: unsafe { required_text(raw.unknown_type) }?,
        }),
        _ => Err(InvalidInput),
    }
}

fn origin(raw: u32) -> Decoded<TurnOrigin> {
    match raw {
        VE_ORIGIN_HUMAN => Ok(TurnOrigin::Human),
        VE_ORIGIN_API => Ok(TurnOrigin::Api),
        _ => Err(InvalidInput),
    }
}

fn reason(raw: u32) -> Decoded<CancelReason> {
    match raw {
        VE_CANCEL_USER => Ok(CancelReason::User),
        VE_CANCEL_SUPERSEDED => Ok(CancelReason::Superseded),
        VE_CANCEL_POLICY => Ok(CancelReason::Policy),
        _ => Err(InvalidInput),
    }
}

fn module(raw: u32) -> Decoded<ModuleKind> {
    match raw {
        VE_MODULE_AUDIO_INPUT => Ok(ModuleKind::AudioInput),
        VE_MODULE_AUDIO_OUTPUT => Ok(ModuleKind::AudioOutput),
        VE_MODULE_STT => Ok(ModuleKind::Stt),
        VE_MODULE_TTS => Ok(ModuleKind::Tts),
        VE_MODULE_AEC => Ok(ModuleKind::Aec),
        VE_MODULE_SESSION => Ok(ModuleKind::Session),
        _ => Err(InvalidInput),
    }
}

pub(crate) fn flag(raw: u32) -> Decoded<bool> {
    match raw {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err(InvalidInput),
    }
}

pub(crate) unsafe fn required_text(raw: VeText) -> Decoded<String> {
    unsafe { optional_text(raw) }?.ok_or(InvalidInput)
}

pub(crate) unsafe fn optional_text(raw: VeText) -> Decoded<Option<String>> {
    if !flag(raw.present)? {
        return Ok(None);
    }
    let bytes = unsafe { span(raw.data, raw.count) }?;
    let text = str::from_utf8(bytes).map_err(|_| InvalidInput)?;
    Ok(Some(text.to_owned()))
}

pub(crate) unsafe fn record<'a, T>(data: *const T) -> Decoded<&'a T> {
    if data.is_null() || !data.is_aligned() {
        return Err(InvalidInput);
    }
    Ok(unsafe { &*data })
}

pub(crate) unsafe fn span<'a, T>(data: *const T, count: u64) -> Decoded<&'a [T]> {
    if count == 0 {
        return Ok(&[]);
    }
    let count = usize::try_from(count).map_err(|_| InvalidInput)?;
    let is_addressable = count <= isize::MAX as usize / size_of::<T>();
    if data.is_null() || !data.is_aligned() || !is_addressable {
        return Err(InvalidInput);
    }
    Ok(unsafe { slice::from_raw_parts(data, count) })
}
