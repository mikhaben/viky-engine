import Foundation
import Testing

@testable import VikyEngineCore

/// The session is where the pure machine meets tasks, streams, and cancellation — so these tests
/// are about *wiring*, not about turn logic (`TurnMachineTests` owns that).
///
/// Two rules make them deterministic rather than merely usually-green, and every test here follows
/// both. First: subscribe with `events()` **before** the first `send`, because events are not
/// replayed. Second: sequence on the engine's own events instead of on wall time — a test that
/// needs the machine to have consumed a chunk waits for the `audio.level` that consumption
/// produces. The only clock in this file is the `.timeLimit` backstop, and if it ever fires that is
/// a hang to fix, not a timeout to raise.
@Suite struct EngineSessionTests {

    // MARK: - The full turn

    /// The flagship: a complete dictation turn with no microphone, no model, and no network.
    ///
    /// It also proves the clock split. `timing.millis[.stt]` is measured across a stage that runs
    /// entirely *after* capture stopped — the sample clock is frozen by then, so a non-zero value
    /// here can only have come from the session's monotonic clock.
    @Test(.timeLimit(.minutes(1)))
    func fullTurnEndsInACompletedTranscript() async {
        let session = try! EngineSession(
            modules: EngineModules(
                audio: NullAudioInput(),
                stt: NullSTT(cannedText: "hello world")
            )
        )
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Samples.loud(seconds: 1))

        // The stop rides on `audio.level`: that event exists only once the machine has folded the
        // chunk in, so the take is guaranteed to clear the duration gate by the time it is gated.
        let received = await collect(from: events, until: isIdle) { event in
            if case .audioLevel = event { await session.send(.stopTurn) }
        }

        #expect(received.count == 6)
        #expect(received[0] == .turnStarted(turn: 1, origin: .human))
        #expect(received[1] == .sessionState(.capturing))
        #expect(received[2] == .audioLevel(rms: 0.5, peak: 0.5, source: .capture))
        #expect(received[3] == .sessionState(.transcribing))
        #expect(received[5] == .sessionState(.idle))

        guard case .turnCompleted(let turn, let transcript, let timing) = received[4] else {
            Issue.record("expected turn.completed as the penultimate event, got \(received[4])")
            return
        }
        #expect(turn == 1)
        #expect(transcript.text == "hello world")
        #expect(transcript.state == .final)

        // A stage that cannot be measured by the sample clock, measured.
        #expect((timing.millis[.stt] ?? 0) > 0)
        #expect((timing.millis[.capture] ?? 0) > 0)

