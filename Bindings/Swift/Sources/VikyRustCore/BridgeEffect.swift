package import VikyBridge
import VikyEngineCore

enum BridgeEffect: Sendable {
    case emit(EngineEvent)
    case resetTake
    case admitAudio(toTake: Bool, toSTT: Bool)
    case retainTake(TurnID)
    case discardTake
    case startCapture(UInt64)
    case stopCapture
    case beginBatchSTT(UInt64)
    case beginStreamingSTT(UInt64)
    case finalizeSTT(UInt64)
    case cancelSTT(UInt64)
    case startTimer(UInt64, seconds: Double)
    case cancelTimer(UInt64)
    case useAudioInput
    case useSpeech
    case releaseModules
    case finishEvents

    static func copy(_ batch: VeBatch) -> [BridgeEffect] {
        UnsafeBufferPointer(start: batch.effects, count: Int(batch.count)).map { BridgeEffect($0) }
    }

    private init(_ record: VeEffect) {
        switch record.tag {
        case VE_EFFECT_EMIT: self = .emit(EngineEvent(record.event.pointee))
        case VE_EFFECT_RESET_TAKE: self = .resetTake
        case VE_EFFECT_ADMIT_AUDIO:
            self = .admitAudio(
                toTake: record.admission & VE_ADMIT_TO_TAKE != 0,
                toSTT: record.admission & VE_ADMIT_TO_STT != 0)
        case VE_EFFECT_RETAIN_TAKE: self = .retainTake(TurnID(rawValue: record.turn))
        case VE_EFFECT_DISCARD_TAKE: self = .discardTake
        case VE_EFFECT_START_CAPTURE: self = .startCapture(record.operation)
        case VE_EFFECT_STOP_CAPTURE: self = .stopCapture
        case VE_EFFECT_BEGIN_BATCH_STT: self = .beginBatchSTT(record.operation)
        case VE_EFFECT_BEGIN_STREAMING_STT: self = .beginStreamingSTT(record.operation)
        case VE_EFFECT_FINALIZE_STT: self = .finalizeSTT(record.operation)
        case VE_EFFECT_CANCEL_STT: self = .cancelSTT(record.operation)
        case VE_EFFECT_START_TIMER: self = .startTimer(record.operation, seconds: record.seconds)
        case VE_EFFECT_CANCEL_TIMER: self = .cancelTimer(record.operation)
        case VE_EFFECT_USE_AUDIO_INPUT: self = .useAudioInput
        case VE_EFFECT_USE_SPEECH: self = .useSpeech
        case VE_EFFECT_RELEASE_MODULES: self = .releaseModules
        case VE_EFFECT_FINISH_EVENTS: self = .finishEvents
        default: unknownTag(record.tag, "effect")
        }
    }
}

extension EngineEvent {
    fileprivate init(_ record: VeEvent) {
        let turn = TurnID(rawValue: record.turn)
        switch record.tag {
        case VE_EVENT_SESSION_STATE:
            self = .sessionState(SessionState(bridgeTag: record.state))
        case VE_EVENT_AUDIO_LEVEL:
            self = .audioLevel(rms: record.rms, peak: record.peak, source: .capture)
        case VE_EVENT_INPUT_DEVICE:
            self = .inputDeviceEvent(AudioDeviceEvent(record.device_event.pointee))
        case VE_EVENT_TURN_STARTED:
            self = .turnStarted(turn: turn, origin: TurnOrigin(bridgeTag: record.origin))
        case VE_EVENT_STT_PARTIAL:
            self = .sttPartial(
                turn: turn,
                text: record.text.required,
                state: STTResultState(bridgeTag: record.transcript_state),
                language: record.language.string)
        case VE_EVENT_TURN_COMPLETED:
            self = .turnCompleted(
                turn: turn, transcript: STTResult(record.transcript.pointee), timing: TurnTiming(record))
        case VE_EVENT_TURN_FAILED:
            self = .turnFailed(
                turn: turn, failure: EngineFailure(record.failure.pointee), timing: TurnTiming(record))
        case VE_EVENT_TURN_CANCELLED:
            self = .turnCancelled(
                turn: turn, reason: CancelReason(bridgeTag: record.reason), verdict: record.policyVerdict)
        case VE_EVENT_TURN_PROGRESS:
            self = .turnProgress(
                turn: turn, stage: Stage(bridgeTag: record.stage), elapsedSeconds: record.elapsed_seconds)
        case VE_EVENT_CAPABILITY_MISSING:
            self = .capabilityMissing(
                module: ModuleKind(bridgeTag: record.module), command: record.command.required)
        case VE_EVENT_ENGINE_ERROR:
            self = .engineError(failure: EngineFailure(record.failure.pointee))
        default: unknownTag(record.tag, "event")
        }
    }
}

