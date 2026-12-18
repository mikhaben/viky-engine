import AVFoundation
import AudioToolbox
import CoreAudio
import Synchronization

public struct FirstRenderedFrame: Sendable, Equatable {
    public let utteranceGeneration: UInt64
    public let renderNanoseconds: UInt64?
}

public final class FirstRenderObservation: Sendable {
    private enum Phase: UInt8, AtomicRepresentable {
        case unarmed
        case awaitingRender
        case rendered
        case endedUnobserved
    }

    private static let noHostTime: UInt64 = 0

    private let phase = Atomic<Phase>(.unarmed)
    private let generation = Atomic<UInt64>(0)
    private let renderNanoseconds = Atomic<UInt64>(FirstRenderObservation.noHostTime)

    init() {}

    public func firstFrame() async -> FirstRenderedFrame? {
        while true {
            if let renderedFrame { return renderedFrame }
            guard phase.load(ordering: .acquiring) != .endedUnobserved else { return nil }
            do { try await Task.sleep(for: .seconds(1.0 / 30.0)) } catch { return renderedFrame }
        }
    }

    var renderedFrame: FirstRenderedFrame? {
        guard phase.load(ordering: .acquiring) == .rendered else { return nil }
        let nanoseconds = renderNanoseconds.load(ordering: .relaxed)
        return FirstRenderedFrame(
            utteranceGeneration: generation.load(ordering: .relaxed),
            renderNanoseconds: nanoseconds == Self.noHostTime ? nil : nanoseconds)
    }

    func arm(generation: UInt64) {
        self.generation.store(generation, ordering: .relaxed)
        _ = phase.compareExchange(expected: .unarmed, desired: .awaitingRender, ordering: .releasing)
    }

    func end() {
        _ = phase.compareExchange(
            expected: .awaitingRender, desired: .endedUnobserved, ordering: .acquiringAndReleasing)
    }

    func consume(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        guard phase.load(ordering: .acquiring) == .awaitingRender,
            let channel = buffer.floatChannelData?[0]
        else { return }
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        guard let frame = samples.firstIndex(where: { abs($0) > 0 }) else { return }
        if time.isHostTimeValid {
            let offset = Double(frame) / buffer.format.sampleRate * 1_000_000_000
            renderNanoseconds.store(
                AudioConvertHostTimeToNanos(time.hostTime) + UInt64(offset.rounded()), ordering: .relaxed)
        }
        _ = phase.compareExchange(expected: .awaitingRender, desired: .rendered, ordering: .releasing)
    }
}
