extension EngineFailure {
    static let captureStreamEnded = EngineFailure(
        module: .audioInput,
        kind: .recoverable,
        code: "capture-stream-ended",
        message: "the audio input stream ended while the turn was still capturing — "
            + "the input device went away and could not be recovered"
    )

    static let sttCancelledByProvider = EngineFailure(
        module: .stt,
        kind: .recoverable,
        code: "stt-cancelled",
        message: "the STT engine cancelled its own work while the turn was still waiting for a result"
    )

    static let sttWithoutFinal = EngineFailure(
        module: .stt,
        kind: .recoverable,
        code: "stt-no-final",
        message: "the STT engine finished without producing a result with state == .final; "
            + "every transcribe(_:) stream must end with one"
    )

    static func wrapping(_ error: any Error, module: ModuleKind) -> EngineFailure {
        if let failure = error as? EngineFailure { return failure }
        return EngineFailure(
            module: module,
            kind: .recoverable,
            code: "\(module.rawValue)-failed",
            message: "the \(module.rawValue) module failed",
            underlying: String(describing: error)
        )
    }
}

extension SpeechEndReason {
    var fatalFailure: EngineFailure? {
        guard case .failed(let failure) = self, failure.kind == .fatal else { return nil }
        return failure
    }
}
