import Synchronization
import VikyEngineAppleAudio
import VikyEngineCore

public struct CaptureOutcome: Sendable, Equatable {
    public var failure: EngineFailure?
    public var lostSamples: UInt64 = 0

    public init(failure: EngineFailure? = nil, lostSamples: UInt64 = 0) {
        self.failure = failure
        self.lostSamples = lostSamples
    }
}

public struct CaptureTiming: Sendable, Equatable {
    public internal(set) var firstSampleNanoseconds: UInt64?
    public internal(set) var maximumObservedOffsetNanoseconds: UInt64?
}

final class InputCapture: Sendable {
    typealias Delivery = @Sendable (AdmittedAudio, InputCapture) -> EngineFailure?

    private enum Authorization {
        case systemDefault
        case device(String)

        func permits(_ deviceUID: String) -> Bool {
            switch self {
            case .systemDefault: true
            case .device(let authorized): authorized == deviceUID
            }
        }
    }

    private enum Step {
        case proceed
        case end(EngineFailure?)
    }

    private struct State {
        var selection: AudioDeviceSelection
        var authorization = Authorization.systemDefault
        var lease: UInt64?
        var boundDeviceUID: String?
        var latestGraph: UInt64?
        var retiredGraph: UInt64?
        var nativeQueue: AudioReservation?
        var hasClaim = false
        var pausedAt: UInt64?
        var hasBegun = false
        var isGraphOpen = false
        var isStopRequested = false
        var isCancelled = false
        var isClosed = false
        var endDeviceObservation: InputPacketSource.EndObservation?
        var switching: Task<Void, Never>?
        var closing: Task<Void, Never>?
        var outcome = CaptureOutcome()
        var waiters: [CheckedContinuation<Void, Never>] = []

        var isLive: Bool { !isStopRequested && !isClosed && closing == nil }

        var receivesDeviceEvents: Bool { lease != nil && !isCancelled }

        mutating func awaitNewGraph() {
            boundDeviceUID = nil
            retiredGraph = latestGraph
        }

        mutating func accept(_ packet: TimestampedInputPacket) {
            latestGraph = packet.graphEpoch
            if packet.graphEpoch != retiredGraph { boundDeviceUID = packet.deviceUID }
        }
    }

    let source: InputPacketSource
    private let arbiter: InputArbiter
    private let owner: UInt64
    private let activator: SpeechActivator?
    private let capacitySamples: Int
    private let sharedBudget: AudioSampleBudget?
    private let deliver: Delivery
    private let deviceEventRecipient: AudioDeviceEventRecipient
    private let deviceEventsEnded: @Sendable () -> Void
    private let drained: (@Sendable (EngineFailure?) -> Void)?
    private let finished: @Sendable (EngineFailure?) -> Void
    private let state: Mutex<State>

    init(
        arbiter: InputArbiter, source: InputPacketSource, selection: AudioDeviceSelection,
        capacitySamples: Int, sharedBudget: AudioSampleBudget?, activator: SpeechActivator? = nil,
        deliver: @escaping Delivery, deviceEventRecipient: @escaping AudioDeviceEventRecipient,
        deviceEventsEnded: @escaping @Sendable () -> Void,
        drained: (@Sendable (EngineFailure?) -> Void)? = nil,
        finished: @escaping @Sendable (EngineFailure?) -> Void
    ) {
        self.arbiter = arbiter
        self.source = source
        self.owner = arbiter.nextOwner()
        self.activator = activator
        self.capacitySamples = capacitySamples
        self.sharedBudget = sharedBudget
        self.deliver = deliver
        self.deviceEventRecipient = deviceEventRecipient
        self.deviceEventsEnded = deviceEventsEnded
        self.drained = drained
        self.finished = finished
        self.state = Mutex(State(selection: selection))
    }

    var outcome: CaptureOutcome { state.withLock { $0.outcome } }

    var boundDeviceUID: String? { state.withLock { $0.boundDeviceUID } }

