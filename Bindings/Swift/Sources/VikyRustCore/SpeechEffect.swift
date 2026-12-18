internal import VikyBridge
import VikyEngineCore

enum SpeechEffect: Sendable {
    case emit(SpeechQueueEvent)
    case beginSynthesis(run: UInt64, adapter: UInt64, TTSRequest)
    case pullChunk(run: UInt64)
    case cancelSynthesis(run: UInt64)
    case openOutput(run: UInt64, sampleRate: Double)
    case enqueueChunk(run: UInt64)
    case finishOutput(run: UInt64)
    case flushOutput(run: UInt64, stopsDevice: Bool)
    case stopOutput
    case finishEvents

    static func copy(_ batch: VeSpeechBatch) -> [SpeechEffect] {
        UnsafeBufferPointer(start: batch.effects, count: Int(batch.count)).map { SpeechEffect($0) }
    }

    private init(_ record: VeSpeechEffect) {
        switch record.tag {
        case VE_SPEECH_EFFECT_EMIT: self = .emit(SpeechQueueEvent(record.event.pointee))
        case VE_SPEECH_EFFECT_BEGIN_SYNTHESIS:
            self = .beginSynthesis(
                run: record.run, adapter: record.adapter,
                TTSRequest(
                    id: TTSRequestID(rawValue: record.request.required), text: record.text.required,
                    voice: record.voice.string))
        case VE_SPEECH_EFFECT_PULL_CHUNK: self = .pullChunk(run: record.run)
        case VE_SPEECH_EFFECT_CANCEL_SYNTHESIS: self = .cancelSynthesis(run: record.run)
        case VE_SPEECH_EFFECT_OPEN_OUTPUT: self = .openOutput(run: record.run, sampleRate: record.sample_rate)
        case VE_SPEECH_EFFECT_ENQUEUE_CHUNK: self = .enqueueChunk(run: record.run)
        case VE_SPEECH_EFFECT_FINISH_OUTPUT: self = .finishOutput(run: record.run)
        case VE_SPEECH_EFFECT_FLUSH_OUTPUT:
            self = .flushOutput(run: record.run, stopsDevice: record.stops_device == 1)
        case VE_SPEECH_EFFECT_STOP_OUTPUT: self = .stopOutput
        case VE_SPEECH_EFFECT_FINISH_EVENTS: self = .finishEvents
        default: unknownTag(record.tag, "speech effect")
        }
    }
}

enum SpeechQueueEvent: Sendable {
    case speaking(Bool)
    case refused(EngineFailure)
    case scheduled(TTSRequestID, run: UInt64, ahead: Int)
    case started(TTSRequestID, run: UInt64, voice: String?)
    case outputOpened(TTSRequestID, run: UInt64, sampleRate: Double)
    case firstFrameRendered(TTSRequestID)
    case level(AudioLevelSample)
    case ended(TTSRequestID, run: UInt64, SpeechOutcome)
    case engineError(EngineFailure)

    fileprivate init(_ record: VeSpeechEvent) {
        switch record.tag {
        case VE_SPEECH_EVENT_SPEAKING_CHANGED: self = .speaking(record.is_speaking == 1)
        case VE_SPEECH_EVENT_REFUSED: self = .refused(EngineFailure(record.failure.pointee))
        case VE_SPEECH_EVENT_SCHEDULED:
            self = .scheduled(record.requestID, run: record.run, ahead: Int(record.ahead))
        case VE_SPEECH_EVENT_STARTED:
            self = .started(record.requestID, run: record.run, voice: record.voice.string)
        case VE_SPEECH_EVENT_OUTPUT_OPENED:
            self = .outputOpened(record.requestID, run: record.run, sampleRate: record.sample_rate)
        case VE_SPEECH_EVENT_FIRST_FRAME_RENDERED: self = .firstFrameRendered(record.requestID)
        case VE_SPEECH_EVENT_OUTPUT_LEVEL:
            self = .level(AudioLevelSample(rms: record.rms, peak: record.peak))
        case VE_SPEECH_EVENT_ENDED:
            self = .ended(record.requestID, run: record.run, SpeechOutcome(record))
        case VE_SPEECH_EVENT_ENGINE_ERROR: self = .engineError(EngineFailure(record.failure.pointee))
        default: unknownTag(record.tag, "speech event")
        }
    }
}

extension VeSpeechEvent {
    fileprivate var requestID: TTSRequestID { TTSRequestID(rawValue: request.required) }
}

extension SpeechOutcome {
    fileprivate init(_ record: VeSpeechEvent) {
        var timing = TurnTiming()
        if record.has_first_chunk_milliseconds == 1 {
            timing.millis[.ttsFirstChunk] = record.first_chunk_milliseconds
        }
        if record.has_synthesis_milliseconds == 1 { timing.millis[.tts] = record.synthesis_milliseconds }
        if record.has_playback_milliseconds == 1 { timing.millis[.playback] = record.playback_milliseconds }
        let reason: SpeechEndReason =
            switch record.end_reason {
            case VE_SPEECH_END_FINISHED: .finished
            case VE_SPEECH_END_CANCELLED: .cancelled
            case VE_SPEECH_END_FAILED: .failed(failure: EngineFailure(record.failure.pointee))
            default: unknownTag(record.end_reason, "speech end reason")
            }
        self.init(reason: reason, playedSeconds: record.played_seconds, timing: timing)
    }
}
