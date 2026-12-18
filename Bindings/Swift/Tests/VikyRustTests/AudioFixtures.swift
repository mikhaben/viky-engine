import Synchronization
import VikyEngineAppleAudio
import VikyEngineCore

@testable import VikyRustCore
@testable import VikyRustRecognition

let desk = AudioDevice(id: "desk", name: "Desk microphone")
let headset = AudioDevice(id: "headset", name: "Headset")
let sampleNanoseconds: UInt64 = 62_500

func pinned(_ device: AudioDevice) -> AudioDeviceSelection {
    .device(uid: device.id, modelID: nil)
}

final class ScriptedMicrophone: Sendable {
    private struct State {
        var defaultDevice = desk
        var device = desk
        var epoch: UInt64 = 0
        var nextSample: Int64 = 0
        var captureDelay: UInt64 = 0
        var now: UInt64 = 0
        var openFailure: EngineFailure?
        var lostWhileOpening: AudioDevice?
        var deviceEventRecipient: AudioDeviceEventRecipient?
        var deviceSubscriptions = 0
        var packets: InputPacketSource.Packets.Continuation?
        var log: [String] = []
    }

    let openEntered = AudioGate()
    private let openGate: AudioGate?
    private let state = Mutex(State())

    init(openGate: AudioGate? = nil) {
        self.openGate = openGate
    }

    var log: [String] { state.withLock { $0.log } }

    var deviceSubscriptions: Int { state.withLock { $0.deviceSubscriptions } }

    func makeSource() -> InputPacketSource {
        InputPacketSource(
            devices: { () async throws(EngineFailure) in [desk, headset] },
            observeDevices: { self.observeDevices($0) },
            route: { selection throws(EngineFailure) in
                let device = self.resolve(selection)
                return InputPacketSource.Route(deviceUID: device.id) { _ throws(EngineFailure) in
                    try await self.open(device)
                }
            },
            select: { selection in
                self.state.withLock { $0.log.append("select \(selection.name)") }
            },
            stop: { self.close() },
            now: { self.state.withLock { $0.now } })
    }

    func setClock(samples: UInt64) {
        state.withLock { $0.now = samples * sampleNanoseconds }
    }

    func refuseToOpen(_ failure: EngineFailure?) {
        state.withLock { $0.openFailure = failure }
    }

    func loseWhileOpening(_ device: AudioDevice?) {
        state.withLock { $0.lostWhileOpening = device }
    }

    func announce(_ event: AudioDeviceEvent) {
        holdDelivery(of: event)()
    }

    func holdDelivery(of event: AudioDeviceEvent) -> @Sendable () -> Void {
        let recipient = state.withLock { $0.deviceEventRecipient }
        let deliver = recipient?()
        return { deliver?(event) }
    }

    func rebuild(on device: AudioDevice) {
        state.withLock { state in
            state.device = device
            state.epoch += 1
        }
    }

    func loseSamples(_ count: Int64) {
        state.withLock { $0.nextSample += count }
    }

    func delayCapture(nanoseconds: UInt64) {
        state.withLock { $0.captureDelay += nanoseconds }
    }

    func hastenCapture(nanoseconds: UInt64) {
        state.withLock { $0.captureDelay -= nanoseconds }
    }

    func send(
        _ count: Int, amplitude: Float? = nil, lateFrom device: AudioDevice? = nil, hasCaptureTime: Bool = true
    ) {
        state.withLock { state in
            let start = state.nextSample
            let samples = (0..<count).map { offset in amplitude ?? ramp(start + Int64(offset)) }
            state.packets?.yield(
                TimestampedInputPacket(
                    samples: samples, startSample: start,
                    captureNanoseconds: hasCaptureTime ? UInt64(start) * sampleNanoseconds + state.captureDelay : nil,
                    graphEpoch: device == nil ? state.epoch : state.epoch - 1,
                    deviceUID: (device ?? state.device).id))
            state.nextSample += Int64(count)
            state.now = max(state.now, UInt64(state.nextSample) * sampleNanoseconds)
        }
    }

    func fail(_ failure: EngineFailure) {
        state.withLock { $0.packets }?.finish(throwing: failure)
    }

    private func observeDevices(
        _ recipient: @escaping AudioDeviceEventRecipient
    ) -> InputPacketSource.EndObservation {
        let subscription = state.withLock { state in
            state.deviceSubscriptions += 1
            state.deviceEventRecipient = recipient
            return state.deviceSubscriptions
        }
        return {
            self.state.withLock { state in
                if state.deviceSubscriptions == subscription { state.deviceEventRecipient = nil }
            }
        }
    }

    private func resolve(_ selection: AudioDeviceSelection) -> AudioDevice {
        switch selection {
        case .systemDefault: state.withLock { $0.defaultDevice }
        case .device(let uid, _): uid == headset.id ? headset : desk
        }
    }

    private func open(_ device: AudioDevice) async throws(EngineFailure) -> InputPacketSource.Packets {
        state.withLock { $0.log.append("open \(device.id)") }
        await openEntered.open()
        await openGate?.wait()
        if let lost = state.withLock({ $0.lostWhileOpening }) { announce(.deviceLost(lost)) }
        if let failure = state.withLock({ $0.openFailure }) { throw failure }
        let (stream, packets) = InputPacketSource.Packets.makeStream()
        state.withLock { state in
            state.device = device
            state.epoch += 1
            state.packets = packets
        }
        return stream
    }

    private func close() {
        let packets = state.withLock { state in
            state.log.append("stop")
            defer {
                state.packets = nil
                state.deviceEventRecipient = nil
            }
            return state.packets
        }
        packets?.finish()
    }
}

actor AudioGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

func ramp(_ position: Int64) -> Float {
    Float(position) / 65_536
}

func rampChunk(_ range: Range<Int64>) -> AudioChunk {
    AudioChunk(samples: range.map(ramp), startSample: range.lowerBound)
}

func everything(in chunks: AsyncStream<AudioChunk>) async -> [AudioChunk] {
    var read: [AudioChunk] = []
    for await chunk in chunks { read.append(chunk) }
    return read
}

extension AudioDeviceSelection {
    fileprivate var name: String {
        switch self {
        case .systemDefault: "default"
        case .device(let uid, _): uid
        }
    }
}
