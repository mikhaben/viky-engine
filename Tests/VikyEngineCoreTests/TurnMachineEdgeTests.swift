import Foundation
import Testing

@testable import VikyEngineCore

/// The edges of the transition table, which `TurnMachineTests` walks the middle of.
///
/// Three things get attacked here. The **gate's boundary values**, because `>=` and `>` are one
/// character apart and the difference is a take silently dropped. Every **`(phase, input)` pair the
/// table has no rule for**, because "returns no effects" is only half the promise — the other half
/// is that the phase, the turn counter and the sample clock did not move either, and nothing
/// asserts that by looking at effects alone. And the **watchdog paths that end a turn the same way
/// a command would**, because a bounded wait that takes a different exit than the command it stands
/// in for is a bug that only shows up after five minutes of recording.
///
/// ``TurnMachine`` is `Equatable` all the way down to its private counters, which is what makes
/// "changed nothing" assertable rather than merely plausible.
@Suite struct TurnMachineEdgeTests {

    // MARK: - The gate's boundaries

    /// The gate is inclusive on both sides: a take that is *exactly* long enough, or *exactly* as
    /// loud as the floor, is transcribed. One sample shorter or one representable step quieter is
    /// not. Both comparisons are `>=`, and both are one keystroke away from silently dropping the
    /// takes that sit on the line.
    @Test func theTakeGateIsInclusiveAtBothOfItsBoundaries() {
        let policy = SessionPolicy()
        let floor = TurnMachine.dbfsToLinear(policy.silenceFloorDBFS)
        let shortest = Int((policy.minTakeSeconds * Double(Audio.sampleRate)).rounded())

        #expect(shortest == 4_800, "0.3 s at 16 kHz — if this moved, the cases below stopped being edges")

        #expect(!isGated(samples: shortest, peak: floor, policy: policy))
        #expect(isGated(samples: shortest - 1, peak: floor, policy: policy))
        #expect(isGated(samples: shortest, peak: floor.nextDown, policy: policy))
    }

    /// A policy is a consumer's to set, including to values that switch the gate off. Nothing in the
    /// machine may treat "no minimum" as a special case — it is the same comparison with a different
    /// number, and a silent take of zero samples still has to reach STT if that is what was asked
    /// for.
    @Test func aGateTurnedOffByPolicyLetsEverythingThrough() {
        var policy = SessionPolicy()
        policy.minTakeSeconds = 0
        policy.silenceFloorDBFS = -.infinity

        #expect(!isGated(samples: 0, peak: 0, policy: policy))
    }

    /// Runs one take through a fresh machine and reports whether the gate dropped it.
    private func isGated(samples: Int, peak: Float, policy: SessionPolicy) -> Bool {
        var machine = TurnMachine()
        _ = machine.handle(.startTurn(origin: .human, transcribe: false, sttStreaming: false), policy: policy)
        if samples > 0 {
            _ = machine.handle(.audio(ChunkStats(sampleCount: samples, rms: peak, peak: peak)), policy: policy)
        }
        return emissions(of: machine.handle(.stopTurn, policy: policy))
            .contains {
                if case .turnCancelled(let t, let r, _) = $0 { t == 1 && r == .policy } else { false }
            }
    }

    // MARK: - The watchdogs that stand in for a stop