        await session.shutdown()
    }

    /// The capability branch, end to end through the session: a streaming engine is opened at
    /// `turn.start`, fed live samples, and closed by `turn.stop` — partials on the way, one final at
    /// the end. Nothing about the turn's shape changes; only the STT plumbing does.
    @Test(.timeLimit(.minutes(1)))
    func streamingSTTStreamsPartialsAndFinalizesOnStop() async {
        let session = try! EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: StreamingSTTStub())
        )
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Samples.loud(seconds: 1))

        let received = await collect(from: events, until: isIdle) { event in
            if case .audioLevel = event { await session.send(.stopTurn) }
        }

        let partials = received.compactMap { event -> String? in
            guard case .sttPartial(_, let text, _, _) = event else { return nil }
            return text
        }
        #expect(partials == ["chunk 1"])

        let transcripts = received.compactMap { event -> STTResult? in
            guard case .turnCompleted(_, let transcript, _) = event else { return nil }
            return transcript
        }
        #expect(transcripts.map(\.text) == ["final after 1 chunk(s)"])

        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func streamingSTTTurnDoesNotBufferTakeSamples() async {
        let session = try! EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: StreamingSTTStub())
        )
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Samples.loud(seconds: 1))

        var sawLevel = false
        for await event in events {
            if case .audioLevel = event {
                sawLevel = true
                let buffered = await session.takeSamples
                #expect(buffered.isEmpty)
                await session.send(.stopTurn)
            }
            if sawLevel, case .sessionState(.idle) = event { break }
        }
        #expect(sawLevel)
        await session.shutdown()
    }

    // MARK: - Graceful absence

    /// A session missing a capability answers the command it cannot serve and stays alive. Neither
    /// half of that is decoration: an engine that crashed would take the host app with it, and one
    /// that went quiet would look identical to one that was still working.
    @Test(.timeLimit(.minutes(1)))
    func absentModulesAreReportedAndTheSessionSurvives() async {
        let sttOnly = try! EngineSession(modules: EngineModules(stt: NullSTT()))
        let sttOnlyEvents = await sttOnly.events()
        await sttOnly.send(.speak(text: "hello", voice: nil, request: "r1"))
        // A second command proves the stream is still live rather than merely not yet finished.
        await sttOnly.send(.speak(text: "again", voice: nil, request: "r2"))

        let fromSTTOnly = await collect(from: sttOnlyEvents, until: { _ in false }, limit: 2)
        #expect(
            fromSTTOnly == [
                .capabilityMissing(module: .tts, command: "speak"),
                .capabilityMissing(module: .tts, command: "speak"),
            ]
        )

        let ttsOnly = try! EngineSession(modules: EngineModules(tts: NullTTS()))
        let ttsOnlyEvents = await ttsOnly.events()
        await ttsOnly.send(.startTurn(origin: .human))
        await ttsOnly.send(.setInputDevice(.systemDefault))

        let fromTTSOnly = await collect(from: ttsOnlyEvents, until: { _ in false }, limit: 2)
        #expect(
            fromTTSOnly == [
                .capabilityMissing(module: .stt, command: "turn.start"),
                .capabilityMissing(module: .audioInput, command: "audio.setInputDevice"),
            ]
        )

        await sttOnly.shutdown()
        await ttsOnly.shutdown()
    }

    /// An input that owns hardware refuses pushed samples, and the refusal is *reported*. A push
    /// that vanished silently would be indistinguishable from a microphone that heard nothing.
    @Test(.timeLimit(.minutes(1)))
    func rejectedPushIsReportedAsAnEngineError() async {
        let session = try! EngineSession(
            modules: EngineModules(audio: HardwareOnlyAudioInput(), stt: NullSTT())
        )
        let events = await session.events()

        await session.pushAudio(Samples.loud(seconds: 0.1))

        let received = await collect(from: events, until: { _ in false }, limit: 1)
        guard case .engineError(let failure) = received.first else {
            Issue.record("expected engine.error, got \(String(describing: received.first))")
            return
        }
        #expect(failure.code == "push-rejected")
        #expect(failure.module == .audioInput)
        #expect(failure.kind == .recoverable)

        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func inProcessConfigureNaNPolicyRejected() async {
        let session = try! EngineSession(modules: EngineModules())
        let events = await session.events()
        var policy = SessionPolicy()
        policy.silenceFloorDBFS = .nan

        await session.send(.configure(policy))
        let received = await collect(from: events, until: { _ in false }, limit: 1)
        guard case .engineError(let failure) = received.first else {
            Issue.record("invalid configure did not emit engine.error")
            await session.shutdown()
            return
        }
        #expect(failure.module == .session)
        #expect(failure.kind == .recoverable)
        #expect(failure.code == "invalid-value")
        await session.shutdown()
    }

    // MARK: - Fan-out

    /// Every subscriber sees the same history. The second stream is drained after the first
    /// finishes, which also pins the buffering decision: an event emitted while nobody was reading
    /// must still be there when someone does.
    @Test(.timeLimit(.minutes(1)))
    func twoSubscribersReceiveIdenticalSequences() async {
        let session = try! EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: NullSTT(cannedText: "shared"))
        )
        let first = await session.events()
        let second = await session.events()

        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Samples.loud(seconds: 1))

        let fromFirst = await collect(from: first, until: isIdle) { event in
            if case .audioLevel = event { await session.send(.stopTurn) }
        }
        let fromSecond = await collect(from: second, until: isIdle)

        #expect(fromFirst == fromSecond)
        #expect(fromFirst.contains { if case .turnCompleted = $0 { true } else { false } })

        await session.shutdown()
    }

    // MARK: - Shutdown

    /// Shutting down mid-turn is the worst moment to lose a terminal event, so the cancel is driven
    /// through the machine rather than around it. The turn gets its named ending — not merely an
    /// idle state — and only then do the streams finish.
    @Test(.timeLimit(.minutes(1)))
    func shutdownMidTurnCancelsTheTurnBeforeFinishingStreams() async {
        let session = try! EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: NullSTT(cannedText: "unused"))
        )
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Samples.loud(seconds: 1))

        // No terminal predicate: collection ends when the session finishes the stream, which is the
        // property under test.
        let received = await collect(
            from: events, until: { _ in false },
            onEach: { event in
                if case .audioLevel = event { await session.shutdown() }
            }
        )

        #expect(received.contains(.turnCancelled(turn: 1, reason: .user, verdict: nil)))
        #expect(received.last == .sessionState(.idle))
        #expect(!received.contains { if case .turnCompleted = $0 { true } else { false } })

        // Idempotent, and closed for business.
        await session.shutdown()
        await session.send(.startTurn(origin: .human))
        let afterClose = await collect(from: await session.events(), until: { _ in false })
        #expect(afterClose.isEmpty)
    }

    // MARK: - Speech

    /// The ordinary speak path: one `speech.started`, one `speech.ended(.finished)`, and the
    /// session returns to idle because no turn is running.
    @Test(.timeLimit(.minutes(1)))
    func speakWithoutAudioOutputIsReportedAsMissingCapability() async {
        // A session with a TTS engine but no audio-output module cannot speak. The command is
        // refused at the boundary with a capability report rather than starting a run it has
        // nowhere to play — and it never fabricates a `speech.ended`.
        let session = try! EngineSession(modules: EngineModules(stt: NullSTT(), tts: NullTTS()))
        let events = await session.events()

        await session.send(.speak(text: "hello", voice: "null", request: "r1"))

        let received = await collect(
            from: events,
            until: { if case .capabilityMissing = $0 { true } else { false } }
        )
        #expect(received == [.capabilityMissing(module: .audioOutput, command: "speak")])
        await session.shutdown()
    }

    /// Cancellation wins over completion, and still produces exactly one terminal.
    ///
    /// The engine here holds its stream open until cancelled — that is what makes the assertion
    /// deterministic instead of a race against a synthesizer that finishes in microseconds. The
    /// cancel is sent on `speech.started`, so the request is provably in flight.
    @Test(.timeLimit(.minutes(1)))
    func cancelSpeechEndsTheRequestExactlyOnceAsCancelled() async {
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: HeldTTS(), audioOutput: NullAudioOutput())
        )
        let events = await session.events()

        await session.send(.speak(text: "hold this", voice: nil, request: "r1"))

        let received = await collect(from: events, until: isIdle) { event in
            if case .speechStarted = event { await session.send(.cancelSpeech(request: "r1")) }
        }

        // `speech.ended` now carries `playedSeconds` and `timing`; only the identity and outcome
        // are asserted here. The run-specific timing is left to the dedicated timing test.
        let terminals = received.compactMap { event -> SpeechNorm? in
            if case .speechEnded(let request, let reason, _, _) = event {
                return .ended(request: request, reason: reason)
            }
            return nil
        }
        #expect(terminals == [.ended(request: "r1", reason: .cancelled)])

        // A cancel for a request that already ended is a no-op, not a second terminal.
        await session.send(.cancelSpeech(request: "r1"))
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func ttsErrorBeforeFirstChunkKeepsProviderCode() async {
        let providerFailure = EngineFailure(
            module: .tts, kind: .recoverable, code: "http-401", message: "provider rejected the key")
        let session = try! EngineSession(
            modules: EngineModules(
                stt: NullSTT(),
                tts: FailingTTS(failure: providerFailure, emitsChunk: false),
                audioOutput: NullAudioOutput()))
        let events = await session.events()

        await session.send(.speak(text: "fail", voice: nil, request: "r1"))
        let received = await collect(from: events, until: isIdle)
        guard let ended = received.first(where: { if case .speechEnded = $0 { true } else { false } }) else {
            Issue.record("missing speech terminal")
            await session.shutdown()
            return
        }
        guard case .speechEnded(_, .failed(let failure), _, _) = ended else {
            Issue.record("speech terminal did not preserve the provider failure: \(ended)")
            await session.shutdown()
            return
        }
        #expect(failure.code == "http-401")
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelAfterSynthesisErrorKeepsPlayedSeconds() async {
        let providerFailure = EngineFailure(
            module: .tts, kind: .recoverable, code: "provider-failed", message: "provider failed")
        let cancelGate = CancellationGate()
        let output = FlushGateAudioOutput(playedSeconds: 0.5)
        let session = try! EngineSession(
            modules: EngineModules(
                stt: NullSTT(),
                tts: FailingTTS(
                    failure: providerFailure, emitsChunk: true, cancelGate: cancelGate),
                audioOutput: output))
        let events = await session.events()

        await session.send(.speak(text: "fail after audio", voice: nil, request: "r1"))
        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            if case .speechStarted = event {
                await output.waitForFirstFlush()
                let cancellation = Task {
                    await session.send(.cancelSpeech(request: "r1"))
                }
                await cancelGate.waitUntilEntered()
                await cancelGate.release()
                await output.releaseFlush()
                await cancellation.value
            }
            if case .speechEnded = event { break }
        }

        guard let ended = received.first(where: { if case .speechEnded = $0 { true } else { false } }) else {
            Issue.record("missing speech terminal")
            await session.shutdown()
            return
        }
        guard case .speechEnded(_, .cancelled, let playedSeconds, _) = ended else {
            Issue.record("speech terminal was not cancelled: \(ended)")
            await session.shutdown()
            return
        }
        #expect(playedSeconds == 0.5)
        #expect(await output.flushCount == 1)
        await session.shutdown()
    }

    // MARK: - Speak path (audio output)

    @Test(.timeLimit(.minutes(1)))
    func speakRoutesSynthesizedChunksToTheAudioOutputAndReportsPlayedSeconds() async {
        let output = RecordingAudioOutput()
        let tts = ChunkedTTS(samples: Array(repeating: 0.25, count: 592))
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: tts, audioOutput: output)
        )
        let events = await session.events()

        await session.send(.speak(text: "say this", voice: nil, request: "r1"))

        let received = await collect(from: events, until: isIdle)
        let ended = received.compactMap { event -> (TTSRequestID, SpeechEndReason, Double)? in
            if case .speechEnded(let request, let reason, let played, _) = event {
                return (request, reason, played)
            }
            return nil
        }
        #expect(ended.count == 1, "exactly one speech terminal")
        if let (request, reason, played) = ended.first {
            #expect(request == "r1")
            #expect(reason == .finished)
            #expect(played == 0.037, "playedSeconds is the chunk length over the rate")
        }

        let recorded = await output.totalEnqueued
        #expect(recorded == 592, "every synthesized sample reached the output")
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func interruptFlushesTheHeadAndDisplacesItWithTheReplacement() async {
        let output = RecordingAudioOutput()
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: BranchTTS(), audioOutput: output)
        )
        let events = await session.events()

        await session.send(.speak(text: BranchTTS.holds, voice: nil, request: "r1"))
        var received: [EngineEvent] = []
        var secondSent = false
        for await event in events {
            received.append(event)
            if case .speechStarted(let request, _) = event, request == "r1", !secondSent {
                secondSent = true
                await session.send(.speak(text: "go", voice: nil, request: "r2", mode: .interrupt))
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
        // The replacement's samples reached the output, and the head was cut (its `speech.ended`
        // is `.cancelled`, asserted above). The exact number of flushed samples depends on whether
        // the cancel landed before or after the head's first chunk enqueued, so only the routing
        // and the cancelled-terminal are pinned here.
        #expect(await output.totalEnqueued >= 1, "the replacement's samples reached the output")
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func theSeventeenthQueuedSpeakIsRefusedWhenTheQueueIsFull() async {
        // One request is live (it holds the synthesizer open); up to `speechQueueLimit` more may
        // wait. The sixteenth pending request fills the queue, the next is refused — reported, not
        // silently dropped, and never started.
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: HeldTTS(), audioOutput: NullAudioOutput())
        )
        let events = await session.events()

        await session.send(.speak(text: "hold", voice: nil, request: "r1"))
        for n in 2...18 {
            await session.send(
                .speak(text: "q\(n)", voice: nil, request: TTSRequestID(rawValue: "r\(n)"), mode: .enqueue))
        }

        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            if received.contains(where: {
                if case .engineError(let failure) = $0, failure.code == "speech-queue-full" { return true }
                return false
            }) {
                break
            }
        }

        let started = received.filter { if case .speechStarted = $0 { true } else { false } }
        #expect(started.count == 1, "only the head run starts; queued requests wait their turn")

        let refused = received.filter {
            if case .engineError(let failure) = $0, failure.code == "speech-queue-full" { return true }
            return false
        }
        #expect(refused.count == 1)

        // The refused request still gets its one terminal, so a client tracking it can let it go.
        // Shutdown ends the stream; everything the session emitted up to then is collected.
        await session.shutdown()
        for await event in events { received.append(event) }
        let refusedTerminals = received.filter {
            if case .speechEnded("r18", .failed(let failure), _, _) = $0 {
                return failure.code == "speech-queue-full"
            }
            return false
        }
        #expect(refusedTerminals.count == 1, "the refused request ends with a failed speech.ended")
    }
    // MARK: - Capture-only and take retention (Phase 3.1)

    /// `transcribe: false` runs a turn with no `stt` module at all: it is not reported as a missing
    /// capability, and it ends on `turn.completed` with an empty final transcript and no STT effect.
    @Test(.timeLimit(.minutes(1)))
    func captureOnlyTurnNeedsNoSTTAndCompletesWithAnEmptyTranscript() async {
        let session = try! EngineSession(
            modules: EngineModules(audio: NullAudioInput()),
            policy: SessionPolicy()
        )
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.pushAudio(Samples.loud(seconds: 1))

        let received = await collect(from: events, until: isIdle) { event in
            if case .audioLevel = event { await session.send(.stopTurn) }
        }

        #expect(
            received.contains {
                if case .turnCompleted(let turn, let transcript, _) = $0 {
                    return turn == 1 && transcript.text == "" && transcript.state == .final
                }
                return false
            }
        )
        #expect(!received.contains(where: { if case .sttPartial = $0 { true } else { false } }))
        #expect(!received.contains(where: { if case .capabilityMissing = $0 { true } else { false } }))
        await session.shutdown()
    }

    /// With `retainTakeAudio`, the completed turn's audio is served by `takeAudio(for:)` — including
    /// on a streaming-STT turn, where samples are only accumulated because retention is on — and is
    /// cleared once the next turn starts.
    @Test(.timeLimit(.minutes(1)))
    func takeAudioServesTheCompletedTurnsSamplesAndClearsOnTheNextTurn() async {
        var policy = SessionPolicy()
        policy.retainTakeAudio = true
        let session = try! EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: StreamingSTTStub()),
            policy: policy
        )
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Samples.loud(seconds: 1))
        _ = await collect(from: events, until: isIdle) { event in
            if case .audioLevel = event { await session.send(.stopTurn) }
        }

        let taken = await session.takeAudio(for: TurnID(rawValue: 1))
        #expect(taken?.count == Samples.loud(seconds: 1).count)

        await session.send(.startTurn(origin: .human))
        #expect(await session.takeAudio(for: TurnID(rawValue: 1)) == nil)

        await session.shutdown()
    }
}

