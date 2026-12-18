import Testing
import VikyEngineAppleMeeting

@Suite("Meeting speaker turns")
struct MeetingSpeakerTurnsTests {

    @Test("a sub-minimum run between two others is absorbed into the one before it")
    func shortMiddleRunIsAbsorbedBackward() {
        let turns = MeetingSpeakerTurns.turns(
            from: [run("a", 0, 5), run("b", 5, 5.2), run("c", 5.2, 10)],
            maxTurnSeconds: nil)

        #expect(turns == [turn("a", 0, 5.2), turn("c", 5.2, 10)])
    }

    @Test("a leading sub-minimum run is absorbed into the turn after it")
    func shortLeadingRunIsAbsorbedForward() {
        let turns = MeetingSpeakerTurns.turns(
            from: [run("b", 0, 0.2), run("a", 0.2, 5)],
            maxTurnSeconds: nil)

        #expect(turns == [turn("a", 0, 5)])
    }

    @Test("a sub-minimum run farther than the merge gap from both neighbours is dropped, not absorbed")
    func distantShortRunIsDropped() {
        #expect(
            MeetingSpeakerTurns.turns(
                from: [run("a", 0, 50), run("a", 3_000, 3_000.2)], maxTurnSeconds: nil) == [turn("a", 0, 50)])
        #expect(
            MeetingSpeakerTurns.turns(
                from: [run("a", 0, 5), run("b", 5.8, 6), run("c", 7, 10)], maxTurnSeconds: nil)
                == [turn("a", 0, 5), turn("c", 7, 10)])
        #expect(
            MeetingSpeakerTurns.turns(
                from: [run("b", 0, 0.2), run("a", 0.6, 5)], maxTurnSeconds: nil) == [turn("a", 0, 5)])
    }

    @Test("a lone sub-minimum run yields no turn")
    func loneShortRunIsDropped() {
        #expect(MeetingSpeakerTurns.turns(from: [run("a", 3, 3.2)], maxTurnSeconds: nil).isEmpty)
    }

    @Test("a cut never leaves a tail shorter than the decoder minimum")
    func longTurnTailIsFoldedIntoThePreviousPiece() {
        let turns = MeetingSpeakerTurns.turns(from: [run("a", 0, 120.1)], maxTurnSeconds: 60)

        #expect(turns == [turn("a", 0, 60), turn("a", 60, 120.1)])
    }

    @Test("same-speaker runs under the merge gap join, and every output turn is decodable")
    func outputTurnsAreSortedDisjointAndLongEnough() {
        let turns = MeetingSpeakerTurns.turns(
            from: [
                run("a", 0, 2), run("a", 2.3, 4), run("b", 4, 4.1), run("c", 4.1, 4.25),
                run("b", 4.25, 9), run("a", 9, 9.1),
            ],
            maxTurnSeconds: 60)

        #expect(turns == [turn("a", 0, 4.25), turn("b", 4.25, 9.1)])
        for turn in turns {
            #expect(turn.endSeconds - turn.startSeconds >= MeetingSpeakerTurns.minimumTurnSeconds)
        }
        for (previous, next) in zip(turns, turns.dropFirst()) {
            #expect(previous.endSeconds <= next.startSeconds)
        }
    }
}

private func run(_ speakerID: String, _ start: Double, _ end: Double) -> MeetingSpeakerRun {
    MeetingSpeakerRun(speakerID: speakerID, startSeconds: start, endSeconds: end)
}

private func turn(_ speakerID: String, _ start: Double, _ end: Double) -> MeetingSpeakerTurn {
    MeetingSpeakerTurn(speakerID: speakerID, startSeconds: start, endSeconds: end)
}
