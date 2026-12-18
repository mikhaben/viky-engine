import Foundation
internal import VikyBridge
import VikyEngineCore

struct MeetingStep: Sendable {
    let effects: [MeetingEffect]
    let rejection: EngineFailure?
    let isPoisoned: Bool
}

final class MeetingBridge: Sendable {
    static var gridSeconds: Double { ve_meeting_grid_seconds() }

    private let handle: UInt64

    init(modules: RustMeetingModules, finalizationDeadline: Duration?) throws(EngineFailure) {
        var config = VeMeetingConfig()
        config.abi_revision = VE_ABI_REVISION
        config.system_streaming = modules.systemSTT.engine.capabilities.streaming ? 1 : 0
        config.system_window_seconds = modules.systemSTT.windowSeconds
        if modules.microphone != nil, let microphone = modules.microphoneSTT {
            config.has_microphone = 1
            config.microphone_streaming = microphone.engine.capabilities.streaming ? 1 : 0
            config.microphone_window_seconds = microphone.windowSeconds
        }
        config.labels_speakers = modules.labelling == nil ? 0 : 1
        if let finalizationDeadline {
            config.has_finalization_deadline = 1
            config.finalization_deadline_seconds = finalizationDeadline / Duration.seconds(1)
        }

        var handle: UInt64 = 0
        var batch = VeMeetingBatch()
        defer { ve_meeting_release(&batch) }
        switch ve_meeting_create(&config, &handle, &batch) {
        case VE_STATUS_OK: self.handle = handle
        case VE_STATUS_POLICY_REJECTED: throw Self.rejection(in: MeetingEffect.copy(batch))
        case VE_STATUS_INCOMPATIBLE_ABI: throw MeetingBridgeFailure.incompatible
        case VE_STATUS_POISONED: throw MeetingBridgeFailure.poisoned
        case let status: preconditionFailure("the Rust bridge refused a meeting with status \(status)")
        }
    }

    deinit {
        _ = ve_meeting_close(handle)
    }

    func step(_ input: MeetingInput, at seconds: Double) -> MeetingStep {
        let arena = BridgeArena()
        var record = input.record(in: arena)
        record.now_seconds = seconds
        var batch = VeMeetingBatch()
        defer { ve_meeting_release(&batch) }
        let status = withExtendedLifetime(arena) { ve_meeting_step(handle, &record, &batch) }
        let effects = MeetingEffect.copy(batch)
        switch status {
        case VE_STATUS_OK:
            return MeetingStep(effects: effects, rejection: nil, isPoisoned: false)
        case VE_STATUS_POLICY_REJECTED:
            return MeetingStep(effects: [], rejection: Self.rejection(in: effects), isPoisoned: false)
        case VE_STATUS_POISONED:
            return MeetingStep(effects: effects, rejection: nil, isPoisoned: true)
        default:
            preconditionFailure("the Rust bridge refused a meeting input with status \(status)")
        }
    }

    private static func rejection(in effects: [MeetingEffect]) -> EngineFailure {
        guard case .returned(let failure?)? = effects.first else {
            preconditionFailure("the Rust bridge rejected a meeting without naming the reason")
        }
        return failure
    }
}

enum MeetingBridgeFailure {
    static var incompatible: EngineFailure {
        EngineFailure(
            module: .session, kind: .fatal, code: "bridge-abi-mismatch",
            message: "VikyRust expects bridge ABI \(VE_ABI_REVISION) but the linked archive provides "
                + "\(ve_abi()); rebuild it with scripts/build-rust-bridge.sh")
    }

    static let poisoned = EngineFailure(
        module: .session, kind: .fatal, code: "session-poisoned",
        message: "the meeting session hit an internal error and cannot continue")
}
