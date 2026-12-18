import Foundation
import Synchronization
import Testing

@testable import VikyEngineCore

@Suite("EngineSession remediation")
struct EngineSessionRemediationTests {
    @Test(.timeLimit(.minutes(1)))
    func outputFailureStopsBeforeTheNextRequest() async {
        let output = RemediationOutput(
            failure: EngineFailure(
                module: .audioOutput,
                kind: .recoverable,
                code: "output-boom",
                message: "output failed"))
        let session = try! EngineSession(
            modules: EngineModules(
                stt: NullSTT(), tts: SpyTTS(spy: RequestSpy()), audioOutput: output))
        let events = await session.events()

        await session.send(.speak(text: "first", voice: nil, request: "r1"))
        await session.send(.speak(text: "second", voice: nil, request: "r2", mode: .enqueue))
        let received = await collectSpeech(from: events, terminals: 2)

        #expect(await output.stopCount >= 1)
        #expect(await output.beginCount == 2)
        #expect(
            received.contains { if case .speechEnded(let request, _, _, _) = $0 { request == "r2" } else { false } })
        await session.shutdown()
    }

    /// The output's `stop()` on the failure path finishes the level stream. The request queued
    /// behind that failure must still be metered: a finished forwarding task is not a nil one, so
    /// a "subscribe only when the handle is nil" guard leaves every later utterance unmetered.
    @Test(.timeLimit(.minutes(1)))
    func playbackLevelsResumeForTheRequestQueuedBehindAnOutputFailure() async {
        let output = MeteringOutput()
        let session = try! EngineSession(
            modules: EngineModules(
                stt: NullSTT(), tts: SpyTTS(spy: RequestSpy()), audioOutput: output))
        let events = await session.events()

        await session.send(.speak(text: "first", voice: nil, request: "r1"))
        await session.send(.speak(text: "second", voice: nil, request: "r2", mode: .enqueue))

        // Bound the wait: shutdown finishes the event stream, so an absent level fails the
        // expectation instead of parking the test on the time limit.
        let deadline = Task {
            try? await Task.sleep(for: .seconds(5))
            await output.release()
            await session.shutdown()
        }

        var sawSecondStart = false
        var leveledSecondRequest = false
        var trace: [String] = []
        for await event in events {
            trace.append("\(event)")
            switch event {
            case .speechStarted(let request, _) where request == "r2":
                sawSecondStart = true
            case .audioLevel(_, let peak, .playback):
                // 0.4 is the second utterance's sample, 0.2 the first's — a level from `r1`
                // delivered late cannot satisfy this.
                if sawSecondStart, peak > 0.3 { leveledSecondRequest = true }
            default:
                break
            }
            if leveledSecondRequest { break }
        }
        deadline.cancel()

        if !leveledSecondRequest { Issue.record("events: \(trace)") }
        #expect(sawSecondStart)
        #expect(leveledSecondRequest)
        #expect(output.subscribeCount >= 2)
        await output.release()
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func fatalSpeechTeardownCancelsTheAdapterAndEndsQueuedRequests() async {
        let spy = RequestSpy()
        let output = RemediationOutput(
            failure: EngineFailure(
                module: .audioOutput,
                kind: .fatal,
                code: "output-fatal",
                message: "output is gone"))
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: SpyTTS(spy: spy), audioOutput: output))
        let events = await session.events()

        await session.send(.speak(text: "first", voice: nil, request: "r1"))
        await session.send(.speak(text: "second", voice: nil, request: "r2", mode: .enqueue))

        var received: [EngineEvent] = []
        for await event in events { received.append(event) }
        let terminals = received.compactMap { event -> TTSRequestID? in
            if case .speechEnded(let request, _, _, _) = event { return request }
            return nil
        }
        #expect(terminals.sorted { $0.rawValue < $1.rawValue } == ["r1", "r2"])
        #expect(await spy.cancelled.contains("r2"))
    }

    @Test(.timeLimit(.minutes(1)))
    func sanitizationReachesTheTTSAdapterBeforeQueueing() async {
        var policy = SessionPolicy()
        policy.sanitizeSpokenText = true
        let spy = RequestSpy()
        let session = try! EngineSession(
            modules: EngineModules(stt: NullSTT(), tts: SpyTTS(spy: spy), audioOutput: NullAudioOutput()),
            policy: policy)
        let events = await session.events()

        await session.send(.speak(text: "**bold** and `code`", voice: nil, request: "r1"))
        _ = await collectSpeech(from: events, terminals: 1)
        #expect(await spy.texts == ["bold and code"])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func speechStateDoesNotHideAnActiveTurn() async {
        let session = try! EngineSession(
            modules: EngineModules(
                audio: NullAudioInput(), stt: NullSTT(),
                tts: SpyTTS(spy: RequestSpy()), audioOutput: NullAudioOutput()))
        let events = await session.events()
        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Array(repeating: Float(0.5), count: 16_000))
        await session.send(.speak(text: "hello", voice: nil, request: "r1"))

        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            let sawSpeechEnd = received.contains { if case .speechEnded = $0 { true } else { false } }
            if sawSpeechEnd, case .sessionState(.capturing) = event { break }
        }
        let started = received.firstIndex { if case .speechStarted = $0 { true } else { false } }
        let ended = received.firstIndex { if case .speechEnded = $0 { true } else { false } }
        if let started, let ended, started < ended {
            #expect(
                !received[(started + 1)..<ended].contains {
                    if case .sessionState(.idle) = $0 { true } else { false }
                })
        }
        #expect(received.last == .sessionState(.capturing))
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func stallProgressStopsAtTheTurnTerminal() async {
        var policy = SessionPolicy()
        policy.stallReportSeconds = 0.01
        policy.sttTimeoutSeconds = 0
        let session = try! EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: HoldingSTT()), policy: policy)
        let events = await session.events()
        await session.send(.startTurn(origin: .human))
        await session.pushAudio(Array(repeating: Float(0.5), count: 16_000))
        await session.send(.stopTurn)

        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            if case .turnProgress = event {
                await session.send(.cancelTurn(reason: .user))
            }
            if case .sessionState(.idle) = event,
                received.contains(where: { if case .turnCancelled = $0 { true } else { false } })
            {
                break
            }
        }
        guard
            let terminal = received.firstIndex(where: {
                if case .turnCancelled = $0 { true } else { false }
            })
        else {
            Issue.record("missing turn terminal")
            return
        }
        #expect(
            !received[(terminal + 1)...].contains {
                if case .turnProgress = $0 { true } else { false }
            })
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func synthesisAndPlaybackTimingAreSeparate() async {
        let output = RemediationOutput(gatesFinish: true)
        let session = try! EngineSession(
            modules: EngineModules(
                stt: NullSTT(), tts: SpyTTS(spy: RequestSpy()), audioOutput: output))
        let now = Mutex(ContinuousClock.now)
        await session.setSpeechTimingClock { now.withLock { $0 } }
        let events = await session.events()
        await session.send(.speak(text: "timed", voice: nil, request: "r1"))
        await output.waitForFinish()
        now.withLock { $0 = $0.advanced(by: .milliseconds(250)) }
        await output.releaseFinish()

        let received = await collectSpeech(from: events, terminals: 1)
        guard
            let ended = received.compactMap({ event -> TurnTiming? in
                if case .speechEnded(_, _, _, let timing) = event { return timing }
                return nil
            }).first
        else {
            Issue.record("missing speech terminal")
            return
        }
        #expect(ended.millis[.playback] == 250)
        #expect(ended.millis[.tts] == 0)
        await session.shutdown()
    }

    private func collectSpeech(
        from events: AsyncStream<EngineEvent>, terminals: Int
    ) async -> [EngineEvent] {
        var received: [EngineEvent] = []
        for await event in events {
            received.append(event)
            if received.filter({ if case .speechEnded = $0 { true } else { false } }).count >= terminals {
                break
            }
        }
        return received
    }
}