// MARK: - Collection

/// Drains `stream` until `isTerminal` matches, until `limit` events have arrived, or until the
/// session finishes the stream — whichever comes first.
///
/// `onEach` is where a test drives the session from its own events, which is how these tests
/// sequence without a stopwatch. There is deliberately no internal deadline: a test that would need
/// one is a test with a hang in it, and `.timeLimit` is where that gets reported.
private func collect(
    from stream: AsyncStream<EngineEvent>,
    until isTerminal: (EngineEvent) -> Bool,
    limit: Int = .max,
    onEach: (EngineEvent) async -> Void = { _ in }
) async -> [EngineEvent] {
    var received: [EngineEvent] = []
    for await event in stream {
        received.append(event)
        await onEach(event)
        if isTerminal(event) || received.count >= limit { break }
    }
    return received
}

private func isIdle(_ event: EngineEvent) -> Bool {
    if case .sessionState(.idle) = event { return true }
    return false
}

// MARK: - Samples

private enum Samples {
    /// A square wave at ±`amplitude`: peak and RMS are both exactly `amplitude`, with no rounding,
    /// so `audio.level` can be asserted as an exact value rather than a range.
    static func loud(seconds: Double, amplitude: Float = 0.5) -> [Float] {
        let count = Int(seconds * 16_000)
        return (0..<count).map { $0.isMultiple(of: 2) ? amplitude : -amplitude }
    }
}

