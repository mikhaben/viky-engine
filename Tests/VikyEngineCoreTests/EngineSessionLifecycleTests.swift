import Foundation
import Testing

@testable import VikyEngineCore

/// The paths a turn takes when something outside it goes wrong: the input dies, the microphone
/// never opens, the session is torn down with work still in flight.
///
/// Each one is a place the exactly-one-terminal-per-turn guarantee is easy to lose — either by
/// emitting a second terminal for a turn that already had one, or by emitting none at all. They are
/// also where the timing breakdown earns its keep: a turn that failed is precisely the turn whose
/// stage budget somebody is going to want to read.
@Suite struct EngineSessionLifecycleTests {

    // MARK: - An input that goes away

    /// The device was unplugged mid-sentence. A turn left "capturing" nothing would record silence
    /// until a watchdog guessed at it five minutes later, so the stream ending on its own fails the
    /// turn — and the failure says what happened rather than reporting a timeout that would send
    /// somebody looking in the wrong place.
    @Test(.timeLimit(.minutes(1)))
    func anInputStreamThatEndsMidTurnFailsTheTurnWithANamedCause() async {
        let input = DetachableAudioInput()
        let session = try! EngineSession(modules: EngineModules(audio: input, stt: NullSTT()))
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        await input.endStream()

        let received = await collect(from: events, until: isIdle)
        guard case .turnFailed(let turn, let failure, let timing)? = received.first(where: isTerminal)
        else {
            Issue.record("expected turn.failed, got \(received)")
            return
        }
        #expect(turn == 1)
        #expect(failure.code == "capture-stream-ended")
        #expect(failure.module == .audioInput)
        #expect(failure.kind == .recoverable, "an input going away ends the turn, not the session")
        #expect(timing.millis[.capture] != nil, "the stage that was open when it died is reported")

        await session.shutdown()
    }

    // MARK: - A microphone that never opens