private struct HoldingSTT: STTEngine {
    let id = ModuleID(rawValue: "holding-stt")
    let capabilities = STTCapabilities(streaming: false, languages: nil, wantsSampleRate: 16_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { _ in }
    }
}

private actor RequestSpy {
    private(set) var texts: [String] = []
    private(set) var cancelled: Set<TTSRequestID> = []

    func record(text: String) { texts.append(text) }
    func cancel(_ id: TTSRequestID) { cancelled.insert(id) }
}

private struct SpyTTS: TTSEngine {
    let id = ModuleID(rawValue: "remediation-spy")
    let capabilities = TTSCapabilities(
        voices: [], streamingAudioOut: true, outputSampleRate: 16_000)
    let spy: RequestSpy

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await spy.record(text: request.text)
                continuation.yield(TTSChunk(samples: [0.1], sampleRate: 16_000))
                continuation.finish()
            }
        }
    }
    func cancel(_ id: TTSRequestID) async { await spy.cancel(id) }
}

private actor RemediationOutput: AudioOutput {
    private let failure: EngineFailure?
    private let finishGate: AsyncStream<Void>?
    private let finishContinuation: AsyncStream<Void>.Continuation?
    private let finishEvents: AsyncStream<Void>
    private let finishEventContinuation: AsyncStream<Void>.Continuation
    private(set) var beginCount = 0
    private(set) var stopCount = 0
    private(set) var finishEntered = false

    init(failure: EngineFailure? = nil, gatesFinish: Bool = false) {
        self.failure = failure
        if gatesFinish {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            finishGate = stream
            finishContinuation = continuation
        } else {
            finishGate = nil
            finishContinuation = nil
        }
        let (events, continuation) = AsyncStream<Void>.makeStream()
        finishEvents = events
        finishEventContinuation = continuation
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}
    func beginUtterance(sampleRate: Double) async throws(EngineFailure) { beginCount += 1 }
    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        if let failure { throw failure }
    }
    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        finishEntered = true
        finishEventContinuation.yield(())
        if let finishGate {
            for await _ in finishGate { break }
        }
        return .rendered(seconds: 0.001)
    }
    func flush() async -> Double { 0 }
    func stop() async {
        stopCount += 1
        finishContinuation?.finish()
    }
    func waitForFinish() async {
        for await _ in finishEvents { return }
    }

    func releaseFinish() {
        finishContinuation?.yield(())
        finishContinuation?.finish()
    }
}

