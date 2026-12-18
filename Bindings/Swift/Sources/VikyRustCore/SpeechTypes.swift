import VikyEngineCore

public enum SpeechSessionEvent: Sendable, Equatable {
    case speaking(Bool)
    case scheduled(request: TTSRequestID, ahead: Int)
    case started(request: TTSRequestID, voice: String?)
    case outputOpened(request: TTSRequestID, sampleRate: Double)
    case firstFrameRendered(request: TTSRequestID)
    case level(AudioLevelSample)
    case ended(request: TTSRequestID, outcome: SpeechOutcome)
    case failed(EngineFailure)
}

public struct SpeechOutcome: Sendable, Equatable {
    public var reason: SpeechEndReason
    public var playedSeconds: Double
    public var timing: TurnTiming

    public init(reason: SpeechEndReason, playedSeconds: Double, timing: TurnTiming) {
        self.reason = reason
        self.playedSeconds = playedSeconds
        self.timing = timing
    }
}

public struct SpeechTicket: Sendable {
    public let request: TTSRequestID
    public let ahead: Int
    let progress: SpeechProgress

    public func opened() async throws(EngineFailure) {
        try await progress.opened.value.get()
    }

    public func ended() async -> SpeechOutcome {
        await progress.ended.value
    }
}
