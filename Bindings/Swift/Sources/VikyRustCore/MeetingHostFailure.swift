import VikyEngineCore

struct MeetingHostFailure: Sendable {
    let module: ModuleKind
    let code: String
    let message: String

    func wrapping(_ error: any Error) -> EngineFailure {
        (error as? EngineFailure)
            ?? EngineFailure(
                module: module, kind: .recoverable, code: code, message: message, underlying: "\(error)")
    }

    static func source(_ source: MeetingAudioSource) -> MeetingHostFailure {
        MeetingHostFailure(
            module: .session, code: "meeting-source-failed", message: "meeting \(source.rawValue) source failed")
    }

    static let microphoneStart = MeetingHostFailure(
        module: .session, code: "meeting-microphone-start-failed", message: "meeting microphone could not start")

    static func labelling(_ source: MeetingAudioSource) -> MeetingHostFailure {
        MeetingHostFailure(
            module: .stt, code: "meeting-labelling-failed",
            message: "speaker labelling failed for \(source.rawValue)")
    }

    static func archive(_ source: MeetingAudioSource, isStreaming: Bool) -> MeetingHostFailure {
        isStreaming
            ? MeetingHostFailure(
                module: .stt, code: "meeting-replay-reader-failed", message: "meeting replay reader failed")
            : MeetingHostFailure(
                module: .session, code: "meeting-deferred-failed",
                message: "After-Stop transcription failed for \(source.rawValue)")
    }

    static func decoding(_ source: MeetingAudioSource, isStreaming: Bool) -> MeetingHostFailure {
        isStreaming
            ? MeetingHostFailure(
                module: .stt, code: "meeting-replay-provider-failed", message: "meeting replay provider failed")
            : MeetingHostFailure(
                module: .stt, code: "meeting-deferred-provider-failed",
                message: "After-Stop decoding failed for \(source.rawValue)")
    }
}
