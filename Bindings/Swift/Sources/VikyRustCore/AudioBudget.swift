internal import VikyBridge
import VikyEngineCore

public final class AudioSampleBudget: Sendable {
    public let limitSamples: Int
    let handle: UInt64

    public init(limitSamples: Int, within parent: AudioSampleBudget? = nil) throws(EngineFailure) {
        guard limitSamples > 0 else {
            throw audioFailure("audio-budget-limit", "max_buffered_samples=\(limitSamples), allowed >= 1")
        }
        try requireAudioBridge()
        var handle: UInt64 = 0
        switch ve_audio_budget_create(parent?.handle ?? 0, UInt64(limitSamples), &handle) {
        case VE_STATUS_OK: self.handle = handle
        case VE_STATUS_POISONED: throw AudioRefusal.poisoned.failure
        case let status: preconditionFailure("the Rust bridge refused an audio budget with status \(status)")
        }
        self.limitSamples = limitSamples
    }

    deinit {
        _ = ve_audio_budget_close(handle)
    }

    public var usedSamples: Int {
        var used: UInt64 = 0
        let status = ve_audio_budget_used(handle, &used)
        precondition(status == VE_STATUS_OK, "the Rust bridge lost an audio budget that is still in use")
        return Int(used)
    }

    func reserve(_ samples: Int) throws(AudioRefusal) -> AudioReservation {
        var reservation: UInt64 = 0
        try audioReply { ve_audio_reserve(handle, UInt64(samples), &reservation, $0) }
        return AudioReservation(handle: reservation)
    }
}

final class AudioReservation: Sendable {
    private let handle: UInt64

    init(handle: UInt64) {
        self.handle = handle
    }

    deinit {
        _ = ve_audio_unreserve(handle)
    }
}
