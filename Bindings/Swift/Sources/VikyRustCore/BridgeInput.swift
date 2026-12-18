package import VikyBridge
import VikyEngineCore

enum BridgeInput: Sendable {
    case configure(SessionPolicy)
    case startTurn(origin: TurnOrigin, transcribe: Bool)
    case stopTurn
    case cancelTurn(reason: CancelReason)
    case speak(TTSRequest, mode: SpeakMode)
    case selectInputDevice(AudioDeviceSelection)
    case pushAudio([Float])
    case shutdown
    case pushRejected
    case captureFailed(UInt64, EngineFailure)
    case captureEnded(UInt64)
    case audio(UInt64, [Float])
    case sttResult(UInt64, STTResult)
    case sttEnded(UInt64)
    case sttCancelled(UInt64)
    case sttFailed(UInt64, EngineFailure)
    case timerFired(UInt64)
    case speechFailed(EngineFailure)
    case device(AudioDeviceEvent)

    var capturedSamples: [Float] {
        if case .audio(_, let samples) = self { samples } else { [] }
    }

    func record(in arena: BridgeArena) -> VeInput {
        var record = VeInput()
        switch self {
        case .configure(let policy):
            record.tag = VE_INPUT_CONFIGURE
            record.policy = arena.copy([policy.bridgeRecord])
        case .startTurn(let origin, let transcribe):
            record.tag = VE_INPUT_START_TURN
            record.origin = origin.bridgeTag
            record.transcribe = transcribe ? 1 : 0
        case .stopTurn:
            record.tag = VE_INPUT_STOP_TURN
        case .cancelTurn(let reason):
            record.tag = VE_INPUT_CANCEL_TURN
            record.reason = reason.bridgeTag
        case .speak:
            record.tag = VE_INPUT_SPEAK
        case .selectInputDevice:
            record.tag = VE_INPUT_SELECT_INPUT_DEVICE
        case .pushAudio:
            record.tag = VE_INPUT_PUSH_AUDIO
        case .shutdown:
            record.tag = VE_INPUT_SHUTDOWN
        case .pushRejected:
            record.tag = VE_INPUT_PUSH_REJECTED
        case .captureFailed(let capture, let failure):
            record.tag = VE_INPUT_CAPTURE_FAILED
            record.operation = capture
            record.failure = arena.copy([arena.record(failure)])
        case .captureEnded(let capture):
            record.tag = VE_INPUT_CAPTURE_ENDED
            record.operation = capture
        case .audio(let capture, _):
            record.tag = VE_INPUT_AUDIO
            record.operation = capture
        case .sttResult(let stt, let result):
            record.tag = VE_INPUT_STT_RESULT
            record.operation = stt
            record.transcript = arena.copy([arena.record(result)])
        case .sttEnded(let stt):
            record.tag = VE_INPUT_STT_ENDED
            record.operation = stt
        case .sttCancelled(let stt):
            record.tag = VE_INPUT_STT_CANCELLED
            record.operation = stt
        case .sttFailed(let stt, let failure):
            record.tag = VE_INPUT_STT_FAILED
            record.operation = stt
            record.failure = arena.copy([arena.record(failure)])
        case .timerFired(let timer):
            record.tag = VE_INPUT_TIMER_FIRED
            record.operation = timer
        case .speechFailed(let failure):
            record.tag = VE_INPUT_SPEECH_FAILED
            record.failure = arena.copy([arena.record(failure)])
        case .device(let event):
            record.tag = VE_INPUT_DEVICE
            record.device_event = arena.copy([arena.record(event)])
        }
        return record
    }
}

package final class BridgeArena {
    private var buffers: [UnsafeMutableRawPointer] = []

    package init() {}

    deinit {
        for buffer in buffers { buffer.deallocate() }
    }

    package func copy<Record>(_ records: [Record]) -> UnsafePointer<Record>? {
        guard !records.isEmpty else { return nil }
        let buffer = UnsafeMutablePointer<Record>.allocate(capacity: records.count)
        buffer.initialize(from: records, count: records.count)
        buffers.append(UnsafeMutableRawPointer(buffer))
        return UnsafePointer(buffer)
    }

    package func text(_ text: String?) -> VeText {
        var record = VeText()
        guard let text else { return record }
        let bytes = Array(text.utf8)
        record.present = 1
        record.count = UInt64(bytes.count)
        record.data = copy(bytes)
        return record
    }

    package func record(_ failure: EngineFailure) -> VeFailure {
        var record = VeFailure()
        record.module = failure.module.bridgeTag
        record.kind = failure.kind.bridgeTag
        record.code = text(failure.code)
        record.message = text(failure.message)
        record.underlying = text(failure.underlying)
        if let seconds = failure.retryAfterSeconds {
            record.has_retry_after = 1
            record.retry_after_seconds = seconds
        }
        switch failure.retryable {
        case nil: record.retryable = VE_RETRYABLE_UNCLASSIFIED
        case false?: record.retryable = VE_RETRYABLE_NO
        case true?: record.retryable = VE_RETRYABLE_YES
        }
        return record
    }

    func record(_ result: STTResult) -> VeTranscript {
        var record = VeTranscript()
        record.text = text(result.text)
        record.state = result.state.bridgeTag
        record.language = text(result.language)
        if let confidence = result.confidence {
            record.has_confidence = 1
            record.confidence = confidence
        }
        if let words = result.words {
            record.has_words = 1
            record.word_count = UInt64(words.count)
            record.words = copy(words.map(self.record))
        }
        if let segments = result.segments {
            record.has_segments = 1
            record.segment_count = UInt64(segments.count)
            record.segments = copy(segments.map(self.record))
        }
        return record
    }

    func record(_ word: WordTiming) -> VeWord {
        var record = VeWord()
        record.word = text(word.word)
        record.start = word.start
        record.end = word.end
        return record
    }

    func record(_ segment: STTSegment) -> VeSegment {
        var record = VeSegment()
        record.index = Int64(segment.index)
        record.start = segment.start
        record.end = segment.end
        record.text = text(segment.text)
        if let failure = segment.failure {
            record.failure = copy([self.record(failure)])
        }
        record.skipped_silent = segment.skippedSilent ? 1 : 0
        return record
    }

    func record(_ event: AudioDeviceEvent) -> VeDeviceEvent {
        var record = VeDeviceEvent()
        switch event {
        case .deviceLost(let device):
            record.kind = VE_DEVICE_LOST
            record.id = text(device.id)
            record.name = text(device.name)
            record.model_id = text(device.modelID)
        case .devicesChanged:
            record.kind = VE_DEVICES_CHANGED
        case .unknown(let type):
            record.kind = VE_DEVICE_UNKNOWN
            record.unknown_type = text(type)
        }
        return record
    }
}

extension SessionPolicy {
    var bridgeRecord: VePolicy {
        var record = VePolicy()
        record.silence_floor_dbfs = silenceFloorDBFS
        record.min_take_seconds = minTakeSeconds
        record.max_take_seconds = maxTakeSeconds
        record.stt_timeout_seconds = sttTimeoutSeconds
        record.stt_timeout_audio_span_seconds = sttTimeoutAudioSpanSeconds
        record.level_event_interval = levelEventInterval
        record.speech_queue_limit = Int64(speechQueueLimit)
        record.sanitize_spoken_text = sanitizeSpokenText ? 1 : 0
        record.retain_take_audio = retainTakeAudio ? 1 : 0
        record.stall_report_seconds = stallReportSeconds
        return record
    }
}
