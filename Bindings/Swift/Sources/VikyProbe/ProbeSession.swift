import VikyEngineCore
import VikyRust

protocol ProbeSession: Sendable {
    func events() async -> AsyncStream<EngineEvent>
    func send(_ command: EngineCommand) async
    func pushAudio(_ samples: [Float]) async
    func takeAudio(for turn: TurnID) async -> [Float]?
    func shutdown() async
}

extension RustSession: ProbeSession {}
extension EngineSession: ProbeSession {}

struct ProbeFailure: Error, CustomStringConvertible {
    let description: String
}

func expect(_ condition: Bool, _ failure: @autoclosure () -> String) throws {
    guard condition else { throw ProbeFailure(description: failure()) }
}

func describe(_ event: EngineEvent) -> String? {
    switch event {
    case .audioLevel: nil
    case .sessionState(let state): state.rawValue
    case .inputDeviceEvent: "input.device"
    case .turnStarted(let turn, _): "turn.started(\(turn.rawValue))"
    case .sttPartial(let turn, _, _, _): "stt.partial(\(turn.rawValue))"
    case .turnCompleted(let turn, let transcript, _):
        "turn.completed(\(turn.rawValue),\(transcript.text.isEmpty ? "empty" : "text"))"
    case .turnFailed(let turn, let failure, _): "turn.failed(\(turn.rawValue),\(failure.code))"
    case .turnCancelled(let turn, _, _): "turn.cancelled(\(turn.rawValue))"
    case .turnProgress(let turn, _, _): "turn.progress(\(turn.rawValue))"
    case .speechStarted: "speech.started"
    case .speechEnded: "speech.ended"
    case .capabilityMissing(_, let command): "capability.missing(\(command))"
    case .engineError(let failure): "engine.error(\(failure.code))"
    case .unknown(let type): "unknown(\(type))"
    }
}