    func open() async throws(EngineFailure) {
        let selection = try begin()
        do throws(EngineFailure) {
            let route = try prepareRoute(for: selection)
            observeDevices()
            let packets = try await route.open(capacitySamples)
            let (isWanted, latestSelection) = state.withLock { state in
                state.isGraphOpen = true
                if state.selection == selection { state.boundDeviceUID = route.deviceUID }
                return (!state.isStopRequested, state.selection)
            }
            guard isWanted else {
                await beginClosing().value
                throw Self.stoppedBeforeOpening
            }
            Task { await self.pump(packets) }
            if latestSelection != selection { await switchGraph(to: latestSelection) }
        } catch {
            await close(error)
            throw error
        }
    }

    func stop() async {
        let (hasBegun, isGraphOpen) = state.withLock { state in
            state.isStopRequested = true
            return (state.hasBegun, state.isGraphOpen)
        }
        guard hasBegun else { return }
        if isGraphOpen { await beginClosing().value }
        await waitUntilClosed()
    }

    func cancel() {
        let isGraphOpen = state.withLock { state in
            guard !state.isClosed else { return false }
            state.isStopRequested = true
            state.isCancelled = true
            if let lease = state.lease { arbiter.revoke(lease) }
            return state.isGraphOpen
        }
        if isGraphOpen { _ = beginClosing() }
    }

    func setPaused(_ paused: Bool) -> Bool {
        state.withLock { state in
            guard state.isLive else { return false }
            let now = source.now()
            if let lease = state.lease {
                do { try arbiter.pause(lease, atNanoseconds: now, paused: paused) } catch { return false }
            }
            if paused {
                state.pausedAt = state.pausedAt ?? now
                activator?.clearPreRoll()
            } else {
                state.pausedAt = nil
            }
            return true
        }
    }

    func switchDevice(to selection: AudioDeviceSelection) async {
        let isGraphOpen = state.withLock { state in
            if state.isGraphOpen, state.selection != selection { state.awaitNewGraph() }
            state.selection = selection
            return state.isGraphOpen
        }
        if isGraphOpen { await switchGraph(to: selection) }
    }

    func exclusively(_ body: () -> Void) {
        state.withLock { _ in body() }
    }

    private func begin() throws(EngineFailure) -> AudioDeviceSelection {
        let (selection, isRepeated, isStopped) = state.withLock { state in
            let isRepeated = state.hasBegun
            state.hasBegun = true
            return (state.selection, isRepeated, state.isStopRequested)
        }
        guard !isRepeated else {
            throw audioFailure("input-capture-used", "this capture was already opened once")
        }
        guard !isStopped else {
            settle(Self.stoppedBeforeOpening)
            throw Self.stoppedBeforeOpening
        }
        return selection
    }

    private func prepareRoute(for selection: AudioDeviceSelection) throws(EngineFailure) -> InputPacketSource.Route {
        try source.claim()
        state.withLock { $0.hasClaim = true }
        let route = try source.route(selection)
        do throws(AudioRefusal) {
            let nativeQueue = try sharedBudget?.reserve(capacitySamples)
            let lease = try arbiter.acquire(route.deviceUID, owner: owner)
            try state.withLock { state throws(AudioRefusal) in
                state.nativeQueue = nativeQueue
                state.lease = lease
                state.authorization = selection == .systemDefault ? .systemDefault : .device(route.deviceUID)
                if let pausedAt = state.pausedAt {
                    try arbiter.pause(lease, atNanoseconds: pausedAt, paused: true)
                }
                try activator?.arm(lease, atNanoseconds: source.now())
            }
        } catch {
            throw error.failure
        }
        return route
    }

    private func observeDevices() {
        let endObservation = source.observeDevices { [weak self] in self?.currentEventRecipient() }
        state.withLock { $0.endDeviceObservation = endObservation }
    }

    private func currentEventRecipient() -> AudioDeviceEventHandler? {
        let recipient = state.withLock { state -> AudioDeviceEventHandler? in
            state.receivesDeviceEvents ? deviceEventRecipient() : nil
        }
        guard let recipient else { return nil }
        return { event in self.forward(event, to: recipient) }
    }

    private func forward(_ event: AudioDeviceEvent, to recipient: AudioDeviceEventHandler) {
        state.withLock { state in
            guard state.receivesDeviceEvents else { return }
            recipient(event)
        }
    }

