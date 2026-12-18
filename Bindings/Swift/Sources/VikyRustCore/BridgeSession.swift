internal import VikyBridge
import VikyEngineCore

final class BridgeSession: Sendable {
    private let handle: UInt64

    init(
        hasAudioInput: Bool, hasAudioOutput: Bool = false, stt: STTCapabilities?, hasTTS: Bool = false,
        policy: SessionPolicy, abiRevision: UInt32 = VE_ABI_REVISION
    ) throws(EngineFailure) {
        var config = VeConfig()
        config.abi_revision = abiRevision
        config.capabilities = hasAudioInput ? VE_CAPABILITY_AUDIO_INPUT : 0
        if hasAudioOutput { config.capabilities |= VE_CAPABILITY_AUDIO_OUTPUT }
        if hasTTS { config.capabilities |= VE_CAPABILITY_TTS }
        if let stt {
            config.capabilities |= stt.streaming ? VE_CAPABILITY_STT_STREAMING : VE_CAPABILITY_STT_BATCH
        }
        config.policy = policy.bridgeRecord

        var handle: UInt64 = 0
        var batch = VeBatch()
        defer { ve_release(&batch) }
        switch ve_create(&config, &handle, &batch) {
        case VE_STATUS_OK:
            self.handle = handle
        case VE_STATUS_INCOMPATIBLE_ABI:
            throw EngineFailure(
                module: .session,
                kind: .fatal,
                code: "bridge-abi-mismatch",
                message: "VikyRust expects bridge ABI \(abiRevision) but the linked archive provides "
                    + "\(ve_abi()); rebuild it with scripts/build-rust-bridge.sh")
        case VE_STATUS_POLICY_REJECTED:
            guard case .emit(.engineError(let failure))? = BridgeEffect.copy(batch).first else {
                preconditionFailure("the Rust bridge rejected a policy without naming the reason")
            }
            throw failure
        case let status:
            preconditionFailure("the Rust bridge refused a session with status \(status)")
        }
    }

    deinit {
        _ = ve_close(handle)
    }

    func step(_ input: BridgeInput, atNanoseconds nanoseconds: UInt64) -> [BridgeEffect] {
        let arena = BridgeArena()
        var record = input.record(in: arena)
        record.at_nanoseconds = nanoseconds
        var batch = VeBatch()
        defer { ve_release(&batch) }
        let status = input.capturedSamples.withUnsafeBufferPointer { samples in
            record.samples = VeSamples(data: samples.baseAddress, count: UInt64(samples.count))
            return withExtendedLifetime(arena) { ve_step(handle, &record, &batch) }
        }
        switch status {
        case VE_STATUS_OK, VE_STATUS_CLOSED, VE_STATUS_POISONED:
            return BridgeEffect.copy(batch)
        default:
            preconditionFailure("the Rust bridge refused a session input with status \(status)")
        }
    }
}
