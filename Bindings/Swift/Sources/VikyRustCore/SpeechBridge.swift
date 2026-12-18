internal import VikyBridge
import VikyEngineCore

final class SpeechBridge: Sendable {
    private let handle: UInt64

    init(policy: SessionPolicy) throws(EngineFailure) {
        var config = VeSpeechConfig()
        config.abi_revision = VE_ABI_REVISION
        config.policy = policy.speechRecord

        var handle: UInt64 = 0
        var batch = VeSpeechBatch()
        defer { ve_speech_release(&batch) }
        switch ve_speech_create(&config, &handle, &batch) {
        case VE_STATUS_OK:
            self.handle = handle
        case VE_STATUS_INCOMPATIBLE_ABI:
            throw EngineFailure(
                module: .session,
                kind: .fatal,
                code: "bridge-abi-mismatch",
                message: "VikyRust expects bridge ABI \(VE_ABI_REVISION) but the linked archive provides "
                    + "\(ve_abi()); rebuild it with scripts/build-rust-bridge.sh")
        case VE_STATUS_POLICY_REJECTED:
            throw policyRejection(in: SpeechEffect.copy(batch))
        case let status:
            preconditionFailure("the Rust bridge refused a speech session with status \(status)")
        }
    }

    deinit {
        _ = ve_speech_close(handle)
    }

    func step(_ input: SpeechInput, atNanoseconds nanoseconds: UInt64) -> [SpeechEffect] {
        let (status, effects) = send(input, atNanoseconds: nanoseconds)
        switch status {
        case VE_STATUS_OK, VE_STATUS_POISONED:
            return effects
        default:
            preconditionFailure("the Rust bridge refused a speech input with status \(status)")
        }
    }

    func configure(
        _ policy: SessionPolicy, atNanoseconds nanoseconds: UInt64
    ) throws(EngineFailure) -> [SpeechEffect] {
        let (status, effects) = send(.configure(policy), atNanoseconds: nanoseconds)
        switch status {
        case VE_STATUS_OK, VE_STATUS_POISONED:
            return effects
        case VE_STATUS_POLICY_REJECTED:
            throw policyRejection(in: effects)
        default:
            preconditionFailure("the Rust bridge refused a speech policy with status \(status)")
        }
    }

    private func send(
        _ input: SpeechInput, atNanoseconds nanoseconds: UInt64
    ) -> (status: Int32, effects: [SpeechEffect]) {
        let arena = BridgeArena()
        var record = input.record(in: arena)
        record.at_nanoseconds = nanoseconds
        var batch = VeSpeechBatch()
        defer { ve_speech_release(&batch) }
        let status = withExtendedLifetime(arena) { ve_speech_step(handle, &record, &batch) }
        return (status, SpeechEffect.copy(batch))
    }
}

private func policyRejection(in effects: [SpeechEffect]) -> EngineFailure {
    guard case .emit(.engineError(let failure))? = effects.first else {
        preconditionFailure("the Rust bridge rejected a speech policy without naming the reason")
    }
    return failure
}