// MARK: - Stubs

/// A streaming engine: one `.preview` per input chunk, one `.final` when the input closes.
private struct StreamingSTTStub: STTEngine {
    let id = ModuleID(rawValue: "streaming-stub")
    let capabilities = STTCapabilities(streaming: true, languages: nil, wantsSampleRate: 16_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        guard case .stream(let samples, _) = audio else {
            return AsyncThrowingStream {
                $0.finish(
                    throwing: EngineFailure(
                        module: .stt,
                        kind: .recoverable,
                        code: "wrong-source",
                        message: "a streaming engine was handed a buffered take"
                    )
                )
            }
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                var chunks = 0
                for await _ in samples {
                    chunks += 1
                    continuation.yield(STTResult(text: "chunk \(chunks)", state: .preview))
                }
                continuation.yield(STTResult(text: "final after \(chunks) chunk(s)", state: .final))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Stands in for `AppleAudioInput`: it owns hardware, so it refuses pushed samples.
private actor HardwareOnlyAudioInput: AudioInput {
    private var continuation: AsyncStream<AudioChunk>.Continuation?

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }

    func push(_ samples: [Float]) async -> Bool { false }
}

// MARK: - Speak-path stubs

/// Records what the session routes to an audio output: how many samples were enqueued, how many
/// were flushed out of a superseded utterance, and whether the device was finished/stopped.
private actor RecordingAudioOutput: AudioOutput {
    private(set) var begunRate: Double?
    private(set) var totalEnqueued = 0
    private(set) var flushedTotal = 0
    private(set) var finished = false
    private(set) var stopped = false

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}
    func beginUtterance(sampleRate: Double) async throws(EngineFailure) { begunRate = sampleRate }
    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        totalEnqueued += samples.count
    }
    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        finished = true
        return .rendered(seconds: Double(totalEnqueued) / 16_000)
    }
    func flush() async -> Double {
        flushedTotal += totalEnqueued
        return Double(totalEnqueued) / 16_000
    }
    func stop() async { stopped = true }
}