    /// The mic was denied. The turn still has to be *announced* before it is failed — a consumer
    /// that sees `turn.failed` for a turn it was never told had started has no way to reconcile it,
    /// which is why the failure is fed back as an input after the reduction's own effects rather
    /// than thrown out of the middle of them.
    @Test(.timeLimit(.minutes(1)))
    func deviceEventsAreRearmedAfterAnInputStops() async {
        let input = DetachableAudioInput()
        let session = try! EngineSession(modules: EngineModules(audio: input, stt: NullSTT()))
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: false))
        await input.endStream()
        _ = await collect(from: events, until: isIdle)

        await session.send(.startTurn(origin: .human, transcribe: false))
        #expect(await receivesDeviceEvent(events) { await input.emitDeviceEvent(.devicesChanged) })
        await session.shutdown()
    }

    @Test("a subscription that arrives late cannot replace the current capture's", .timeLimit(.minutes(1)))
    func lateDeviceSubscriptionDoesNotReplaceTheCurrentOne() async throws {
        let input = SlowSubscribingAudioInput()
        let session = try EngineSession(modules: EngineModules(audio: input, stt: NullSTT()))
        let events = await session.events()
        await input.waitForSubscriptions(1)
        await session.send(.startTurn(origin: .human, transcribe: false))
        await input.waitForSubscriptions(2)
        input.releaseFirstSubscription()
        await input.waitForFirstSubscription()

        #expect(await receivesDeviceEvent(events) { input.emit(.devicesChanged) })
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aMicrophoneThatRefusesToOpenFailsATurnThatWasAnnouncedFirst() async {
        let session = try! EngineSession(modules: EngineModules(audio: DeniedAudioInput(), stt: NullSTT()))
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        let received = await collect(from: events, until: isIdle)

        #expect(received.count == 4)
        #expect(received.first == .turnStarted(turn: 1, origin: .human))
        #expect(received.dropFirst().first == .sessionState(.capturing))
        #expect(received.last == .sessionState(.idle))

        guard case .turnFailed(let turn, let failure, let timing)? = received.first(where: isTerminal)
        else {
            Issue.record("expected turn.failed, got \(received)")
            return
        }
        #expect(turn == 1)
        #expect(failure == Fixture.micDenied, "the module's own failure, carried through unchanged")
        #expect(timing.millis[.capture] != nil)

        // The session is still usable: a denied microphone fails a turn, not an engine.
        #expect(received.allSatisfy { if case .engineError = $0 { false } else { true } })

        await session.shutdown()
    }

    // MARK: - Stage timings on the unhappy paths

    /// A turn that died in STT still reports how long STT had been running. Omitting the stage that
    /// explains the delay is the failure mode the two-clock split exists to prevent — and the
    /// stage is *open* at the moment the terminal is stamped, so it is only there if something
    /// deliberately closes it.
    @Test(.timeLimit(.minutes(1)))
    func aTurnThatDiedInSTTStillReportsTheStageThatKilledIt() async {
        let session = try! EngineSession(modules: EngineModules(audio: NullAudioInput(), stt: RefusingSTT()))
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Samples.loud(seconds: 1))

        let received = await collect(from: events, until: isIdle) { event in
            if case .audioLevel = event { await session.send(.stopTurn) }
        }

        guard case .turnFailed(_, let failure, let timing)? = received.first(where: isTerminal) else {
            Issue.record("expected turn.failed, got \(received)")
            return
        }
        #expect(failure.code == Fixture.sttUnauthorized.code)
        #expect(timing.millis[.capture] != nil)
        #expect(timing.millis[.stt] != nil, "the stage that was still open when the turn died")

        await session.shutdown()
    }

    // MARK: - Shutdown with work in flight

    /// Speech in flight ends as cancelled, exactly once, and the request is gone by the time the
    /// streams finish — `shutdown()` is the last thing that can pair a `speech.started`, so anything
    /// it leaves behind is a pairing that never completes.
    @Test(.timeLimit(.minutes(1)))
    func shutdownEndsSpeechInFlightAsCancelledExactlyOnce() async {
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: EndlessTTS(), audioOutput: NullAudioOutput())
        )
        let events = await session.events()

        await session.send(.speak(text: "one", voice: nil, request: "r1"))
        await session.send(.speak(text: "two", voice: nil, request: "r2"))

        var received: [EngineEvent] = []
        var started = 0
        for await event in events {
            received.append(event)
            if case .speechStarted = event {
                started += 1
                if started == 2 { await session.shutdown() }
            }
        }

        // The order two requests end in is a dictionary's iteration order, which is nobody's
        // contract; *which* requests ended, how, and how many times is the whole promise.
        let ended = received.compactMap { event -> String? in
            guard case .speechEnded(let request, let reason, _, _) = event else { return nil }
            return "\(request.rawValue):\(reason)"
        }
        #expect(ended.count == 2, "exactly one terminal each, got \(ended)")
        #expect(Set(ended) == ["r1:cancelled", "r2:cancelled"])
        #expect(received.last == .sessionState(.idle))
    }

    /// `shutdown()` landing while a transcription is still running. Whichever wins — the cancel or
    /// the result — the turn gets exactly one terminal, and it is the only thing about this race
    /// that is allowed to be deterministic.
    @Test(.timeLimit(.minutes(1)))
    func shutdownRacingTheEndOfTranscriptionStillYieldsExactlyOneTerminal() async {
        let session = try! EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: NullSTT(cannedText: "raced"))
        )
        let events = await session.events()

        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Samples.loud(seconds: 1))

        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            switch event {
            case .audioLevel: await session.send(.stopTurn)
            case .sessionState(.transcribing): await session.shutdown()
            default: break
            }
        }

        let terminals = received.compactMap(terminalDescription)
        #expect(terminals.count == 1, "one terminal for turn 1, got \(terminals)")
        #expect(terminals.first == "completed(1)" || terminals.first == "cancelled(1)")
        #expect(received.last == .sessionState(.idle))
    }
}

// MARK: - Collection

private func collect(
    from stream: AsyncStream<EngineEvent>,
    until isTerminal: (EngineEvent) -> Bool,
    onEach: (EngineEvent) async -> Void = { _ in }
) async -> [EngineEvent] {
    var received: [EngineEvent] = []
    for await event in stream {
        received.append(event)
        await onEach(event)
        if isTerminal(event) { break }
    }
    return received
}

private func isIdle(_ event: EngineEvent) -> Bool {
    if case .sessionState(.idle) = event { return true }
    return false
}

private func isTerminal(_ event: EngineEvent) -> Bool {
    terminalDescription(event) != nil
}

private func terminalDescription(_ event: EngineEvent) -> String? {
    switch event {
    case .turnCompleted(let turn, _, _): return "completed(\(turn.rawValue))"
    case .turnFailed(let turn, _, _): return "failed(\(turn.rawValue))"
    case .turnCancelled(let turn, _, _): return "cancelled(\(turn.rawValue))"
    default: return nil
    }
}

// MARK: - Samples

