import Foundation
import Testing

@testable import VikyEngineCore

/// The orderings `EngineSessionTests` does not reach: two commands in flight at once.
///
/// Every test in that file drives the session one command at a time, so the session is always
/// between reductions when the next one arrives. Real consumers are not that polite — a hotkey
/// pressed twice while the capture graph is still coming up, a `speak` re-issued under a request id
/// that is still winding down — and both of those land *inside* a suspension the session takes for
/// granted. These tests put them there deliberately.
///
/// Same two rules as the rest of the suite: subscribe before the first command, and sequence on the
/// engine's own events. Where a window has to be held open it is held by a module that takes a
/// moment to answer — which is what real ones do — never by a sleep in the test.
@Suite struct EngineSessionInterleavingTests {

    // MARK: - Speech

    /// Re-issuing a live request id supersedes the run under it. The replaced run is still winding
    /// down when the replacement is installed, and its completion must not take the replacement's
    /// place in the table — the table entry is what carries the right to emit `speech.ended`, so a
    /// stolen entry ends a request that had only just started and leaves the live one unendable.
    ///
    /// The two runs are told apart by outcome rather than by identity: the first holds its stream
    /// open until cancelled, the second finishes on its own. `.finished` at the end can therefore
    /// only have come from the second run's own completion.
    @Test(.timeLimit(.minutes(1)))
    func interruptCancelsTheActiveRunAndStartsTheReplacement() async {
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: ScriptedTTS(), audioOutput: NullAudioOutput())
        )
        let events = await session.events()

        await session.send(.speak(text: ScriptedTTS.holds, voice: nil, request: "r1"))
        var received: [EngineEvent] = []
        var secondSent = false
        for await event in events {
            received.append(event)
            if case .speechStarted(let request, _) = event, request == "r1", !secondSent {
                secondSent = true
                await session.send(.speak(text: "finish", voice: nil, request: "r2", mode: .interrupt))
            }
            if received.filter({ if case .speechEnded = $0 { true } else { false } }).count == 2 { break }
        }

        #expect(
            received.compactMap(speechNorm) == [
                .started(request: "r1", voice: nil),
                .ended(request: "r1", reason: .cancelled),
                .started(request: "r2", voice: nil),
                .ended(request: "r2", reason: .finished),
            ]
        )
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func interruptCancelsAnAdapterThatIgnoresTaskCancellation() async {
        let tts = CancelOnlyTTS()
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: tts, audioOutput: NullAudioOutput())
        )
        let events = await session.events()
        await session.send(.speak(text: "hold", voice: nil, request: "r1"))
        for await event in events {
            guard case .speechStarted = event else { continue }
            await session.send(.speak(text: "next", voice: nil, request: "r2", mode: .interrupt))
            await session.send(.cancelSpeech(request: "r2"))
            break
        }
        var ended: Set<TTSRequestID> = []
        for await event in events {
            if case .speechEnded(let request, _, _, _) = event { ended.insert(request) }
            if ended == ["r1", "r2"] { break }
        }
        #expect(tts.cancelledIDs().contains("r1"))
        #expect(ended == ["r1", "r2"])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func twoConcurrentInterruptsLeaveExactlyOneLiveReplacement() async {
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: ScriptedTTS(), audioOutput: NullAudioOutput())
        )
        let events = await session.events()
        await session.send(.speak(text: ScriptedTTS.holds, voice: nil, request: "r0"))

        // Both transitions now suspend while cancelling the same displaced run. The stale one must
        // terminate its request instead of reopening output after the newer transition begins.
        let first = Task {
            await session.send(.speak(text: ScriptedTTS.holds, voice: nil, request: "r1", mode: .interrupt))
        }
        let second = Task {
            await session.send(.speak(text: ScriptedTTS.holds, voice: nil, request: "r2", mode: .interrupt))
        }
        let operations = Task {
            await first.value
            await second.value
            await session.send(.cancelSpeech(request: "r1"))
            await session.send(.cancelSpeech(request: "r2"))
        }

        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            let terminals = received.filter {
                if case .speechEnded(let request, _, _, _) = $0 { return request == "r1" || request == "r2" }
                return false
            }
            if terminals.count == 2 { break }
        }
        await operations.value
        let started = received.filter {
            if case .speechStarted(let request, _) = $0 { return request == "r1" || request == "r2" }
            return false
        }
        let terminals = received.filter {
            if case .speechEnded(let request, _, _, _) = $0 { return request == "r1" || request == "r2" }
            return false
        }
        #expect(started.count == 1)
        #expect(terminals.count == 2)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func interruptRacingShutdownDoesNotReopenOutput() async {
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: ScriptedTTS(), audioOutput: NullAudioOutput())
        )
        let events = await session.events()
        await session.send(.speak(text: ScriptedTTS.holds, voice: nil, request: "r0"))

        let collector = Task { () -> [EngineEvent] in
            var received: [EngineEvent] = []
            for await event in events { received.append(event) }
            return received
        }
        let interrupt = Task {
            await session.send(.speak(text: ScriptedTTS.holds, voice: nil, request: "r1", mode: .interrupt))
        }
        let shutdown = Task { await session.shutdown() }
        await interrupt.value
        await shutdown.value

        let received = await collector.value
        guard
            let idleIndex = received.lastIndex(where: {
                if case .sessionState(.idle) = $0 { return true }
                return false
            })
        else {
            Issue.record("shutdown did not emit the terminal idle state")
            return
        }
        #expect(
            !received[(idleIndex + 1)...].contains {
                if case .speechStarted(let request, _) = $0 { return request == "r1" }
                return false
            })
    }

    @Test(.timeLimit(.minutes(1)))
    func reusingALiveRequestIDIsRefusedAndKeepsTheOriginalRun() async {
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: ScriptedTTS(), audioOutput: NullAudioOutput())
        )
        let events = await session.events()

        await session.send(.speak(text: ScriptedTTS.holds, voice: nil, request: "r1"))

        var received: [EngineEvent] = []
        var acted = false
        for await event in events {
            received.append(event)
            // The duplicate is refused; the live run is then cancelled to give it a terminal.
            if case .speechStarted = event, !acted {
                acted = true
                await session.send(.speak(text: "finish", voice: nil, request: "r1"))
                await session.send(.cancelSpeech(request: "r1"))
            }
            if received.filter({ if case .speechEnded = $0 { true } else { false } }).count == 1 { break }
        }

        #expect(
            received.compactMap(speechNorm) == [
                .started(request: "r1", voice: nil),
                .ended(request: "r1", reason: .cancelled),
            ]
        )
        #expect(
            received.contains {
                if case .engineError(let failure) = $0, failure.code == "speech-request-duplicate" { return true }
                return false
            }
        )
        await session.shutdown()
    }

    /// The same window, closed from the other side: the replacement must still be *cancellable*.
    /// A run whose table entry was taken by its predecessor is unreachable — `speak.cancel` cannot
    /// find it and neither can `shutdown()`, so it synthesizes on past the end of the session.
    @Test(.timeLimit(.minutes(1)))
    func reusingAFinishedRequestIDStartsANewRun() async {
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: ScriptedTTS(), audioOutput: NullAudioOutput())
        )
        let events = await session.events()

        // The id is free again once a run ends; reusing it starts a fresh run rather than being
        // refused. The first run finishes on its own, then the same id is spoken again.
        var received: [EngineEvent] = []
        var reused = false
        await session.send(.speak(text: "finish", voice: nil, request: "r1"))
        for await event in events {
            received.append(event)
            if received.filter({ if case .speechEnded = $0 { true } else { false } }).count == 1, !reused {
                reused = true
                await session.send(.speak(text: "finish", voice: nil, request: "r1"))
            }
            if received.filter({ if case .speechEnded = $0 { true } else { false } }).count == 2 { break }
        }

        #expect(
            received.compactMap(speechNorm) == [
                .started(request: "r1", voice: nil),
                .ended(request: "r1", reason: .finished),
                .started(request: "r1", voice: nil),
                .ended(request: "r1", reason: .finished),
            ]
        )
        await session.shutdown()
    }

    // MARK: - Turns

    @Test(.timeLimit(.minutes(1)))
    func staleMaxTakeWatchdogDoesNotKillReplacementTake() async {
        var policy = SessionPolicy()
        policy.maxTakeSeconds = 0.001
        let input = SlowStartAudioInput(startLatency: .milliseconds(100))
        let session = try! EngineSession(modules: EngineModules(audio: input), policy: policy)
        let sleepGate = WatchdogSleepGate()
        await session.setWatchdogSleep { _ in try await sleepGate.wait() }
        let events = await session.events()

        let first = Task {
            await session.send(.startTurn(origin: .human, transcribe: false))
        }
        await input.waitForStart(count: 1)
        await first.value
        await sleepGate.waitUntilEntered()

        let second = Task {
            await session.send(.startTurn(origin: .api, transcribe: false))
        }
        await input.waitForStart(count: 2)
        await sleepGate.release()
        await second.value

        var secondTerminal: String?
        for await event in events {
            if case .turnStarted(let turn, _) = event, turn == TurnID(rawValue: 2) {
                await session.pushAudio(Array(repeating: Float(0.5), count: 16_000))
            }
            if case .audioLevel = event {
                await session.send(.stopTurn)
            }
            switch event {
            case .turnCompleted(let turn, _, _) where turn == TurnID(rawValue: 2):
                secondTerminal = "completed"
            case .turnCancelled(let turn, _, _) where turn == TurnID(rawValue: 2):
                secondTerminal = "cancelled"
            default:
                break
            }
            if secondTerminal != nil { break }
        }

        #expect(secondTerminal == "completed")
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: EarlyEnding.allCases)
    func aTakeWhoseTranscriptionEndedEarlyFailsAtTheStopAndReleasesTheNextTake(_ ending: EarlyEnding) async throws {
        var policy = SessionPolicy()
        policy.sttTimeoutSeconds = 0
        policy.levelEventInterval = 0
        policy.retainTakeAudio = true
        let session = try EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: StreamingTakesSTT(firstTakeEnds: ending)),
            policy: policy)
        var events = await session.events().makeAsyncIterator()

        let first = await runStreamingTake(1, in: session, events: &events)

        #expect(first.compactMap(turnMilestone) == ["started(1)", "failed(1)"])
        #expect(first.compactMap(turnFailureCode) == [ending.expectedCode])
        #expect(await session.takeAudio(for: 1)?.count == 48_000)

        let second = await runStreamingTake(2, in: session, events: &events)

        #expect(second.compactMap(turnMilestone) == ["started(2)", "completed(2)"])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aBatchEngineThatCancelsItselfFailsTheTurn() async throws {
        var policy = SessionPolicy()
        policy.sttTimeoutSeconds = 0
        let session = try EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: SelfCancellingBatchSTT()), policy: policy)
        let events = await session.events()
        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Array(repeating: Float(0.5), count: 16_000))

        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            if case .audioLevel = event { await session.send(.stopTurn) }
            if endedTurn(event) == 1 { break }
        }

        #expect(received.compactMap(turnMilestone) == ["started(1)", "failed(1)"])
        #expect(received.compactMap(turnFailureCode) == ["stt-cancelled"])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFatalFailureFromASupersededTakeLeavesItsSuccessorRunning() async throws {
        let stt = StreamingTakesSTT()
        let input = SlowStopAudioInput { stt.fail(take: 1, with: deadDecoder) }
        var policy = SessionPolicy()
        policy.levelEventInterval = 0
        let session = try EngineSession(modules: EngineModules(audio: input, stt: stt), policy: policy)
        var events = await session.events().makeAsyncIterator()
        await session.send(.startTurn(origin: .human))
        while let event = await events.next() {
            if case .sttPartial = event { break }
        }

        let successor = await runStreamingTake(2, in: session, events: &events)

        #expect(successor.compactMap(turnMilestone) == ["cancelled(1)", "started(2)", "completed(2)"])
        #expect(successor.contains(.sessionState(.error)) == false)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aMaxTakeExpiryFromASupersededTakeLeavesItsSuccessorRunning() async throws {
        let gate = WatchdogSleepGate()
        let input = SlowStopAudioInput { await gate.release() }
        var policy = SessionPolicy()
        policy.levelEventInterval = 0
        policy.sttTimeoutSeconds = 0
        let session = try EngineSession(modules: EngineModules(audio: input, stt: StreamingTakesSTT()), policy: policy)
        await session.setWatchdogSleep { _ in try await gate.wait() }
        var events = await session.events().makeAsyncIterator()
        await session.send(.startTurn(origin: .human))
        await gate.waitUntilEntered()

        let successor = await runStreamingTake(2, in: session, events: &events)

        #expect(
            successor.compactMap(turnMilestone) == ["started(1)", "cancelled(1)", "started(2)", "completed(2)"])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFatalTranscriptionFailureWhileCapturingEndsTheTurnAndTheSession() async throws {
        let stt = StreamingTakesSTT()
        let input = SlowStopAudioInput()
        var policy = SessionPolicy()
        policy.retainTakeAudio = true
        let session = try EngineSession(modules: EngineModules(audio: input, stt: stt), policy: policy)
        let events = await session.events()
        let queuedStart = Task {
            await input.waitForStop()
            await session.send(.startTurn(origin: .api))
        }
        await session.send(.startTurn(origin: .human))

        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            if case .sttPartial = event {
                await session.pushAudio(Array(repeating: Float(0.5), count: 16_000))
            }
            if case .audioLevel = event { stt.fail(take: 1, with: deadDecoder) }
        }
        await queuedStart.value

        #expect(received.compactMap(turnMilestone) == ["started(1)", "failed(1)"])
        #expect(received.suffix(2) == [.engineError(failure: deadDecoder), .sessionState(.error)])
        #expect(await session.takeAudio(for: 1)?.count == 16_000)
        #expect(await input.starts == 1)
    }

    /// A second `turn.start` arriving while the first is still opening the input.
    ///
    /// `startCapture` is the first effect a start reduction runs and the only slow one, so the
    /// window between "the machine says turn 1 is capturing" and "the consumer has been told turn 1
    /// started" is exactly as wide as the microphone takes to open. A supersede that lands in there
    /// reduces against a machine that has already moved on, and its effects go out in front of the
    /// ones still running — so a consumer is told turn 1 was cancelled before it is told turn 1
    /// existed, and two capture graphs are opened for one live turn.
    @Test(.timeLimit(.minutes(1)))
    func aTurnStartedWhileTheInputIsStillOpeningStaysInOrder() async {
        let input = SlowStartAudioInput(startLatency: .milliseconds(100))
        let session = try! EngineSession(modules: EngineModules(audio: input, stt: NullSTT()))
        let events = await session.events()

        let first = Task { await session.send(.startTurn(origin: .human)) }
        // The second command is issued from inside the first's `AudioInput.start()`, which is the
        // window under test. Nothing here waits on a clock: the input says when it is in there.
        await input.waitForStart(count: 1)
        await session.send(.startTurn(origin: .api))
        await first.value

        await session.shutdown()

        var received: [EngineEvent] = []
        for await event in events { received.append(event) }

        #expect(
            received.compactMap(turnMilestone) == [
                "started(1)", "cancelled(1)", "started(2)", "cancelled(2)",
            ]
        )
        // One live capture graph, not two: the superseded turn's input was closed before the
        // replacement's was opened.
        let opened = await input.starts
        let closed = await input.stops
        #expect(opened == closed)
    }

    /// A turn queued behind one that kills the session.
    ///
    /// A fatal failure tears the session down from *inside* a reduction, so anything waiting behind
    /// that reduction is an instruction for a session that no longer exists. Carrying it out would
    /// open the microphone on a session whose streams have already finished — a recording nobody can
    /// hear, and one nothing left alive will ever close.
    @Test(.timeLimit(.minutes(1)))
    func aTurnQueuedBehindAFatalFailureNeverReopensTheInput() async {
        let fatal = EngineFailure(
            module: .audioInput,
            kind: .fatal,
            code: "graph-dead",
            message: "the capture graph cannot be rebuilt"
        )
        let input = SlowStartAudioInput(startLatency: .milliseconds(100), failingWith: fatal)
        let session = try! EngineSession(modules: EngineModules(audio: input, stt: NullSTT()))
        let events = await session.events()

        let first = Task { await session.send(.startTurn(origin: .human)) }
        await input.waitForStart(count: 1)
        await session.send(.startTurn(origin: .api))
        await first.value

        var received: [EngineEvent] = []
        for await event in events { received.append(event) }

        #expect(received.compactMap(turnMilestone) == ["started(1)", "failed(1)"])
        #expect(received.contains { if case .sessionState(.error) = $0 { true } else { false } })

        let opened = await input.starts
        #expect(opened == 1, "the queued turn must not reopen an input the session has torn down")
    }

    /// The same window with a cancel in it instead of a start. A `turn.cancel` that lands while the
    /// input is still opening must not end the turn before the turn has been announced.
    @Test(.timeLimit(.minutes(1)))
    func aTurnCancelledWhileTheInputIsStillOpeningStaysInOrder() async {
        let input = SlowStartAudioInput(startLatency: .milliseconds(100))
        let session = try! EngineSession(modules: EngineModules(audio: input, stt: NullSTT()))
        let events = await session.events()

        let first = Task { await session.send(.startTurn(origin: .human)) }
        await input.waitForStart(count: 1)
        await session.send(.cancelTurn(reason: .user))
        await first.value

        await session.shutdown()

        var received: [EngineEvent] = []
        for await event in events { received.append(event) }

        #expect(received.compactMap(turnMilestone) == ["started(1)", "cancelled(1)"])
    }

    /// A start racing a prior stop yields a live stream that produces chunks, and a stale stop does
    /// not kill the successor. Driven through ``NullAudioInput``: the prior `stop()` closes the
    /// first graph, the `start()` that follows opens the successor, and chunks pushed into the live
    /// (second) graph arrive — the "second graph never taps again" class, closed at the input.
    @Test func aStartAfterAStopYieldsALiveSuccessorStream() async {
        let input = NullAudioInput()

        // First graph, closed by a prior stop before any push reaches it.
        let first = try! await input.start()
        await input.stop()
        var firstChunks: [AudioChunk] = []
        for await chunk in first { firstChunks.append(chunk) }

        // A start racing the prior stop opens the successor; it must stay live and tap.
        let second = try! await input.start()
        _ = await input.push([0.5])
        _ = await input.push([0.5])
        _ = await input.push([0.5])
        await input.stop()
        var secondChunks: [AudioChunk] = []
        for await chunk in second { secondChunks.append(chunk) }

        #expect(firstChunks.isEmpty, "the prior graph was closed before any push")
        #expect(secondChunks.count == 3, "the successor graph stays live and taps")
    }

    /// The device list changes → ``AudioInput/deviceEvents()`` streams ``AudioDeviceEvent`` → the
    /// session forwards it as ``EngineEvent/inputDeviceEvent(_:)`` (one wire change). The stub's
    /// emission is delayed so the subscriber is registered first; the event must still arrive.
    @Test func deviceForwardingDoesNotInstallAfterShutdown() async {
        let input = LateDeviceInput()
        let session = try! EngineSession(modules: EngineModules(audio: input))
        await session.shutdown()
        await Task.yield()
        #expect(input.activeSubscriptions == 0)
    }

    @Test func inputDeviceEventsAreForwardedToTheWire() async {
        let session = try! EngineSession(modules: EngineModules(audio: EmitterAudioInput()))
        let events = await session.events()

        var received: EngineEvent?
        for await event in events {
            if case .inputDeviceEvent = event {
                received = event
                break
            }
        }

        let forwarded =
            if case .inputDeviceEvent(.deviceLost(let device)) = received,
                device.id == "lost"
            {
                true
            } else {
                false
            }
        #expect(forwarded)

        await session.shutdown()
    }
}