extension VeEvent {
    fileprivate var policyVerdict: PolicyVerdict? {
        switch verdict {
        case VE_VERDICT_NONE: nil
        case VE_VERDICT_TOO_SHORT: .tooShort(seconds: verdict_measured, minimum: verdict_limit)
        case VE_VERDICT_TOO_QUIET: .tooQuiet(peakDBFS: verdict_measured, floorDBFS: verdict_limit)
        default: unknownTag(verdict, "policy verdict")
        }
    }
}

extension TurnTiming {
    fileprivate init(_ record: VeEvent) {
        self.init()
        if record.has_capture_milliseconds == 1 { millis[.capture] = record.capture_milliseconds }
        if record.has_stt_milliseconds == 1 { millis[.stt] = record.stt_milliseconds }
    }
}

extension EngineFailure {
    package init(_ record: VeFailure) {
        self.init(
            module: ModuleKind(bridgeTag: record.module),
            kind: Kind(bridgeTag: record.kind),
            code: record.code.required,
            message: record.message.required,
            underlying: record.underlying.string,
            retryAfterSeconds: record.has_retry_after == 1 ? record.retry_after_seconds : nil,
            retryable: record.retryable == VE_RETRYABLE_UNCLASSIFIED ? nil : record.retryable == VE_RETRYABLE_YES
        )
    }
}

extension STTResult {
    package init(_ record: VeTranscript) {
        let words = UnsafeBufferPointer(start: record.words, count: Int(record.word_count))
        let segments = UnsafeBufferPointer(start: record.segments, count: Int(record.segment_count))
        self.init(
            text: record.text.required,
            state: STTResultState(bridgeTag: record.state),
            language: record.language.string,
            confidence: record.has_confidence == 1 ? record.confidence : nil,
            words: record.has_words == 1 ? words.map { WordTiming($0) } : nil,
            segments: record.has_segments == 1 ? segments.map { STTSegment($0) } : nil
        )
    }
}

extension WordTiming {
    fileprivate init(_ record: VeWord) {
        self.init(word: record.word.required, start: record.start, end: record.end)
    }
}

extension STTSegment {
    fileprivate init(_ record: VeSegment) {
        self.init(
            index: Int(record.index),
            start: record.start,
            end: record.end,
            text: record.text.required,
            failure: record.failure.map { EngineFailure($0.pointee) },
            skippedSilent: record.skipped_silent == 1
        )
    }
}

extension AudioDeviceEvent {
    fileprivate init(_ record: VeDeviceEvent) {
        switch record.kind {
        case VE_DEVICE_LOST:
            self = .deviceLost(
                AudioDevice(id: record.id.required, name: record.name.required, modelID: record.model_id.string))
        case VE_DEVICES_CHANGED: self = .devicesChanged
        case VE_DEVICE_UNKNOWN: self = .unknown(type: record.unknown_type.required)
        default: unknownTag(record.kind, "device event")
        }
    }
}

extension VeText {
    package var string: String? {
        guard present == 1 else { return nil }
        return String(decoding: UnsafeBufferPointer(start: data, count: Int(count)), as: UTF8.self)
    }

    package var required: String {
        guard let string else { preconditionFailure("the Rust bridge omitted a required text") }
        return string
    }
}