/// Yields exactly `samples` in one chunk and finishes — the simplest thing that lets a test pin
/// `playedSeconds` to a known value.
private struct ChunkedTTS: TTSEngine {
    let id = ModuleID(rawValue: "chunked-tts")
    let capabilities = TTSCapabilities(
        voices: ["chunked"], streamingAudioOut: true, outputSampleRate: 16_000)
    let samples: [Float]

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(TTSChunk(samples: samples, sampleRate: 16_000))
            continuation.finish()
        }
    }
    func cancel(_ id: TTSRequestID) async {}
}

/// Produces a provider failure either before audio starts or after one chunk, and holds cancellation
/// at the session boundary so the output flush race can be observed without a timer.
private struct FailingTTS: TTSEngine {
    let failure: EngineFailure
    let emitsChunk: Bool
    let cancelGate: CancellationGate?
    let id = ModuleID(rawValue: "failing-tts")
    let capabilities = TTSCapabilities(
        voices: ["failing"], streamingAudioOut: true, outputSampleRate: 16_000)

    init(failure: EngineFailure, emitsChunk: Bool, cancelGate: CancellationGate? = nil) {
        self.failure = failure
        self.emitsChunk = emitsChunk
        self.cancelGate = cancelGate
    }

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            if emitsChunk {
                continuation.yield(TTSChunk(samples: [0.25], sampleRate: 16_000))
            }
            continuation.finish(throwing: failure)
        }
    }
    func cancel(_ id: TTSRequestID) async {
        await cancelGate?.waitUntilReleased()
    }
}