private enum Samples {
    /// A square wave at ±`amplitude`: peak and RMS are both exactly `amplitude`.
    static func loud(seconds: Double, amplitude: Float = 0.5) -> [Float] {
        let count = Int(seconds * 16_000)
        return (0..<count).map { $0.isMultiple(of: 2) ? amplitude : -amplitude }
    }
}

// MARK: - Stubs

private func receivesDeviceEvent(
    _ events: AsyncStream<EngineEvent>, emit: @escaping @Sendable () async -> Void
) async -> Bool {
    let emitter = Task {
        while !Task.isCancelled {
            await emit()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    let receiver = Task {
        for await event in events { if case .inputDeviceEvent(.devicesChanged) = event { return true } }
        return false
    }
    let timeout = Task {
        try await Task.sleep(for: .seconds(5))
        receiver.cancel()
    }
    defer {
        emitter.cancel()
        timeout.cancel()
    }
    return await receiver.value
}

private final class SlowSubscribingAudioInput: AudioInput, @unchecked Sendable {
    private let lock = NSLock()
    private let firstMayRegister = DispatchSemaphore(value: 0)
    private var requested = 0
    private var firstRegistered = false
    private var current: AsyncStream<AudioDeviceEvent>.Continuation?

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}
    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> { AsyncStream { _ in } }
    func stop() async {}
    func push(_ samples: [Float]) async -> Bool { true }

    func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        let order = lock.withLock {
            requested += 1
            return requested
        }
        if order == 1 { _ = firstMayRegister.wait(timeout: .now() + 5) }
        let (stream, continuation) = AsyncStream<AudioDeviceEvent>.makeStream()
        let previous = lock.withLock {
            defer { current = continuation }
            if order == 1 { firstRegistered = true }
            return current
        }
        previous?.finish()
        return stream
    }

    func emit(_ event: AudioDeviceEvent) { _ = lock.withLock { current }?.yield(event) }
    func releaseFirstSubscription() { firstMayRegister.signal() }

    func waitForSubscriptions(_ count: Int) async {
        await poll { self.requested >= count }
    }

    func waitForFirstSubscription() async {
        await poll { self.firstRegistered }
    }

    private func poll(until condition: @Sendable () -> Bool) async {
        for _ in 0..<200 where !lock.withLock(condition) { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

private final class DeviceEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<AudioDeviceEvent>.Continuation] = []

    func stream() -> AsyncStream<AudioDeviceEvent> {
        let (stream, continuation) = AsyncStream<AudioDeviceEvent>.makeStream()
        lock.lock()
        continuations.append(continuation)
        lock.unlock()
        return stream
    }

    func emit(_ event: AudioDeviceEvent) {
        lock.lock()
        let continuations = continuations
        lock.unlock()
        for continuation in continuations { continuation.yield(event) }
    }

    func finish() {
        lock.lock()
        let continuations = continuations
        self.continuations.removeAll()
        lock.unlock()
        for continuation in continuations { continuation.finish() }
    }
}

/// An input whose chunk stream outlives `stop()`, so a test can end it at a moment of its own
/// choosing — including after the take it belonged to is over.
private actor DetachableAudioInput: AudioInput {
    private var continuation: AsyncStream<AudioChunk>.Continuation?
    private let deviceEventBox = DeviceEventBox()
    private var nextSample: Int64 = 0

    /// How many times the session asked for the input to close. The stream ending is deliberately
    /// not the same event.
    private(set) var stops = 0

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    nonisolated func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        deviceEventBox.stream()
    }

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    func stop() async {
        stops += 1
        deviceEventBox.finish()
    }

    func emitDeviceEvent(_ event: AudioDeviceEvent) {
        deviceEventBox.emit(event)
    }

    func push(_ samples: [Float]) async -> Bool {
        guard let continuation else { return true }
        continuation.yield(AudioChunk(samples: samples, startSample: nextSample))
        nextSample += Int64(samples.count)
        return true
    }

    func endStream() {
        continuation?.finish()
        continuation = nil
    }
}

/// An input that cannot open. Stands in for a denied microphone permission.
private actor DeniedAudioInput: AudioInput {
    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}
    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> { throw Fixture.micDenied }
    func stop() async {}
    func push(_ samples: [Float]) async -> Bool { true }
}

/// An engine that refuses the take it was handed.
private struct RefusingSTT: STTEngine {
    let id = ModuleID(rawValue: "refusing-stt")
    let capabilities = STTCapabilities(streaming: false, languages: nil, wantsSampleRate: 16_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { $0.finish(throwing: Fixture.sttUnauthorized) }
    }
}