/// Holds one watchdog expiry and exposes its cancellation so the test can order the stale task
/// against the replacement turn without sleeping.
private actor WatchdogSleepGate {
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Error>?

    func wait() async throws {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation { continuation in
                    releaseWaiter = continuation
                }
            },
            onCancel: {
                Task { await self.cancelWait() }
            })
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    private func cancelWait() {
        releaseWaiter?.resume(throwing: CancellationError())
        releaseWaiter = nil
    }
}

// MARK: - Device-event stub

private final class LateDeviceInput: AudioInput, @unchecked Sendable {
    private let subscriptions = NSLock()
    private var count = 0

    var activeSubscriptions: Int {
        subscriptions.lock()
        defer { subscriptions.unlock() }
        return count
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}
    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        AsyncStream { $0.finish() }
    }
    func stop() async {}
    func push(_ samples: [Float]) async -> Bool { false }
    func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        let (stream, continuation) = AsyncStream<AudioDeviceEvent>.makeStream()
        subscriptions.lock()
        count += 1
        subscriptions.unlock()
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.subscriptions.lock()
            self.count -= 1
            self.subscriptions.unlock()
        }
        return stream
    }
}

/// An input that emits a single device-lost event shortly after subscription, so a test can assert
/// the session forwards it without racing the subscriber registration.
private final class EmitterAudioInput: AudioInput, @unchecked Sendable {
    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .unbounded)
        continuation.finish()
        return stream
    }

    func stop() async {}

    func push(_ samples: [Float]) async -> Bool { true }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }

    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        let (stream, continuation) =
            AsyncStream<AudioDeviceEvent>.makeStream(bufferingPolicy: .unbounded)
        Task {
            try? await Task.sleep(for: .milliseconds(20))
            continuation.yield(.deviceLost(AudioDevice(id: "lost", name: "Lost Mic")))
            continuation.finish()
        }
        return stream
    }
}