    /// Five minutes of room tone. The ceiling stops the take, and the gate still drops it — the
    /// watchdog takes the same exit a `turn.stop` would, rather than a shortcut into STT. The turn
    /// is streaming, so this also pins the teardown of an engine that was opened at `turn.start` and
    /// then never given anything worth transcribing.
    @Test func theMaxTakeCeilingStillAppliesTheGateAndTearsDownAnOpenEngine() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 300, peak: 0.001)), policy: policy)

        #expect(
            machine.handle(.watchdogFired(.maxTake), policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .cancelSTT(turn: 1),
                .emit(
                    .turnCancelled(
                        turn: 1,
                        reason: .policy,
                        verdict: .tooQuiet(
                            peakDBFS: TurnMachine.linearToDBFS(0.001),
                            floorDBFS: Double(SessionPolicy().silenceFloorDBFS)
                        )
                    )
                ),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    // MARK: - Pairs the table has no rule for

    /// Idle is the phase most things arrive in by accident: every completion of every turn that has
    /// already ended lands here. None of it may leave a trace — a turn counter that crept forward
    /// would renumber the next real turn.
    @Test func nothingButAStartMovesAnIdleMachine() {
        let machine = TurnMachine()
        for input in Self.everyInputExceptStart {
            expectInert(input, in: machine)
        }
    }

    /// While capturing: results from an engine belonging to another turn, and the one watchdog that
    /// is not armed in this phase.
    @Test func staleAndIrrelevantInputsAreInertWhileCapturing() {
        let machine = Self.capturing()
        #expect(machine.phase == .capturing(Self.streamingTurn))
        for input in [
            TurnMachine.Input.sttFinished(turn: 99, Self.stale),
            .sttPartial(turn: 99, Self.stale),
            .sttFailed(turn: 99, Fixture.sttUnauthorized),
            .sttFailed(turn: 99, Self.fatal),
            .watchdogFired(.sttTimeout),
        ] {
            expectInert(input, in: machine)
        }
    }

    /// While transcribing: the mic is shut, so everything that comes off it is a message from a
    /// take that is over. `.audio` is the sharp one — folding it in would move the sample clock,
    /// which is the machine's only source of time and the thing every replayed transcript is
    /// aligned to.
    @Test func everythingFromAClosedMicrophoneIsInertWhileTranscribing() {
        let machine = Self.transcribing()
        #expect(machine.phase == .transcribing(Self.streamingTurn))
        for input in [
            TurnMachine.Input.stopTurn,
            .captureFailed(Fixture.micDenied),
            .audio(Audio.chunk(seconds: 1, peak: 0.9)),
            .sttFinished(turn: 99, Self.stale),
            .sttPartial(turn: 99, Self.stale),
            .sttFailed(turn: 99, Fixture.sttUnauthorized),
            .sttFailed(turn: 99, Self.fatal),
            .watchdogFired(.maxTake),
        ] {
            expectInert(input, in: machine)
        }
    }

    @Test(arguments: [TurnMachine.Input.stopTurn, .watchdogFired(.maxTake)])
    func aFailureBeforeTheStopFailsTheTurnAtTheStop(_ stop: TurnMachine.Input) {
        var machine = Self.capturing()

        #expect(machine.handle(.sttFailed(turn: 1, Fixture.sttUnauthorized), policy: SessionPolicy()) == [])
        #expect(machine.phase == .capturing(Self.streamingTurn))
        #expect(
            machine.handle(stop, policy: SessionPolicy()) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .cancelSTT(turn: 1),
                .emit(.turnFailed(turn: 1, failure: Fixture.sttUnauthorized, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    @Test func aFailureAfterTheStopFailsTheTurnAtOnce() {
        var machine = Self.transcribing()
        #expect(machine.phase == .transcribing(Self.streamingTurn))

        #expect(
            machine.handle(.sttFailed(turn: 1, Fixture.sttUnauthorized), policy: SessionPolicy()) == [
                .cancelWatchdog(.sttTimeout),
                .emit(.turnFailed(turn: 1, failure: Fixture.sttUnauthorized, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    @Test func aSilentTakeDiscardsItsEarlyFailure() {
        var machine = TurnMachine()
        let policy = SessionPolicy()
        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.000_01)), policy: policy)
        _ = machine.handle(.sttFailed(turn: 1, Fixture.sttUnauthorized), policy: policy)

        let emitted = emissions(of: machine.handle(.stopTurn, policy: policy))

        #expect(emitted.compactMap(milestone) == ["cancelled(1)"])
        #expect(machine.phase == .idle)
    }

    @Test func cancellingWinsOverAnEarlyFailure() {
        var machine = Self.capturing()
        _ = machine.handle(.sttFailed(turn: 1, Fixture.sttUnauthorized), policy: SessionPolicy())

        let emitted = emissions(of: machine.handle(.cancelTurn(reason: .user), policy: SessionPolicy()))

        #expect(emitted == [.turnCancelled(turn: 1, reason: .user, verdict: nil), .sessionState(.idle)])
        #expect(machine.phase == .idle)
    }

    @Test func anEarlyFailureDoesNotSurviveIntoTheTurnThatSupersedesIt() {
        var machine = Self.capturing()
        let policy = SessionPolicy()
        _ = machine.handle(.sttFailed(turn: 1, Fixture.sttUnauthorized), policy: policy)
        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)

        let stopped = machine.handle(.stopTurn, policy: policy)

        #expect(stopped.contains(.finalizeStreamingSTT(turn: 2)))
        #expect(emissions(of: stopped) == [.sessionState(.transcribing)])
        let finished = machine.handle(.sttFinished(turn: 2, Self.stale), policy: policy)
        #expect(emissions(of: finished).compactMap(milestone) == ["completed(2)"])
    }

    @Test func aFatalFailureWhileCapturingEndsTheTurnWithoutWaitingForTheStop() {
        var machine = Self.capturing()

        #expect(
            machine.handle(.sttFailed(turn: 1, Self.fatal), policy: SessionPolicy()) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .emit(.turnFailed(turn: 1, failure: Self.fatal, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    // MARK: - Supersede inside supersede

    /// Three takes in a row, each one starting before the last had finished. Every turn gets its own
    /// `turn.started` and its own terminal, in that order and interleaved with nobody else's — which
    /// is the whole of what a consumer tracking live turns needs, and the property a swap-not-drain
    /// design is most likely to get wrong under repetition.
    @Test func supersedingRepeatedlyGivesEveryTurnItsOwnStartAndTerminal() {
        var machine = TurnMachine()
        let policy = SessionPolicy()
        var emitted: [EngineEvent] = []

        for _ in 1...3 {
            emitted += emissions(
                of: machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy))
            emitted += emissions(of: machine.handle(.audio(Audio.chunk(seconds: 1, peak: 0.5)), policy: policy))
        }
        emitted += emissions(of: machine.handle(.stopTurn, policy: policy))
        emitted += emissions(of: machine.handle(.sttFinished(turn: 3, Self.stale), policy: policy))

        #expect(
            emitted.compactMap(milestone) == [
                "started(1)", "cancelled(1)", "started(2)", "cancelled(2)", "started(3)", "completed(3)",
            ]
        )
        #expect(machine.phase == .idle)
    }

    // MARK: - Metering

    /// The throttle is a `<` against the interval, so the sample that *completes* an interval
    /// reports rather than the one after it. One sample short is silent; the sample that closes the
    /// gap is not.
    @Test func theLevelThrottleReportsOnTheSampleThatCompletesTheInterval() {
        var machine = TurnMachine()
        let policy = SessionPolicy()  // levelEventInterval = 0.2 s = 3 200 samples at 16 kHz
        _ = machine.handle(.startTurn(origin: .human, transcribe: false, sttStreaming: false), policy: policy)

        // The first chunk of a turn always reports, and sets the mark the rest are measured from.
        #expect(
            machine.handle(.audio(Self.tick(1)), policy: policy) == [
                .emit(.audioLevel(rms: 0.5, peak: 0.5, source: .capture))
            ])

        #expect(machine.handle(.audio(Self.tick(3_199)), policy: policy) == [])
        #expect(
            machine.handle(.audio(Self.tick(1)), policy: policy) == [
                .emit(.audioLevel(rms: 0.5, peak: 0.5, source: .capture))
            ])
    }

    // MARK: - Helpers

    private static let stale = STTResult(text: "stale", state: .final)

    private static let fatal = EngineFailure(
        module: .stt, kind: .fatal, code: "decoder-dead", message: "the decoder cannot be rebuilt")

    private static let streamingTurn = Fixture.turn(id: 1, samples: 32_000, peak: 0.5, sttStreaming: true)

    /// Every input the machine knows except the one that starts a turn.
    private static let everyInputExceptStart: [TurnMachine.Input] = [
        .stopTurn,
        .cancelTurn(reason: .user),
        .cancelTurn(reason: .superseded),
        .cancelTurn(reason: .policy),
        .captureFailed(Fixture.micDenied),
        .audio(Audio.chunk(seconds: 1, peak: 0.9)),
        .sttPartial(turn: 1, stale),
        .sttFinished(turn: 1, stale),
        .sttFailed(turn: 1, Fixture.sttUnauthorized),
        .watchdogFired(.maxTake),
        .watchdogFired(.sttTimeout),
    ]

    private static func tick(_ samples: Int) -> ChunkStats {
        ChunkStats(sampleCount: samples, rms: 0.5, peak: 0.5)
    }

    private static func capturing() -> TurnMachine {
        var machine = TurnMachine()
        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: SessionPolicy())
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: SessionPolicy())
        return machine
    }

    private static func transcribing() -> TurnMachine {
        var machine = capturing()
        _ = machine.handle(.stopTurn, policy: SessionPolicy())
        return machine
    }

    /// Asserts that an input changes nothing at all: no effects, and a machine equal to the one that
    /// received it — phase, sample clock, turn counter and level mark included.
    private func expectInert(
        _ input: TurnMachine.Input,
        in machine: TurnMachine,
        policy: SessionPolicy = SessionPolicy(),
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        var machine = machine
        let before = machine
        let effects = machine.handle(input, policy: policy)
        #expect(effects == [], "\(input) produced effects", sourceLocation: sourceLocation)
        #expect(machine == before, "\(input) moved the machine", sourceLocation: sourceLocation)
    }
}

/// The events a reduction asked to be emitted, in order.
private func emissions(of effects: [TurnMachine.Effect]) -> [EngineEvent] {
    effects.compactMap { effect in
        guard case .emit(let event) = effect else { return nil }
        return event
    }
}

/// A turn's lifecycle event, flattened to `"<milestone>(<turn>)"`.
private func milestone(_ event: EngineEvent) -> String? {
    switch event {
    case .turnStarted(let turn, _): return "started(\(turn.rawValue))"
    case .turnCompleted(let turn, _, _): return "completed(\(turn.rawValue))"
    case .turnFailed(let turn, _, _): return "failed(\(turn.rawValue))"
    case .turnCancelled(let turn, _, _): return "cancelled(\(turn.rawValue))"
    default: return nil
    }
}
