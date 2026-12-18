import Testing
import VikyEngineCore

@Suite("Meeting speaker activity")
struct MeetingSpeakerActivityTests {
    /// Two slots, 10 ms frames: slot 0 for 1.0 s, silence 0.3 s, slot 1 for 0.7 s, both 0.4 s
    /// (slot 1 louder), slot 0 alone 0.6 s.
    private static let matrix: [Float] =
        frames(100, [0.9, 0.1])
        + frames(30, [0.1, 0.1])
        + frames(70, [0.2, 0.8])
        + frames(40, [0.6, 0.9])
        + frames(60, [0.7, 0.2])

    @Test("a matrix fed in uneven slices yields the same runs as the matrix fed whole")
    func slicedFeedMatchesWholeFeed() {
        var whole = MeetingActivityTracker(slotCount: 2, frameSeconds: 0.01)
        let wholeRuns = whole.consume(probabilities: Self.matrix) + whole.finish()

        var sliced = MeetingActivityTracker(slotCount: 2, frameSeconds: 0.01)
        var slicedRuns: [MeetingSlotRun] = []
        for range in [0..<(37 * 2), (37 * 2)..<(151 * 2), (151 * 2)..<Self.matrix.count] {
            slicedRuns += sliced.consume(probabilities: Array(Self.matrix[range]))
        }
        slicedRuns += sliced.finish()

        #expect(slicedRuns == wholeRuns)
        #expect(
            wholeRuns == [
                MeetingSlotRun(slot: 0, startSeconds: 0, endSeconds: 1.0),
                MeetingSlotRun(slot: 1, startSeconds: 1.3, endSeconds: 2.4),
                MeetingSlotRun(slot: 0, startSeconds: 2.4, endSeconds: 3.0),
            ])
    }

    @Test("overlapping frames go to the higher slot only, and are not solo")
    func overlapGoesToTheLouderSlot() {
        var tracker = MeetingActivityTracker(slotCount: 2, frameSeconds: 0.01)
        let runs = tracker.consume(probabilities: frames(50, [0.6, 0.9]) + frames(50, [0.9, 0.1]))
        #expect(runs == [MeetingSlotRun(slot: 1, startSeconds: 0, endSeconds: 0.5)])
        #expect(tracker.lastSoloRanges.map(\.slot) == [0])
        #expect(tracker.lastSoloRanges.map(\.startSeconds) == [0.5])
        #expect(tracker.lastSoloRanges.map(\.endSeconds) == [1.0])
    }

    @Test("a run shorter than the minimum is dropped")
    func subMinimumRunIsDropped() {
        var tracker = MeetingActivityTracker(slotCount: 2, frameSeconds: 0.01)
        let runs =
            tracker.consume(probabilities: frames(19, [0.9, 0]) + frames(10, [0, 0]) + frames(20, [0, 0.9]))
            + tracker.finish()
        #expect(runs == [MeetingSlotRun(slot: 1, startSeconds: 0.29, endSeconds: 0.49)])
    }

    @Test("the open run spans to the finalized edge and survives the next slice")
    func openRunSpansToTheFinalizedEdge() {
        var tracker = MeetingActivityTracker(slotCount: 2, frameSeconds: 0.01)
        #expect(tracker.consume(probabilities: frames(30, [0, 0]) + frames(270, [0.8, 0])).isEmpty)
        #expect(tracker.finalizedThroughSeconds == 3.0)
        #expect(tracker.openRun == MeetingSlotRun(slot: 0, startSeconds: 0.3, endSeconds: 3.0))
        #expect(tracker.consume(probabilities: frames(100, [0.8, 0])).isEmpty)
        #expect(tracker.openRun == MeetingSlotRun(slot: 0, startSeconds: 0.3, endSeconds: 4.0))
        #expect(tracker.finish() == [MeetingSlotRun(slot: 0, startSeconds: 0.3, endSeconds: 4.0)])
        #expect(tracker.openRun == nil)
    }

    @Test("solo ranges cover only the frames finalized by the last call")
    func soloRangesAreReportedPerCall() {
        var tracker = MeetingActivityTracker(slotCount: 2, frameSeconds: 0.01)
        _ = tracker.consume(probabilities: frames(100, [0.9, 0]))
        _ = tracker.consume(probabilities: frames(100, [0.9, 0]))
        #expect(tracker.lastSoloRanges.count == 1)
        #expect(tracker.lastSoloRanges.first?.startSeconds == 1.0)
        #expect(tracker.lastSoloRanges.first?.endSeconds == 2.0)
    }
}

private func frames(_ count: Int, _ row: [Float]) -> [Float] {
    Array((0..<count).map { _ in row }.joined())
}
