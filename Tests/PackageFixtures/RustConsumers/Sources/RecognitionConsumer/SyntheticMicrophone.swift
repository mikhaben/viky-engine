import Synchronization
import VikyEngineAppleAudio
import VikyEngineCore
import VikyRustCore

final class SyntheticMicrophone: Sendable {
    private static let deviceUID = "synthetic"
    private static let packetSamples = 1_600
    private static let sampleNanoseconds: UInt64 = 62_500

    private let samples: [Float]
    private let packets = Mutex<InputPacketSource.Packets.Continuation?>(nil)

    init(samples: [Float]) {
        self.samples = samples
    }

    func makeSource() -> InputPacketSource {
        let end = UInt64(samples.count) * Self.sampleNanoseconds
        return InputPacketSource(
            devices: { () async throws(EngineFailure) in [] },
            observeDevices: { _ in return {} },
            route: { _ throws(EngineFailure) in
                InputPacketSource.Route(deviceUID: Self.deviceUID) { _ throws(EngineFailure) in self.open() }
            },
            select: { _ in },
            stop: { self.packets.withLock { $0.take() }?.finish() },
            now: { end })
    }

    private func open() -> InputPacketSource.Packets {
        let (stream, continuation) = InputPacketSource.Packets.makeStream()
        for start in stride(from: 0, to: samples.count, by: Self.packetSamples) {
            continuation.yield(
                TimestampedInputPacket(
                    samples: Array(samples[start..<min(start + Self.packetSamples, samples.count)]),
                    startSample: Int64(start), captureNanoseconds: UInt64(start) * Self.sampleNanoseconds,
                    graphEpoch: 1, deviceUID: Self.deviceUID))
        }
        packets.withLock { $0 = continuation }
        return stream
    }
}
