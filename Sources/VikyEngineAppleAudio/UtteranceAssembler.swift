import Foundation

/// Pure state for one streamed output utterance.
package struct UtteranceAssembler {
    package enum DrainVerdict: Equatable {
        case notYet
        case drained
        case alreadyReported
    }

    private let sampleRate: Double
    private let coalesceFrames: Int
    private var pending: [Float] = []
    private var scheduledFrames = 0
    private var completedFrames = 0
    private var inFlightBuffers = 0
    private var needsResumeRamp = false
    private var finished = false
    private var invalidated = false
    private var drainReported = false

    package init(sampleRate: Double, coalesceSeconds: Double = 0.1) {
        self.sampleRate = sampleRate
        self.coalesceFrames = Self.coalescingFrames(sampleRate: sampleRate, seconds: coalesceSeconds)
    }

    /// Appends samples and emits the whole accumulated block once the coalescing floor is reached.
    package mutating func append(_ samples: [Float]) -> [Float]? {
        guard !invalidated, !finished else { return nil }
        pending.append(contentsOf: samples)
        guard pending.count >= coalesceFrames, !pending.isEmpty else { return nil }
        let emitted = pending
        pending.removeAll(keepingCapacity: true)
        return emitted
    }

    /// Returns the sub-floor tail, if any.
    package mutating func finish() -> [Float]? {
        guard !invalidated, !pending.isEmpty else { return nil }
        let emitted = pending
        pending.removeAll(keepingCapacity: true)
        return emitted
    }

    package mutating func bufferScheduled(frames: Int) {
        guard !invalidated, !finished else { return }
        scheduledFrames = saturatingAdd(scheduledFrames, max(0, frames))
        inFlightBuffers += 1
        needsResumeRamp = false
    }

    package mutating func consumeResumeRamp() -> Bool {
        guard needsResumeRamp else { return false }
        needsResumeRamp = false
        return true
    }

    package mutating func bufferCompleted(frames: Int) -> DrainVerdict {
        guard !drainReported else { return .alreadyReported }
        completedFrames = min(
            scheduledFrames,
            saturatingAdd(completedFrames, max(0, frames))
        )
        inFlightBuffers = max(0, inFlightBuffers - 1)
        if inFlightBuffers == 0, !finished {
            needsResumeRamp = true
        }
        return maybeDrain()
    }

    package mutating func markFinished() -> DrainVerdict {
        guard !drainReported else { return .alreadyReported }
        finished = true
        return maybeDrain()
    }

    /// Invalidates this run. Later callbacks cannot report a drain for discarded audio.
    package mutating func invalidate() -> DrainVerdict {
        guard !drainReported else { return .alreadyReported }
        invalidated = true
        pending.removeAll(keepingCapacity: false)
        scheduledFrames = 0
        completedFrames = 0
        inFlightBuffers = 0
        needsResumeRamp = false
        drainReported = true
        return .alreadyReported
    }

    package var renderedSeconds: Double {
        Double(completedFrames) / sampleRate
    }

    private mutating func maybeDrain() -> DrainVerdict {
        guard finished, completedFrames >= scheduledFrames else { return .notYet }
        drainReported = true
        return .drained
    }

    private static func coalescingFrames(sampleRate: Double, seconds: Double) -> Int {
        guard sampleRate.isFinite, sampleRate > 0, seconds.isFinite, seconds > 0 else { return 1 }
        let product = sampleRate * seconds
        guard product.isFinite else { return Int.max }
        guard product < Double(Int.max) else { return Int.max }
        return max(1, Int(product))
    }

}
