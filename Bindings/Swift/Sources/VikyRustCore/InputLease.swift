import Synchronization
internal import VikyBridge
import VikyEngineCore

public final class InputArbiter: Sendable {
    let handle: UInt64
    private let lastOwner = Atomic<UInt64>(0)

    public init() throws(EngineFailure) {
        try requireAudioBridge()
        var handle: UInt64 = 0
        switch ve_arbiter_create(&handle) {
        case VE_STATUS_OK: self.handle = handle
        case VE_STATUS_POISONED: throw AudioRefusal.poisoned.failure
        case let status: preconditionFailure("the Rust bridge refused an arbiter with status \(status)")
        }
    }

    deinit {
        let status = ve_arbiter_close(handle)
        assert(status == VE_STATUS_OK, "an input arbiter closed with status \(status) while a lease was live")
    }

    func nextOwner() -> UInt64 {
        lastOwner.wrappingAdd(1, ordering: .relaxed).newValue
    }
}

public final class LeasedAudioInput: AudioInput {
    private struct State {
        var selection = AudioDeviceSelection.systemDefault
        var capture: InputCapture?
        var handoff: AudioHandoff?
        var closedTiming = CaptureTiming()
    }

    private let arbiter: InputArbiter
    private let source: InputPacketSource
    private let capacitySamples: Int
    private let sharedBudget: AudioSampleBudget?
    private let budget: AudioSampleBudget
    private let deviceEventRelay = DeviceEventRelay()
    private let state = Mutex(State())

    public init(
        arbiter: InputArbiter, source: InputPacketSource, capacitySamples: Int,
        within sharedBudget: AudioSampleBudget? = nil
    ) throws(EngineFailure) {
        self.arbiter = arbiter
        self.source = source
        self.capacitySamples = capacitySamples
        self.sharedBudget = sharedBudget
        self.budget = try AudioSampleBudget(limitSamples: capacitySamples, within: sharedBudget)
    }

    deinit {
        state.withLock { $0.capture }?.cancel()
    }

    public var captureOutcome: CaptureOutcome {
        state.withLock { $0.capture }?.outcome ?? CaptureOutcome()
    }

    public var captureTiming: CaptureTiming {
        state.withLock { $0.handoff?.timing ?? $0.closedTiming }
    }

    public func devices() async throws(EngineFailure) -> [AudioDevice] {
        try await source.devices()
    }

    public func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        deviceEventRelay.subscribe()
    }

    public func boundDeviceUID() async -> String? {
        state.withLock { $0.capture }?.boundDeviceUID
    }

    public func setPreferredDevice(_ selection: AudioDeviceSelection) async {
        let capture = state.withLock { state in
            state.selection = selection
            return state.capture
        }
        await capture?.switchDevice(to: selection)
    }

    public func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        let handoff = AudioHandoff(budget: budget)
        let (capture, previous) = state.withLock { state in
            let capture = InputCapture(
                arbiter: arbiter, source: source, selection: state.selection,
                capacitySamples: capacitySamples, sharedBudget: sharedBudget,
                deliver: { admitted, _ in handoff.push(admitted.chunks) },
                deviceEventRecipient: { [deviceEventRelay] in return { deviceEventRelay.send($0) } },
                deviceEventsEnded: { [deviceEventRelay] in deviceEventRelay.finish() },
                drained: { _ in handoff.finish() },
                finished: { _ in handoff.finish() })
            defer {
                state.capture = capture
                state.handoff = handoff
            }
            return (capture, state.capture)
        }
        await previous?.stop()
        try await capture.open()
        return AsyncStream(
            unfolding: { await handoff.next() },
            onCancel: {
                handoff.discard()
                capture.cancel()
            })
    }

    public func stop() async {
        await close(state.withLock { $0.capture })
    }

    public func cancel() async {
        let (capture, handoff) = state.withLock { ($0.capture, $0.handoff) }
        capture?.cancel()
        handoff?.discard()
        await close(capture)
    }

    public func setPaused(_ paused: Bool) -> Bool {
        state.withLock { $0.capture }?.setPaused(paused) ?? false
    }

    public func push(_ samples: [Float]) async -> Bool { false }

    private func close(_ capture: InputCapture?) async {
        await capture?.stop()
        state.withLock { state in
            if state.capture === capture {
                if let handoff = state.handoff { state.closedTiming = handoff.timing }
                state.handoff = nil
                deviceEventRelay.finish()
            }
        }
    }
}

extension LeasedAudioInput: LeaseBoundInput, CaptureOutcomeReporting {
    var captureFailure: EngineFailure? { captureOutcome.failure }
}
