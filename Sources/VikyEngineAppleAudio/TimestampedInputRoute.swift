import AudioToolbox
import CoreAudio
import CoreMedia
import Synchronization
import VikyEngineCore

final class TimestampedInputRoute: Sendable {
    struct Graph: Sendable {
        let epoch: UInt64
        let deviceUID: String
        let isStillBound: @Sendable () -> Bool
    }

    private enum End {
        case finished
        case failed(EngineFailure)
    }

    private enum Phase {
        case capturing
        case finishing
        case draining
    }

    private struct State {
        var requiredUID: String?
        var replacesMissingPin: Bool
        var opening: (epoch: UInt64, overflow: EngineFailure?)?
        var active: Graph?
        var packets: [TimestampedInputPacket] = []
        var bufferedSamples = 0
        var end: End?
        var phase = Phase.capturing
        var readers: [CheckedContinuation<Void, Never>] = []
        var cancelHandler: (@Sendable () -> Void)?
        var isCancelled = false

        mutating func discardPackets() {
            packets.removeAll()
            bufferedSamples = 0
        }

        mutating func takeReaders() -> [CheckedContinuation<Void, Never>] {
            defer { readers.removeAll() }
            return readers
        }
    }

    private enum Head {
        case packet(from: Graph, startSample: Int64)
        case ended(End)
        case empty
    }

    private static let lastEpoch = Atomic<UInt64>(0)

    let selection: AudioDeviceSelection
    let requestedAt: CMTime
    private let capacitySamples: Int
    private let onUnboundGraph: @Sendable (UInt64) -> Void
    private let state: Mutex<State>

    init(
        device: ResolvedInputDevice, capacitySamples: Int, requestedAt: CMTime = .invalid,
        onUnboundGraph: @escaping @Sendable (UInt64) -> Void
    ) {
        self.selection = device.selection
        self.requestedAt = requestedAt
        self.capacitySamples = capacitySamples
        self.onUnboundGraph = onUnboundGraph
        self.state = Mutex(State(requiredUID: device.uid, replacesMissingPin: device.replacesMissingPin))
    }

    func deviceToPin(
        for selection: AudioDeviceSelection, devices: InputDeviceReader = .coreAudio
    ) throws(EngineFailure) -> AudioDeviceID? {
        guard case .device = selection else { return nil }
        guard let uid = state.withLock({ $0.requiredUID }) else { throw TimestampedInputFailure.noInputDevice }
        guard let id = devices.deviceID(uid) else {
            throw TimestampedInputFailure.deviceLost(uid)
        }
        guard let other = devices.replacement(for: id) else { return id }
        state.withLock { $0.requiredUID = other.uid }
        return other.id
    }

    var requiredUID: String? { state.withLock { $0.requiredUID } }
    var isCancelled: Bool { state.withLock { $0.isCancelled } }

    func authorizes(_ uid: String) -> Bool { [nil, uid].contains(requiredUID) }

    func graph(
        boundUID: String?, isStillBound: @escaping @Sendable () -> Bool
    ) throws(EngineFailure) -> Graph {
        guard let boundUID else { throw TimestampedInputFailure.unidentifiedDevice }
        return try state.withLock { state throws(EngineFailure) in
            if let required = state.requiredUID, required != boundUID {
                throw TimestampedInputFailure.deviceChanged(expected: required, bound: boundUID)
            }
            let epoch = Self.lastEpoch.wrappingAdd(1, ordering: .relaxed).newValue
            if state.phase == .capturing, state.end == nil, state.active == nil {
                state.discardPackets()
                state.opening = (epoch, nil)
            }
            return Graph(epoch: epoch, deviceUID: boundUID, isStillBound: isStillBound)
        }
    }

    func sink(for graph: Graph) -> @Sendable (AudioChunk, UInt64) -> Void {
        { [self] chunk, hostTime in offer(chunk, hostTime: hostTime, from: graph) }
    }