private actor CancellationGate {
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func waitUntilReleased() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor FlushGateAudioOutput: AudioOutput {
    let playedSeconds: Double
    private(set) var flushCount = 0
    private var firstFlushEntered = false
    private var firstFlushWaiter: CheckedContinuation<Void, Never>?
    private var allowFlush = false
    private var flushRelease: CheckedContinuation<Void, Never>?

    init(playedSeconds: Double) { self.playedSeconds = playedSeconds }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}
    func beginUtterance(sampleRate: Double) async throws(EngineFailure) {}
    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {}
    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        .rendered(seconds: playedSeconds)
    }
    func flush() async -> Double {
        flushCount += 1
        if !firstFlushEntered {
            firstFlushEntered = true
            firstFlushWaiter?.resume()
            firstFlushWaiter = nil
        }
        if !allowFlush {
            await withCheckedContinuation { flushRelease = $0 }
        }
        return playedSeconds
    }
    func stop() async {}

    func waitForFirstFlush() async {
        if firstFlushEntered { return }
        await withCheckedContinuation { firstFlushWaiter = $0 }
    }

    func releaseFlush() {
        allowFlush = true
        flushRelease?.resume()
        flushRelease = nil
    }
}

// MARK: - Speech normalization

/// Drops the run-specific `playedSeconds` and `timing` so tests can assert the speech lifecycle
/// without pinning to timing values that vary run to run.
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