/// The output's metering side, held outside the actor because `levelEvents()` is a synchronous
/// protocol requirement. Samples emitted with no live subscriber are buffered and replayed to the
/// next one, so a subscription that is established a scheduling hop late still observes them;
/// `finish()` drops the buffer, so one utterance's level can never be mistaken for the next one's.
private final class LevelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<AudioLevelSample>.Continuation?
    private var pending: [AudioLevelSample] = []
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var subscriptions = 0

    var subscribeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return subscriptions
    }

    func subscribe() -> AsyncStream<AudioLevelSample> {
        let (stream, continuation) = AsyncStream<AudioLevelSample>.makeStream()
        lock.lock()
        let superseded = self.continuation
        self.continuation = continuation
        subscriptions += 1
        let replay = pending
        pending.removeAll()
        let resumed = waiters
        waiters.removeAll()
        lock.unlock()
        superseded?.finish()
        for sample in replay { continuation.yield(sample) }
        for waiter in resumed.values { waiter.resume() }
        return stream
    }

    func emit(_ sample: AudioLevelSample) {
        lock.lock()
        let live = continuation
        if live == nil { pending.append(sample) }
        lock.unlock()
        live?.yield(sample)
    }

    func finish() {
        lock.lock()
        let live = continuation
        continuation = nil
        pending.removeAll()
        let resumed = waiters
        waiters.removeAll()
        lock.unlock()
        live?.finish()
        for waiter in resumed.values { waiter.resume() }
    }

    /// Resolves once a subscriber is live. `finish()` and cancellation both resolve every waiter,
    /// so a teardown that drains the speak runs cannot strand a caller here.
    func awaitSubscriber() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                lock.lock()
                if continuation != nil || Task.isCancelled {
                    lock.unlock()
                    waiter.resume()
                    return
                }
                waiters[id] = waiter
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let waiter = waiters.removeValue(forKey: id)
            lock.unlock()
            waiter?.resume()
        }
    }
}

/// A metering output built for the "queued behind a failure" case: the first utterance fails on
/// `enqueue` (which makes the session `stop()` the output and so finish the level stream), the
/// second plays and then parks in `finishUtterance` until released, so the second utterance's level
/// has a window in which to be observed rather than racing the session's idle teardown.
private actor MeteringOutput: AudioOutput {
    private let levels = LevelBox()
    private let hold = Gate()
    private(set) var beginCount = 0

    nonisolated var subscribeCount: Int { levels.subscribeCount }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func beginUtterance(sampleRate: Double) async throws(EngineFailure) {
        beginCount += 1
        hold.arm()
        // Wait for the session's subscription so "was this utterance metered?" is not a scheduling
        // race, then emit a level whose peak identifies the utterance.
        await levels.awaitSubscriber()
        levels.emit(AudioLevelSample(rms: 0.1 * Float(beginCount), peak: 0.2 * Float(beginCount)))
    }

    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        guard beginCount > 1 else {
            throw EngineFailure(
                module: .audioOutput, kind: .recoverable, code: "output-boom",
                message: "output failed")
        }
    }

    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        await hold.wait()
        return .rendered(seconds: 0.001)
    }

    func flush() async -> Double { 0 }
    func stop() async {
        levels.finish()
        hold.open()
    }
    func release() { hold.open() }
    nonisolated func levelEvents() -> AsyncStream<AudioLevelSample> { levels.subscribe() }
}

/// A one-shot gate that can be re-armed, used to hold an utterance open. `open()` resumes every
/// waiter, and so does cancellation, so a teardown that drains the speak runs cannot strand one.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = true
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func arm() {
        lock.lock()
        isOpen = false
        lock.unlock()
    }

    func open() {
        lock.lock()
        isOpen = true
        let resumed = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in resumed.values { waiter.resume() }
    }

    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                lock.lock()
                if isOpen || Task.isCancelled {
                    lock.unlock()
                    waiter.resume()
                    return
                }
                waiters[id] = waiter
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let waiter = waiters.removeValue(forKey: id)
            lock.unlock()
            waiter?.resume()
        }
    }
}