    func activate(_ graph: Graph, followsDefault: Bool) {
        let readers = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard state.phase == .capturing, state.end == nil,
                let opening = state.opening, opening.epoch == graph.epoch
            else { return [] }
            state.opening = nil
            state.active = graph
            state.end = opening.overflow.map(End.failed)
            if followsDefault { state.requiredUID = nil }
            return state.takeReaders()
        }
        for reader in readers { reader.resume() }
    }

    func discardOpening(_ graph: Graph) {
        state.withLock { state in
            guard state.opening?.epoch == graph.epoch else { return }
            state.opening = nil
            state.discardPackets()
        }
    }

    func observeDefaultInput(
        for graph: Graph, source: DeviceListSource = .defaultInput
    ) -> DefaultInputObservation {
        DefaultInputObservation(source: source) { [weak self] in
            Task { [weak self] in self?.recheck(graph) }
        }
    }

    func recheck(_ graph: Graph) {
        guard let active = state.withLock({ $0.phase == .capturing ? $0.active : nil }),
            active.epoch == graph.epoch, !active.isStillBound()
        else { return }
        reject(active)
    }

    func invalidate() {
        state.withLock { state in
            state.opening = nil
            state.active = nil
            state.discardPackets()
        }
    }

    var replacesMissingPin: Bool { state.withLock { $0.replacesMissingPin } }

    func authorize(_ device: ResolvedInputDevice?, isNewSelection: Bool) {
        guard isNewSelection || device?.replacesMissingPin == false else { return }
        state.withLock { state in
            state.requiredUID = device?.uid
            state.replacesMissingPin = device?.replacesMissingPin ?? false
        }
    }

    func onCancel(_ handler: @escaping @Sendable () -> Void) {
        let isCancelled = state.withLock { state in
            state.cancelHandler = handler
            return state.isCancelled
        }
        if isCancelled { handler() }
    }

    func finish(with failure: EngineFailure? = nil, stopping: () -> Void = {}) {
        let (shouldFinish, graph) = state.withLock { state -> (Bool, Graph?) in
            guard state.phase == .capturing else { return (false, nil) }
            state.phase = .finishing
            return (true, state.active)
        }
        let isBound = graph?.isStillBound() ?? true
        stopping()
        guard shouldFinish else { return }
        let readers = state.withLock { state in
            var end = failure.map(End.failed) ?? .finished
            if state.opening != nil {
                state.opening = nil
                state.discardPackets()
            }
            if let graph = state.active, !isBound, !state.packets.isEmpty {
                end = .failed(TimestampedInputFailure.deviceLost(graph.deviceUID))
                state.discardPackets()
            }
            if state.end == nil { state.end = end }
            state.active = state.active.map { graph in
                Graph(epoch: graph.epoch, deviceUID: graph.deviceUID, isStillBound: { true })
            }
            state.phase = .draining
            return state.takeReaders()
        }
        for reader in readers { reader.resume() }
    }

    func fail(_ failure: EngineFailure) {
        let readers = state.withLock { state in
            state.opening = nil
            state.active = nil
            state.discardPackets()
            if state.end == nil { state.end = .failed(failure) }
            return state.takeReaders()
        }
        for reader in readers { reader.resume() }
    }

    func next() async throws -> TimestampedInputPacket? {
        try await withTaskCancellationHandler {
            while true {
                try Task.checkCancellation()
                switch head() {
                case .packet(let graph, let startSample):
                    guard graph.isStillBound() else {
                        reject(graph)
                        continue
                    }
                    if let packet = popPacket(from: graph, startSample: startSample) { return packet }
                case .ended(.finished):
                    return nil
                case .ended(.failed(let failure)):
                    throw failure
                case .empty:
                    await waitForChange()
                }
            }
        } onCancel: {
            cancel()
        }
    }

    func cancel() {
        let handler = state.withLock { state in
            state.isCancelled = true
            return state.cancelHandler
        }
        fail(TimestampedInputFailure.cancelled)
        handler?()
    }

    private func offer(_ chunk: AudioChunk, hostTime: UInt64, from graph: Graph) {
        guard !chunk.samples.isEmpty else { return }
        let packet = TimestampedInputPacket(
            samples: chunk.samples,
            startSample: chunk.startSample,
            captureNanoseconds: hostTime > 0 ? AudioConvertHostTimeToNanos(hostTime) : nil,
            graphEpoch: graph.epoch,
            deviceUID: graph.deviceUID)
        let readers = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            guard state.phase == .capturing, state.end == nil else { return [] }
            let isActive = state.active?.epoch == graph.epoch
            guard isActive || (state.opening?.epoch == graph.epoch && state.opening?.overflow == nil) else {
                return []
            }
            let asked = packet.samples.count
            if asked > capacitySamples - state.bufferedSamples {
                let overflow = TimestampedInputFailure.overflow(
                    capacity: capacitySamples, buffered: state.bufferedSamples, asked: asked)
                if isActive {
                    state.end = .failed(overflow)
                } else {
                    state.opening?.overflow = overflow
                }
            } else {
                state.packets.append(packet)
                state.bufferedSamples += asked
            }
            return isActive ? state.takeReaders() : []
        }
        for reader in readers { reader.resume() }
    }

    private func head() -> Head {
        state.withLock { state in
            if state.phase == .finishing { return .empty }
            if let active = state.active, let packet = state.packets.first {
                return .packet(from: active, startSample: packet.startSample)
            }
            if let end = state.end { return .ended(end) }
            return .empty
        }
    }

    private func popPacket(from graph: Graph, startSample: Int64) -> TimestampedInputPacket? {
        state.withLock { state in
            guard state.phase != .finishing, state.active?.epoch == graph.epoch,
                state.packets.first?.startSample == startSample
            else { return nil }
            let packet = state.packets.removeFirst()
            state.bufferedSamples -= packet.samples.count
            return packet
        }
    }

    private func reject(_ graph: Graph) {
        let needsGraph = state.withLock { state in
            guard state.phase == .capturing, state.active?.epoch == graph.epoch else { return false }
            state.active = nil
            state.discardPackets()
            return state.end == nil
        }
        if needsGraph { onUnboundGraph(graph.epoch) }
    }

    private func waitForChange() async {
        await withCheckedContinuation { reader in
            let isReady = state.withLock { state in
                if state.phase != .finishing, state.end != nil || (state.active != nil && !state.packets.isEmpty) {
                    return true
                }
                state.readers.append(reader)
                return false
            }
            if isReady { reader.resume() }
        }
    }
}