    private func switchGraph(to selection: AudioDeviceSelection) async {
        let deviceUID = try? source.route(selection).deviceUID
        let switching = state.withLock { state -> Task<Void, Never>? in
            guard state.isLive, state.selection == selection else { return nil }
            if selection == .systemDefault {
                state.authorization = .systemDefault
            } else if let deviceUID {
                state.authorization = .device(deviceUID)
            }
            let switching = Task { [source, previous = state.switching] in
                await previous?.value
                await source.select(selection)
            }
            state.switching = switching
            return switching
        }
        await switching?.value
    }

    private func pump(_ packets: InputPacketSource.Packets) async {
        var ending: EngineFailure?
        do {
            reading: for try await packet in packets {
                switch receive(packet) {
                case .proceed: continue
                case .end(let failure):
                    ending = failure
                    break reading
                }
            }
            if ending == nil, !state.withLock({ $0.isStopRequested }) {
                ending = audioFailure("input-capture-ended", "the microphone stopped delivering audio on its own")
            }
        } catch let failure as EngineFailure {
            ending = failure
        } catch {
            ending = EngineFailure(
                module: .audioInput, kind: .recoverable, code: "input-capture-failed",
                message: "the microphone stream failed", underlying: String(describing: error))
        }
        if let drained {
            let reported = state.withLock { state -> EngineFailure? in
                state.outcome.failure = state.isCancelled ? nil : ending
                return state.outcome.failure
            }
            drained(reported)
        }
        await beginClosing().value
        await close(ending)
    }

    private func receive(_ packet: TimestampedInputPacket) -> Step {
        state.withLock { state in
            do throws(AudioRefusal) {
                let admitted = try admit(packet, in: &state)
                state.accept(packet)
                state.outcome.lostSamples += admitted.lostSamples
                if let failure = deliver(admitted, self) { return .end(failure) }
                return .proceed
            } catch {
                return error.reason == .staleGraph ? .proceed : .end(error.failure)
            }
        }
    }

    private func admit(
        _ packet: TimestampedInputPacket, in state: inout State
    ) throws(AudioRefusal) -> AdmittedAudio {
        guard var lease = state.lease else {
            preconditionFailure("packets are read only between acquiring and releasing the lease")
        }
        do throws(AudioRefusal) {
            return try arbiter.admit(packet, lease: lease, activator: activator)
        } catch {
            guard error.reason == .wrongDevice, state.authorization.permits(packet.deviceUID) else { throw error }
        }
        defer { state.lease = lease }
        try arbiter.rebind(&lease, to: packet.deviceUID, activator: activator)
        return try arbiter.admit(packet, lease: lease, activator: activator)
    }

    private func beginClosing() -> Task<Void, Never> {
        state.withLock { state in
            if let closing = state.closing { return closing }
            let closing = Task { [source, switching = state.switching] in
                await switching?.value
                await source.stop()
            }
            state.closing = closing
            return closing
        }
    }

    private func close(_ failure: EngineFailure?) async {
        let endObservation = state.withLock { $0.endDeviceObservation }
        await endObservation?()
        settle(failure)
    }

    private func settle(_ failure: EngineFailure?) {
        let (reported, waiters) = state.withLock { state in
            if state.endDeviceObservation != nil { deviceEventsEnded() }
            if let lease = state.lease { arbiter.release(lease) }
            if state.hasClaim { source.relinquish() }
            state.endDeviceObservation = nil
            state.lease = nil
            state.hasClaim = false
            state.nativeQueue = nil
            state.isGraphOpen = false
            state.boundDeviceUID = nil
            state.isClosed = true
            state.outcome.failure = state.isCancelled ? nil : failure
            defer { state.waiters = [] }
            return (state.outcome.failure, state.waiters)
        }
        finished(reported)
        for waiter in waiters { waiter.resume() }
    }

    private func waitUntilClosed() async {
        await withCheckedContinuation { waiter in
            let isClosed = state.withLock { state in
                if !state.isClosed { state.waiters.append(waiter) }
                return state.isClosed
            }
            if isClosed { waiter.resume() }
        }
    }

    private static let stoppedBeforeOpening = audioFailure(
        "input-start-stopped", "the recording was stopped before the microphone opened")
}
