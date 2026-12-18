import Foundation
import Testing

@testable import VikyEngineCore

/// The machine is where a turn's whole behavior lives, and it is pure — so it is testable the way
/// nothing downstream of a microphone ever is: scripted inputs, exact effect arrays, exact phases.
/// These tests assert both halves of every step. Effects alone would let a phase bug slip through
/// (the session would keep working while the machine quietly thought a turn was still open), and
/// phases alone would let a missing watchdog cancel through.
@Suite struct TurnMachineTests {

    // MARK: - Happy paths

    /// The reference turn: two seconds of speech, an explicit stop, one batch result. Every test
    /// below is a deviation from this transcript.
    @Test func batchHappyPath() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        #expect(
            machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy) == [
                .startCapture,
                .startWatchdog(.maxTake, seconds: 300),
                .emit(.turnStarted(turn: 1, origin: .human)),
                .emit(.sessionState(.capturing)),
            ]
        )
        #expect(machine.phase == .capturing(Fixture.turn(id: 1, samples: 0, peak: 0)))

        for chunk in 1...4 {
            #expect(
                machine.handle(.audio(Audio.chunk(seconds: 0.5, peak: 0.5)), policy: policy) == [
                    .emit(.audioLevel(rms: 0.25, peak: 0.5, source: .capture))
                ]
            )
            #expect(machine.phase == .capturing(Fixture.turn(id: 1, samples: Int64(chunk) * 8_000, peak: 0.5)))
        }

        #expect(
            machine.handle(.stopTurn, policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .startWatchdog(.sttTimeout, seconds: 120),
                .emit(.sessionState(.transcribing)),
                .beginBatchSTT(turn: 1),
            ]
        )
        #expect(machine.phase == .transcribing(Fixture.turn(id: 1, samples: 32_000, peak: 0.5)))

        let transcript = STTResult(text: "hello world", state: .final, language: "en")
        #expect(
            machine.handle(.sttFinished(turn: 1, transcript), policy: policy) == [
                .cancelWatchdog(.sttTimeout),
                .emit(.turnCompleted(turn: 1, transcript: transcript, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    /// The capability branch: a streaming engine is opened at `turn.start` and closed at the stop,
    /// instead of being handed a finished buffer. The gate and the watchdogs are unchanged — only
    /// the two STT effects differ, which is exactly how much a capability descriptor should change.
    @Test func streamingHappyPath() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        #expect(
            machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy) == [
                .startCapture,
                .startWatchdog(.maxTake, seconds: 300),
                .emit(.turnStarted(turn: 1, origin: .human)),
                .emit(.sessionState(.capturing)),
                .beginStreamingSTT(turn: 1),
            ]
        )
        #expect(machine.phase == .capturing(Fixture.turn(id: 1, samples: 0, peak: 0, sttStreaming: true)))

        #expect(
            machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy) == [
                .emit(.audioLevel(rms: 0.25, peak: 0.5, source: .capture))
            ]
        )

        // A partial for the live turn is forwarded verbatim; the phase does not move.
        let partial = STTResult(text: "hello", state: .preview, language: "en")
        #expect(
            machine.handle(.sttPartial(turn: 1, partial), policy: policy)
                == [.emit(.sttPartial(turn: 1, text: "hello", state: .preview, language: "en"))]
        )
        #expect(machine.phase == .capturing(Fixture.turn(id: 1, samples: 32_000, peak: 0.5, sttStreaming: true)))

        #expect(
            machine.handle(.stopTurn, policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .startWatchdog(.sttTimeout, seconds: 120),
                .emit(.sessionState(.transcribing)),
                .finalizeStreamingSTT(turn: 1),
            ]
        )
        #expect(machine.phase == .transcribing(Fixture.turn(id: 1, samples: 32_000, peak: 0.5, sttStreaming: true)))

        let transcript = STTResult(text: "hello world", state: .final, language: "en")
        #expect(
            machine.handle(.sttFinished(turn: 1, transcript), policy: policy) == [
                .cancelWatchdog(.sttTimeout),
                .emit(.turnCompleted(turn: 1, transcript: transcript, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    /// A streaming adapter is allowed to end its own result stream — a realtime engine running
    /// server-side VAD decides the utterance is over without being told. The final then arrives
    /// while the machine is still capturing. Dropping it would leave the turn waiting in
    /// `transcribing` on a stream that is already closed, which never ends at all when the consumer
    /// disables the STT timeout (Viky Voice does exactly that for local providers). It is parked and
    /// replayed at the stop instead, in place of `finalizeStreamingSTT`.
    @Test func aStreamingFinalThatArrivesWhileCapturingCompletesTheTurnAtTheStop() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)

        let transcript = STTResult(text: "server vad said stop", state: .final, language: "en")
        // Parked, not acted on: the mic is still open, so the take gate has not run yet.
        #expect(machine.handle(.sttFinished(turn: 1, transcript), policy: policy) == [])
        #expect(machine.phase == .capturing(Fixture.turn(id: 1, samples: 32_000, peak: 0.5, sttStreaming: true)))

        #expect(
            machine.handle(.stopTurn, policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .cancelSTT(turn: 1),
                .emit(.turnCompleted(turn: 1, transcript: transcript, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    /// The gate still rules. A take the gate rejects is discarded with its parked final, exactly as
    /// it would be without one — a buffered transcript must not smuggle a too-quiet take past the
    /// policy that exists to drop it.
    @Test func aGateFailureDiscardsTheParkedStreamingFinal() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.000_01)), policy: policy)
        _ = machine.handle(
            .sttFinished(turn: 1, STTResult(text: "hallucinated", state: .final)), policy: policy)

        let effects = machine.handle(.stopTurn, policy: policy)
        #expect(
            effects == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .cancelSTT(turn: 1),
                .emit(
                    .turnCancelled(
                        turn: 1, reason: .policy,
                        verdict: .tooQuiet(
                            peakDBFS: TurnMachine.linearToDBFS(0.000_01), floorDBFS: -45))),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    /// The parked final belongs to its take. A new turn started over the top of it must not inherit
    /// the previous take's transcript.
    @Test func aParkedStreamingFinalDoesNotSurviveIntoTheNextTurn() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)
        _ = machine.handle(
            .sttFinished(turn: 1, STTResult(text: "first take", state: .final)), policy: policy)

        // Supersede: turn 1 is cancelled and turn 2 starts in the same reduction.
        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)

        #expect(
            machine.handle(.stopTurn, policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .startWatchdog(.sttTimeout, seconds: 120),
                .emit(.sessionState(.transcribing)),
                .finalizeStreamingSTT(turn: 2),
            ]
        )
        #expect(
            machine.phase
                == .transcribing(
                    Fixture.turn(
                        id: 2, startedAtSample: 32_000, samples: 32_000, peak: 0.5, sttStreaming: true)))
    }

    /// A final aimed at a turn that is not the live one is still inert while capturing — the parking
    /// branch is turn-guarded like every other late result.
    @Test func aStreamingFinalForAnotherTurnIsNotParked() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)
        let before = machine
        #expect(
            machine.handle(.sttFinished(turn: 99, STTResult(text: "stale", state: .final)), policy: policy) == [])
        #expect(machine == before)
    }

    // MARK: - The take gate

    /// Two seconds of room tone. Below the floor the take is dropped rather than transcribed —
    /// Viky's production receipt: Whisper hallucinates "Thank you." on near-silent audio.
    @Test func silenceGateCancelsTheTake() {
        var machine = TurnMachine()
        let policy = SessionPolicy()
        var everyEffect: [TurnMachine.Effect] = []

        everyEffect += machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        everyEffect += machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.001)), policy: policy)
        #expect(machine.phase == .capturing(Fixture.turn(id: 1, samples: 32_000, peak: 0.001)))

        let stop = machine.handle(.stopTurn, policy: policy)
        #expect(
            stop == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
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

        everyEffect += stop
        let reachedSTT = everyEffect.contains(where: \.touchesSTT)
        #expect(!reachedSTT, "a gated take must never reach an STT engine")
    }

    /// A hotkey misfire: loud enough, far too short.
    @Test func tooShortTakeIsCancelled() {
        var machine = TurnMachine()
        let policy = SessionPolicy()
        var everyEffect: [TurnMachine.Effect] = []

        everyEffect += machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        everyEffect += machine.handle(.audio(Audio.chunk(seconds: 0.1, peak: 0.5)), policy: policy)
        #expect(machine.phase == .capturing(Fixture.turn(id: 1, samples: 1_600, peak: 0.5)))

        let stop = machine.handle(.stopTurn, policy: policy)
        #expect(
            stop == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .emit(
                    .turnCancelled(
                        turn: 1,
                        reason: .policy,
                        verdict: .tooShort(seconds: 0.1, minimum: 0.3)
                    )
                ),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)

        everyEffect += stop
        let reachedSTT = everyEffect.contains(where: \.touchesSTT)
        #expect(!reachedSTT, "a gated take must never reach an STT engine")
    }

    // MARK: - Failure paths

    /// The mic never opened. The turn ends on its own terminal event immediately — no capture to
    /// wait for, no gate to consult, and the watchdog armed at `turn.start` is disarmed.
    @Test func captureFailureEndsTheTurnImmediately() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        #expect(
            machine.handle(.captureFailed(Fixture.micDenied), policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .emit(.turnFailed(turn: 1, failure: Fixture.micDenied, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    /// Same failure on a streaming turn: the engine opened at `turn.start` has to be torn down too.
    @Test func captureFailureCancelsAnOpenStreamingEngine() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        #expect(
            machine.handle(.captureFailed(Fixture.micDenied), policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .cancelSTT(turn: 1),
                .emit(.turnFailed(turn: 1, failure: Fixture.micDenied, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    /// An STT engine that failed (bad key, dead model) fails the turn, not the session — the
    /// failure travels as the turn's terminal event with its own recoverable kind intact.
    @Test func sttFailureEndsTheTurn() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)
        _ = machine.handle(.stopTurn, policy: policy)

        #expect(
            machine.handle(.sttFailed(turn: 1, Fixture.sttUnauthorized), policy: policy) == [
                .cancelWatchdog(.sttTimeout),
                .emit(.turnFailed(turn: 1, failure: Fixture.sttUnauthorized, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    // MARK: - Watchdogs

    /// A take that runs past the ceiling stops exactly as a stop command would — including the
    /// gate, so a max-length take of silence is still dropped rather than transcribed.
    @Test func maxTakeWatchdogStopsTheTurn() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)

        #expect(
            machine.handle(.watchdogFired(.maxTake), policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .startWatchdog(.sttTimeout, seconds: 120),
                .emit(.sessionState(.transcribing)),
                .beginBatchSTT(turn: 1),
            ]
        )
        #expect(machine.phase == .transcribing(Fixture.turn(id: 1, samples: 32_000, peak: 0.5)))
    }

    /// A limit that can be hit must be visible: the failure names the limit, the value that hit it,
    /// and the ask. The message text is pinned byte-for-byte — a silently reworded limit failure is
    /// the thing this test exists to prevent.
    @Test func sttTimeoutFailsTheTurnWithANamedLimit() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)
        _ = machine.handle(.stopTurn, policy: policy)

        let expected = EngineFailure(
            module: .stt,
            kind: .recoverable,
            code: "stt-timeout",
            message: "STT exceeded sttTimeoutSeconds=120.0s; raise SessionPolicy.sttTimeoutSeconds "
                + "or use a faster model"
        )
        let effects = machine.handle(.watchdogFired(.sttTimeout), policy: policy)
        #expect(
            effects == [
                .cancelSTT(turn: 1),
                .emit(.turnFailed(turn: 1, failure: expected, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)

        // Read the limit back off the wire-facing event rather than off the expectation above.
        guard case .emit(.turnFailed(_, let failure, _)) = effects[1] else {
            Issue.record("expected a turn.failed effect, got \(effects[1])")
            return
        }
        #expect(failure.code == "stt-timeout")
        #expect(failure.message.contains("sttTimeoutSeconds=120"))
    }

    /// A long take gets a watchdog sized to its length, and the failure names both the effective
    /// limit and what it was scaled from.
    @Test func theSTTWatchdogScalesWithTheTakesDuration() {
        var machine = TurnMachine()
        var policy = SessionPolicy()
        policy.maxTakeSeconds = 0
        policy.sttTimeoutSeconds = 330
        policy.sttTimeoutAudioSpanSeconds = 300

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 3_000, peak: 0.5)), policy: policy)
        #expect(
            machine.handle(.stopTurn, policy: policy) == [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .startWatchdog(.sttTimeout, seconds: 3_300),
                .emit(.sessionState(.transcribing)),
                .beginBatchSTT(turn: 1),
            ]
        )

        let effects = machine.handle(.watchdogFired(.sttTimeout), policy: policy)
        guard case .emit(.turnFailed(_, let failure, _)) = effects[1] else {
            Issue.record("expected a turn.failed effect, got \(effects[1])")
            return
        }
        #expect(failure.code == "stt-timeout")
        #expect(
            failure.message
                == "STT exceeded 3300.0s (sttTimeoutSeconds=330.0 per 300.0 s of audio); "
                + "raise SessionPolicy.sttTimeoutSeconds or use a faster model")
    }

    /// Scaling never shrinks the base: a take shorter than one span still gets the whole base.
    @Test func aShortTakeKeepsTheBaseWatchdog() {
        var machine = TurnMachine()
        var policy = SessionPolicy()
        policy.sttTimeoutSeconds = 330
        policy.sttTimeoutAudioSpanSeconds = 300

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 1, peak: 0.5)), policy: policy)
        #expect(machine.handle(.stopTurn, policy: policy).contains(.startWatchdog(.sttTimeout, seconds: 330)))
    }

    // MARK: - Cancellation

    /// An explicit cancel from either phase ends the turn on its own terminal event. This is the
    /// path `EngineSession.shutdown()` drives, which is why the turn-cancelled event has to be
    /// there and not merely an idle state.
    @Test func cancelEndsTheTurnFromEitherPhase() {
        var capturing = TurnMachine()
        let policy = SessionPolicy()

        _ = capturing.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = capturing.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)
        #expect(
            capturing.handle(.cancelTurn(reason: .user), policy: policy) == [
                .stopCapture,
                .cancelSTT(turn: 1),
                .cancelWatchdog(.maxTake),
                .emit(.turnCancelled(turn: 1, reason: .user, verdict: nil)),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(capturing.phase == .idle)

        var transcribing = TurnMachine()
        _ = transcribing.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = transcribing.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)
        _ = transcribing.handle(.stopTurn, policy: policy)
        #expect(
            transcribing.handle(.cancelTurn(reason: .user), policy: policy) == [
                .cancelSTT(turn: 1),
                .cancelWatchdog(.sttTimeout),
                .emit(.turnCancelled(turn: 1, reason: .user, verdict: nil)),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(transcribing.phase == .idle)
    }

    /// Swap, don't drain. A second `turn.start` cancels the running turn and opens the next one in
    /// a single reduction, and the abandoned turn's late result reduces to nothing — in either
    /// phase the machine happens to be in when it arrives.
    @Test func startTurnWhileTranscribingSupersedes() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)
        _ = machine.handle(.stopTurn, policy: policy)

        // A new take while STT is still running supersedes it outright.
        #expect(
            machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy) == [
                .cancelSTT(turn: 1),
                .cancelWatchdog(.sttTimeout),
                .emit(.turnCancelled(turn: 1, reason: .superseded, verdict: nil)),
                .emit(.sessionState(.idle)),
                .startCapture,
                .startWatchdog(.maxTake, seconds: 300),
                .emit(.turnStarted(turn: 2, origin: .human)),
                .emit(.sessionState(.capturing)),
            ]
        )
        let turnTwo = Fixture.turn(id: 2, origin: .human, startedAtSample: 32_000, samples: 0, peak: 0)
        #expect(machine.phase == .capturing(turnTwo))

        // Turn 1's late result is unreachable by turn guard.
        let stale = STTResult(text: "late", state: .final)
        #expect(machine.handle(.sttFinished(turn: 1, stale), policy: policy) == [])
        #expect(machine.phase == .capturing(turnTwo))
    }

    @Test func supersededTurnIgnoresItsLateResult() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: true), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.5)), policy: policy)

        #expect(
            machine.handle(.startTurn(origin: .api, transcribe: true, sttStreaming: false), policy: policy) == [
                .stopCapture,
                .cancelSTT(turn: 1),
                .cancelWatchdog(.maxTake),
                .emit(.turnCancelled(turn: 1, reason: .superseded, verdict: nil)),
                .emit(.sessionState(.idle)),
                .startCapture,
                .startWatchdog(.maxTake, seconds: 300),
                .emit(.turnStarted(turn: 2, origin: .api)),
                .emit(.sessionState(.capturing)),
            ]
        )
        // The sample clock carries across turns, so turn 2 starts where turn 1 left off.
        let turnTwo = Fixture.turn(id: 2, origin: .api, startedAtSample: 32_000, samples: 0, peak: 0)
        #expect(machine.phase == .capturing(turnTwo))

        let stale = STTResult(text: "superseded", state: .final)
        #expect(machine.handle(.sttFinished(turn: 1, stale), policy: policy) == [])
        #expect(machine.phase == .capturing(turnTwo))

        _ = machine.handle(.audio(Audio.chunk(seconds: 1, peak: 0.5)), policy: policy)
        _ = machine.handle(.stopTurn, policy: policy)
        #expect(
            machine.phase
                == .transcribing(Fixture.turn(id: 2, origin: .api, startedAtSample: 32_000, samples: 16_000, peak: 0.5))
        )

        // The same stale result now arrives while turn 2 is transcribing: the turn guard eats it.
        #expect(machine.handle(.sttFinished(turn: 1, stale), policy: policy) == [])
        #expect(machine.handle(.sttPartial(turn: 1, stale), policy: policy) == [])
        #expect(
            machine.phase
                == .transcribing(Fixture.turn(id: 2, origin: .api, startedAtSample: 32_000, samples: 16_000, peak: 0.5))
        )

        let transcript = STTResult(text: "second turn", state: .final)
        #expect(
            machine.handle(.sttFinished(turn: 2, transcript), policy: policy) == [
                .cancelWatchdog(.sttTimeout),
                .emit(.turnCompleted(turn: 2, transcript: transcript, timing: TurnTiming())),
                .emit(.sessionState(.idle)),
            ]
        )
        #expect(machine.phase == .idle)
    }

    // MARK: - Metering

    /// Level events are throttled on the sample clock, never on wall time — that is what keeps a
    /// meter's cadence replayable. The first chunk of a turn always reports, so a meter lights up
    /// immediately instead of one interval late.
    @Test func levelEventsAreThrottledOnTheSampleClock() {
        var machine = TurnMachine()
        let policy = SessionPolicy()  // levelEventInterval = 0.2 s
        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)

        // 0.05 s per chunk: one report, three silences, then the interval comes round again.
        var reporting: [Int] = []
        for chunk in 1...8 {
            let effects = machine.handle(.audio(Audio.chunk(seconds: 0.05, peak: 0.5)), policy: policy)
            if !effects.isEmpty {
                #expect(effects == [.emit(.audioLevel(rms: 0.25, peak: 0.5, source: .capture))])
                reporting.append(chunk)
            }
        }
        #expect(reporting == [1, 5])

        // The throttle is per turn, not per session: the next turn's first chunk reports at once.
        _ = machine.handle(.cancelTurn(reason: .user), policy: policy)
        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        #expect(
            machine.handle(.audio(Audio.chunk(seconds: 0.05, peak: 0.5)), policy: policy) == [
                .emit(.audioLevel(rms: 0.25, peak: 0.5, source: .capture))
            ]
        )
    }

    // MARK: - Replay determinism

    /// One script through the whole vocabulary: a superseded streaming turn, its late results, a
    /// gated take, and inputs arriving in phases that have no rule for them.
    private static let replayScript: [TurnMachine.Input] = [
        .startTurn(origin: .human, transcribe: true, sttStreaming: true),
        .audio(Audio.chunk(seconds: 0.5, peak: 0.4)),
        .audio(Audio.chunk(seconds: 0.5, peak: 0.6)),
        .sttPartial(turn: 1, STTResult(text: "hel", state: .preview)),
        .startTurn(origin: .api, transcribe: true, sttStreaming: false),
        .audio(Audio.chunk(seconds: 1, peak: 0.7)),
        .sttFinished(turn: 1, STTResult(text: "superseded", state: .final)),
        .stopTurn,
        .sttFinished(turn: 1, STTResult(text: "superseded", state: .final)),
        .sttFinished(turn: 2, STTResult(text: "hello", state: .final)),
        .watchdogFired(.sttTimeout),
        .startTurn(origin: .human, transcribe: true, sttStreaming: false),
        .audio(Audio.chunk(seconds: 0.1, peak: 0.5)),
        .stopTurn,
        .cancelTurn(reason: .user),
    ]

    /// The replay criterion: two fresh machines fed the same script produce the same transcript of
    /// `(effects, phase)` steps. Nothing in the machine may consult a clock, a random source, or
    /// anything else that would make a second run differ.
    @Test func identicalScriptsReplayIdentically() {
        let first = TurnMachine.transcript(of: Self.replayScript)
        let second = TurnMachine.transcript(of: Self.replayScript)

        #expect(first == second)
        #expect(first.count == Self.replayScript.count)
        #expect(first.last?.phase == .idle)

        // A transcript of nothing would compare equal to itself, so pin what the script achieved.
        let emitted = first.flatMap(\.effects).compactMap { effect -> EngineEvent? in
            guard case .emit(let event) = effect else { return nil }
            return event
        }
        #expect(emitted.contains(.turnCancelled(turn: 1, reason: .superseded, verdict: nil)))
        #expect(
            emitted.contains(
                .turnCompleted(turn: 2, transcript: STTResult(text: "hello", state: .final), timing: TurnTiming())
            )
        )
        #expect(
            emitted.contains {
                if case .turnCancelled(let t, let r, _) = $0 { t == 3 && r == .policy } else { false }
            }
        )
    }

    // MARK: - Policy verdicts (Phase 3.1)

    /// A take below the silence floor reports the measured peak (clamped to a finite dBFS) and the
    /// configured floor it was measured against — the receipt a consumer needs to tune the gate.
    @Test func aTooQuietTakeReportsItsMeasuredPeakAgainstTheFloor() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 2, peak: 0.001)), policy: policy)
        let stop = machine.handle(.stopTurn, policy: policy)

        let verdict = stop.compactMap { effect -> PolicyVerdict? in
            if case .emit(.turnCancelled(_, .policy, let verdict)) = effect { return verdict }
            return nil
        }.first
        #expect(
            verdict == .tooQuiet(peakDBFS: TurnMachine.linearToDBFS(0.001), floorDBFS: Double(policy.silenceFloorDBFS)))
    }

    /// When a take misses both gates, `.tooShort` wins — the more actionable receipt for a turn that
    /// was simply too brief, rather than one that was also quiet.
    @Test func whenBothGatesFailTheTooShortVerdictWins() {
        var machine = TurnMachine()
        let policy = SessionPolicy()

        _ = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        _ = machine.handle(.audio(Audio.chunk(seconds: 0.1, peak: 0.001)), policy: policy)
        let stop = machine.handle(.stopTurn, policy: policy)

        let verdict = stop.compactMap { effect -> PolicyVerdict? in
            if case .emit(.turnCancelled(_, .policy, let verdict)) = effect { return verdict }
            return nil
        }.first
        #expect(verdict == .tooShort(seconds: 0.1, minimum: 0.3))
    }

    /// `maxTakeSeconds = 0` means no ceiling: the take is not started under a `maxTake` watchdog, and
    /// a 400-second take stays capturing instead of being cut. The gate still applies on stop.
    @Test func aZeroMaxTakeCapRunsAnUnboundedTakeWithNoWatchdog() {
        var machine = TurnMachine()
        var policy = SessionPolicy()
        policy.maxTakeSeconds = 0
        let chunk = Audio.chunk(seconds: 400, peak: 0.5)

        let start = machine.handle(.startTurn(origin: .human, transcribe: true, sttStreaming: false), policy: policy)
        #expect(!start.contains { if case .startWatchdog(.maxTake, _) = $0 { true } else { false } })

        _ = machine.handle(.audio(chunk), policy: policy)
        #expect(machine.phase == .capturing(Fixture.turn(id: 1, samples: 400 * 16_000, peak: 0.5)))

        let stop = machine.handle(.stopTurn, policy: policy)
        #expect(stop.contains(.beginBatchSTT(turn: 1)))
    }
}
