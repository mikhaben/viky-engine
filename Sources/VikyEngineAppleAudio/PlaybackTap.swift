import AVFoundation
import Synchronization
import VikyEngineCore

final class PlaybackLevelSlot: Sendable {
    private let packed = Atomic<UInt64>(0)
    private let hasValue = Atomic<Bool>(false)

    func measure(_ buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        var sumSquares: Float = 0
        var peak: Float = 0
        for index in 0..<count {
            let sample = channel[index]
            sumSquares += sample * sample
            peak = max(peak, abs(sample))
        }
        store(rms: (sumSquares / Float(count)).squareRoot(), peak: peak)
    }

    func load() -> AudioLevelSample? {
        guard hasValue.load(ordering: .acquiring) else { return nil }
        let value = packed.load(ordering: .relaxed)
        return AudioLevelSample(
            rms: Float(bitPattern: UInt32(value >> 32)),
            peak: Float(bitPattern: UInt32(value & 0xFFFF_FFFF)))
    }

    private func store(rms: Float, peak: Float) {
        let value = (UInt64(rms.bitPattern) << 32) | UInt64(peak.bitPattern)
        packed.store(value, ordering: .relaxed)
        hasValue.store(true, ordering: .releasing)
    }
}

enum PlaybackTap {
    private static let bufferSize: AVAudioFrameCount = 1_024

    static func install(
        on node: AVAudioMixerNode, level: PlaybackLevelSlot?, observation: FirstRenderObservation?
    ) {
        node.removeTap(onBus: 0)
        if let observation {
            node.installTap(onBus: 0, bufferSize: bufferSize, format: node.outputFormat(forBus: 0)) {
                @Sendable buffer, time in
                observation.consume(buffer, at: time)
                level?.measure(buffer)
            }
        } else if let level {
            node.installTap(onBus: 0, bufferSize: bufferSize, format: node.outputFormat(forBus: 0)) {
                @Sendable buffer, _ in
                level.measure(buffer)
            }
        }
    }
}