private func isSpeechEvent(_ event: EngineEvent) -> Bool {
    switch event {
    case .speechStarted, .speechEnded: return true
    default: return false
    }
}

private func isSpeechEnded(_ event: EngineEvent) -> Bool {
    if case .speechEnded = event { return true }
    return false
}

/// Drops the run-specific `playedSeconds` and `timing` so these tests can assert the speech
/// lifecycle without pinning to timing values that vary run to run.
private enum SpeechNorm: Equatable {
    case started(request: TTSRequestID, voice: String?)
    case ended(request: TTSRequestID, reason: SpeechEndReason)
}

private func speechNorm(_ event: EngineEvent) -> SpeechNorm? {
    switch event {
    case .speechStarted(let request, let voice): return .started(request: request, voice: voice)
    case .speechEnded(let request, let reason, _, _): return .ended(request: request, reason: reason)
    default: return nil
    }
}

/// A turn's lifecycle events, flattened to `"<milestone>(<turn>)"` — which is the whole of what
/// these tests assert, and reads as the sequence a consumer would have to make sense of.
private func turnMilestone(_ event: EngineEvent) -> String? {
    switch event {
    case .turnStarted(let turn, _): return "started(\(turn.rawValue))"
    case .turnCompleted(let turn, _, _): return "completed(\(turn.rawValue))"
    case .turnFailed(let turn, _, _): return "failed(\(turn.rawValue))"
    case .turnCancelled(let turn, _, _): return "cancelled(\(turn.rawValue))"
    default: return nil
    }
}

