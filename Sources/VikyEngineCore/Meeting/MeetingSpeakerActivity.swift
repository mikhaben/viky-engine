import Foundation

/// One diarizer slot's exclusive run of speech on the meeting timeline, `[startSeconds, endSeconds)`.
public struct MeetingSlotRun: Sendable, Equatable {
    public let slot: Int
    public let startSeconds: Double
    public let endSeconds: Double

    public init(slot: Int, startSeconds: Double, endSeconds: Double) {
        self.slot = slot
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// Exclusive segmentation over streamed per-frame speaker probabilities (row-major frames × slotCount).
///
/// At each frame the active slot is the argmax among slots with probability ≥ `threshold`; none
/// means silence. One lane is one mix, so overlapping speech goes to the louder slot instead of
/// producing two runs that would decode the same words twice. A frame is "solo" when exactly one
/// slot is at or above the threshold.
///
/// The defaults are FluidAudio's `Nemotron3Diarizer.segments` defaults (`Diarizer.swift:244-269`
/// at v0.17.2): threshold 0.5, minimum run 0.2 s, 10 ms frames.
public struct MeetingActivityTracker: Sendable {
    public let slotCount: Int
    public let frameSeconds: Double
    public let threshold: Float
    public let minimumRunSeconds: Double

    private var frameCount = 0
    private var open: (slot: Int, startFrame: Int)?
    public private(set) var lastSoloRanges: [(slot: Int, startSeconds: Double, endSeconds: Double)] = []

    public init(slotCount: Int, frameSeconds: Double, threshold: Float = 0.5, minimumRunSeconds: Double = 0.2) {
        precondition(slotCount > 0)
        precondition(frameSeconds.isFinite && frameSeconds > 0)
        self.slotCount = slotCount
        self.frameSeconds = frameSeconds
        self.threshold = threshold
        self.minimumRunSeconds = minimumRunSeconds
    }

    /// Seconds of audio whose frames are finalized (frame count × frameSeconds).
    public var finalizedThroughSeconds: Double { seconds(frameCount) }

    /// The run still open at ``finalizedThroughSeconds``, if any.
    public var openRun: MeetingSlotRun? {
        open.map {
            MeetingSlotRun(slot: $0.slot, startSeconds: seconds($0.startFrame), endSeconds: finalizedThroughSeconds)
        }
    }

    /// Consumes newly finalized frames; returns runs that closed within them. Runs shorter than
    /// ``minimumRunSeconds`` are dropped.
    public mutating func consume(probabilities: [Float]) -> [MeetingSlotRun] {
        precondition(probabilities.count % slotCount == 0, "probabilities must be whole frames of \(slotCount) slots")
        let frames = probabilities.count / slotCount
        var closed: [MeetingSlotRun] = []
        var solo: [(slot: Int, startSeconds: Double, endSeconds: Double)] = []
        var soloOpen: (slot: Int, startFrame: Int)?

        for local in 0..<frames {
            let frame = frameCount + local
            let base = local * slotCount
            var active: Int?
            var best: Float = 0
            var above = 0
            for slot in 0..<slotCount {
                let probability = probabilities[base + slot]
                guard probability >= threshold else { continue }
                above += 1
                if active == nil || probability > best {
                    active = slot
                    best = probability
                }
            }

            if active != open?.slot {
                if let open, let run = run(slot: open.slot, from: open.startFrame, to: frame) {
                    closed.append(run)
                }
                open = active.map { ($0, frame) }
            }

            let soloSlot = above == 1 ? active : nil
            if soloSlot != soloOpen?.slot {
                if let soloOpen {
                    solo.append((soloOpen.slot, seconds(soloOpen.startFrame), seconds(frame)))
                }
                soloOpen = soloSlot.map { ($0, frame) }
            }
        }

        frameCount += frames
        if let soloOpen {
            solo.append((soloOpen.slot, seconds(soloOpen.startFrame), seconds(frameCount)))
        }
        lastSoloRanges = solo
        return closed
    }

    /// Closes the open run (if any) and returns it, subject to the minimum.
    public mutating func finish() -> [MeetingSlotRun] {
        lastSoloRanges = []
        guard let open else { return [] }
        self.open = nil
        return run(slot: open.slot, from: open.startFrame, to: frameCount).map { [$0] } ?? []
    }

    private func run(slot: Int, from startFrame: Int, to endFrame: Int) -> MeetingSlotRun? {
        // Compared in frames: 0.49 − 0.29 in seconds lands a rounding step either side of 0.2.
        guard endFrame - startFrame >= Int((minimumRunSeconds / frameSeconds).rounded()) else { return nil }
        return MeetingSlotRun(slot: slot, startSeconds: seconds(startFrame), endSeconds: seconds(endFrame))
    }

    /// Dividing by the frame rate keeps decimal frame times exact (300 frames → 3.0 s, not
    /// 3.0000000000000004), so window edges computed from frames compare equal to grid multiples.
    private func seconds(_ frame: Int) -> Double {
        Double(frame) / (1 / frameSeconds)
    }
}