// MARK: - Stubs

private final class CancelOnlyTTS: TTSEngine, @unchecked Sendable {
    let id = ModuleID(rawValue: "cancel-only-tts")
    let capabilities = TTSCapabilities(
        voices: ["scripted"], streamingAudioOut: true, outputSampleRate: 16_000)
    private let lock = NSLock()
    private var continuations: [TTSRequestID: AsyncThrowingStream<TTSChunk, Error>.Continuation] = [:]
    private var cancelled: [TTSRequestID] = []

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            lock.lock()
            continuations[request.id] = continuation
            lock.unlock()
            continuation.yield(TTSChunk(samples: [0], sampleRate: 16_000))
        }
    }

    func cancel(_ id: TTSRequestID) async {
        let continuation = removeContinuation(for: id)
        continuation?.finish()
    }

    private func removeContinuation(
        for id: TTSRequestID
    ) -> AsyncThrowingStream<TTSChunk, Error>.Continuation? {
        lock.lock()
        cancelled.append(id)
        let continuation = continuations.removeValue(forKey: id)
        lock.unlock()
        return continuation
    }

    func cancelledIDs() -> [TTSRequestID] {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// A capture source that takes a moment to come up, and says when it is in there.
///
/// The latency is the point rather than a convenience: on real hardware `start()` is tens of
/// milliseconds of graph building, and it is the first effect a `turn.start` reduction runs. The
/// wait is on the input's own signal, so the test never guesses at a duration — the latency only
/// has to outlast a task hop, and it outlasts one by three orders of magnitude.
private actor SlowStartAudioInput: AudioInput {
    private let startLatency: Duration
    private let failure: EngineFailure?
    private var continuation: AsyncStream<AudioChunk>.Continuation?
    private var nextSample: Int64 = 0
    private var entered: [CheckedContinuation<Void, Never>] = []

    /// How many times the input was opened and closed. A supersede must leave these equal — one
    /// graph at a time is the property the session's ordering exists to keep.
    private(set) var starts = 0
    private(set) var stops = 0

    init(startLatency: Duration, failingWith failure: EngineFailure? = nil) {
        self.startLatency = startLatency
        self.failure = failure
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }

    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        starts += 1
        for waiter in entered { waiter.resume() }
        entered.removeAll()

        try? await Task.sleep(for: startLatency)
        if let failure { throw failure }

        continuation?.finish()
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    func stop() async {
        guard continuation != nil else { return }
        stops += 1
        continuation?.finish()
        continuation = nil
    }

    func push(_ samples: [Float]) async -> Bool {
        guard let continuation else { return true }
        continuation.yield(AudioChunk(samples: samples, startSample: nextSample))
        nextSample += Int64(samples.count)
        return true
    }

    /// Resumes once `start()` has been entered `count` times — before it begins waiting, so the
    /// caller gets the whole latency window to work in.
    func waitForStart(count: Int) async {
        while starts < count {
            await withCheckedContinuation { entered.append($0) }
        }
    }
}

private let deadDecoder = EngineFailure(
    module: .stt, kind: .fatal, code: "decoder-dead", message: "the decoder cannot be rebuilt")

private func endedTurn(_ event: EngineEvent) -> TurnID? {
    switch event {
    case .turnCompleted(let turn, _, _), .turnFailed(let turn, _, _), .turnCancelled(let turn, _, _): return turn
    default: return nil
    }
}

private func turnFailureCode(_ event: EngineEvent) -> String? {
    guard case .turnFailed(_, let failure, _) = event else { return nil }
    return failure.code
}

private func runStreamingTake(
    _ turn: TurnID, in session: EngineSession, events: inout AsyncStream<EngineEvent>.AsyncIterator
) async -> [EngineEvent] {
    let chunk = Array(repeating: Float(0.5), count: 16_000)
    var received: [EngineEvent] = []
    var chunksHeard = 0
    await session.send(.startTurn(origin: .human))
    while let event = await events.next() {
        received.append(event)
        switch event {
        case .sttPartial(turn, _, _, _):
            await session.pushAudio(chunk)
        case .audioLevel:
            chunksHeard += 1
            if chunksHeard < 3 {
                await session.pushAudio(chunk)
            } else {
                await session.send(.stopTurn)
            }
        default:
            break
        }
        if endedTurn(event) == turn { break }
    }
    return received
}

enum EarlyEnding: CaseIterable, Sendable {
    case recoverableFailure, streamWithoutFinal, providerCancellation

    var expectedCode: String {
        switch self {
        case .recoverableFailure: Fixture.sttUnauthorized.code
        case .streamWithoutFinal: "stt-no-final"
        case .providerCancellation: "stt-cancelled"
        }
    }

    func end(_ results: AsyncThrowingStream<STTResult, Error>.Continuation) {
        switch self {
        case .recoverableFailure: results.finish(throwing: Fixture.sttUnauthorized)
        case .streamWithoutFinal: results.finish()
        case .providerCancellation: results.finish(throwing: CancellationError())
        }
    }
}

private final class StreamingTakesSTT: STTEngine, @unchecked Sendable {
    let id = ModuleID(rawValue: "streaming-takes")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    private let firstTakeEnding: EarlyEnding?
    private let lock = NSLock()
    private var takes: [AsyncThrowingStream<STTResult, Error>.Continuation] = []

    init(firstTakeEnds ending: EarlyEnding? = nil) {
        firstTakeEnding = ending
    }

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { results in
            let take = remember(results)
            results.yield(STTResult(text: "listening", state: .preview))
            if take == 1, let firstTakeEnding {
                firstTakeEnding.end(results)
                return
            }
            guard case .stream(let samples, _) = audio else {
                results.finish()
                return
            }
            let listening = Task {
                for await _ in samples {}
                results.yield(STTResult(text: "take \(take)", state: .final))
                results.finish()
            }
            results.onTermination = { _ in listening.cancel() }
        }
    }

    func fail(take: Int, with failure: EngineFailure) {
        lock.withLock { takes[take - 1] }.finish(throwing: failure)
    }

    private func remember(_ results: AsyncThrowingStream<STTResult, Error>.Continuation) -> Int {
        lock.withLock {
            takes.append(results)
            return takes.count
        }
    }
}

private struct SelfCancellingBatchSTT: STTEngine {
    let id = ModuleID(rawValue: "self-cancelling-batch")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
    }
}

private actor SlowStopAudioInput: AudioInput {
    private let duringFirstStop: @Sendable () async -> Void
    private var continuation: AsyncStream<AudioChunk>.Continuation?
    private var nextSample: Int64 = 0
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var stops = 0
    private(set) var starts = 0

    init(duringFirstStop: @escaping @Sendable () async -> Void = {}) {
        self.duringFirstStop = duringFirstStop
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }

    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        starts += 1
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    func stop() async {
        guard let continuation else { return }
        self.continuation = nil
        continuation.finish()
        stops += 1
        for waiter in stopWaiters { waiter.resume() }
        stopWaiters.removeAll()
        guard stops == 1 else { return }
        await duringFirstStop()
        try? await Task.sleep(for: .milliseconds(100))
    }

    func push(_ samples: [Float]) async -> Bool {
        continuation?.yield(AudioChunk(samples: samples, startSample: nextSample))
        nextSample += Int64(samples.count)
        return true
    }

    func waitForStop() async {
        guard stops == 0 else { return }
        await withCheckedContinuation { stopWaiters.append($0) }
    }
}
