import Foundation
import Testing

@testable import VikyEngineCore

struct FatalSpeechTests {
    @Test(.timeLimit(.minutes(1)), arguments: LiveStage.allCases)
    func endsTheLiveTurnOnceAndCancelsQueuedSpeech(_ stage: LiveStage) async throws {
        let tts = BreakableTTS()
        let session = try makeSession(
            audio: NullAudioInput(), stt: BreakableSTT(streaming: stage == .capturingLive), tts: tts)
        let events = await session.events()
        await session.send(.startTurn(origin: .human))
        await session.send(.speak(text: "first", voice: nil, request: "r1"))
        await session.send(.speak(text: "second", voice: nil, request: "r2", mode: .enqueue))
        await session.pushAudio(Array(repeating: Float(0.5), count: 16_000))

        var trace: [String] = []
        for await event in events {
            if let step = milestone(event) { trace.append(step) }
            if case .audioLevel(_, _, .capture) = event {
                if stage == .transcribing { await session.send(.stopTurn) }
                tts.fail("r1")
            }
        }

        #expect(
            trace == [
                "turn 1 started", "speech r1 started", "speech r1 failed", "turn 1 failed voice-dead",
                "engine voice-dead", "error", "speech r2 cancelled",
            ])
        #expect(await session.takeAudio(for: 1)?.count == 16_000)
    }

    @Test(.timeLimit(.minutes(1)))
    func waitsForAnOpeningMicrophoneBeforeEndingItsTurn() async throws {
        let input = HeldAudioInput(holding: .start)
        let tts = BreakableTTS()
        let session = try makeSession(audio: input, stt: BreakableSTT(streaming: false), tts: tts)
        let events = await session.events()
        let opening = Task { await session.send(.startTurn(origin: .human)) }
        await input.waitUntilHeld()
        await session.send(.speak(text: "first", voice: nil, request: "r1"))
        tts.fail("r1")

        let trace = await traceReleasing(input, whenSpeechEndsIn: events)
        await opening.value

        #expect(
            trace == [
                "speech r1 started", "speech r1 failed", "turn 1 started", "turn 1 failed voice-dead",
                "engine voice-dead", "error",
            ])
        #expect(await input.isOpen == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func leavesATurnAlreadyFailingWithItsOwnTerminal() async throws {
        let input = HeldAudioInput(holding: .stop)
        let stt = BreakableSTT(streaming: true)
        let tts = BreakableTTS()
        let session = try makeSession(audio: input, stt: stt, tts: tts)
        let events = await session.events()
        await session.send(.startTurn(origin: .human))
        await session.send(.speak(text: "first", voice: nil, request: "r1"))
        stt.fail()
        await input.waitUntilHeld()
        tts.fail("r1")

        let trace = await traceReleasing(input, whenSpeechEndsIn: events)

        #expect(
            trace == [
                "turn 1 started", "speech r1 started", "speech r1 failed", "turn 1 failed decoder-dead",
                "engine voice-dead", "error",
            ])
    }

    @Test(.timeLimit(.minutes(1)))
    func leavesAShutdownInProgressToEndTheTurn() async throws {
        let input = HeldAudioInput(holding: .stop)
        let tts = BreakableTTS()
        let session = try makeSession(audio: input, stt: BreakableSTT(streaming: false), tts: tts)
        let events = await session.events()
        await session.send(.startTurn(origin: .human))
        await session.send(.speak(text: "first", voice: nil, request: "r1"))
        let closing = Task { await session.shutdown() }
        await input.waitUntilHeld()
        tts.fail("r1")

        let trace = await traceReleasing(input, whenSpeechEndsIn: events)
        await closing.value

        #expect(
            trace == ["turn 1 started", "speech r1 started", "speech r1 failed", "turn 1 cancelled"])
    }

    @Test(.timeLimit(.minutes(1)))
    func fromAnInterruptedRequestLeavesTheSessionRunning() async throws {
        let session = try makeSession(
            audio: NullAudioInput(), stt: BreakableSTT(streaming: false), tts: BreakableTTS())
        let events = await session.events()
        await session.send(.startTurn(origin: .human))
        await session.send(.speak(text: "first", voice: nil, request: "r1"))
        await session.send(.speak(text: "second", voice: nil, request: "r2"))
        await session.shutdown()

        var trace: [String] = []
        for await event in events {
            if let step = milestone(event) { trace.append(step) }
        }

        #expect(
            trace == [
                "turn 1 started", "speech r1 started", "speech r1 cancelled", "speech r2 started",
                "turn 1 cancelled", "speech r2 cancelled",
            ])
    }

    private func makeSession(
        audio: any AudioInput, stt: BreakableSTT, tts: BreakableTTS
    ) throws -> EngineSession {
        var policy = SessionPolicy()
        policy.sttTimeoutSeconds = 0
        policy.retainTakeAudio = true
        return try EngineSession(
            modules: EngineModules(audio: audio, stt: stt, tts: tts, audioOutput: NullAudioOutput()),
            policy: policy)
    }

    private func traceReleasing(
        _ input: HeldAudioInput, whenSpeechEndsIn events: AsyncStream<EngineEvent>
    ) async -> [String] {
        var trace: [String] = []
        for await event in events {
            if let step = milestone(event) { trace.append(step) }
            if case .speechEnded = event { await input.release() }
        }
        return trace
    }

    private func milestone(_ event: EngineEvent) -> String? {
        switch event {
        case .turnStarted(let turn, _): "turn \(turn.rawValue) started"
        case .turnCompleted(let turn, _, _): "turn \(turn.rawValue) completed"
        case .turnFailed(let turn, let failure, _): "turn \(turn.rawValue) failed \(failure.code)"
        case .turnCancelled(let turn, _, _): "turn \(turn.rawValue) cancelled"
        case .speechStarted(let request, _): "speech \(request.rawValue) started"
        case .speechEnded(let request, .finished, _, _): "speech \(request.rawValue) finished"
        case .speechEnded(let request, .cancelled, _, _): "speech \(request.rawValue) cancelled"
        case .speechEnded(let request, .failed, _, _): "speech \(request.rawValue) failed"
        case .engineError(let failure): "engine \(failure.code)"
        case .sessionState(.error): "error"
        default: nil
        }
    }
}

enum LiveStage: CaseIterable, Sendable {
    case capturing, capturingLive, transcribing
}

private final class BreakableTTS: TTSEngine, @unchecked Sendable {
    let id = ModuleID(rawValue: "breakable-tts")
    let capabilities = TTSCapabilities(voices: [], streamingAudioOut: true, outputSampleRate: 16_000)
    private let lock = NSLock()
    private var speaking: [TTSRequestID: AsyncThrowingStream<TTSChunk, Error>.Continuation] = [:]
    private var broken: Set<TTSRequestID> = []
    private let failure = EngineFailure(
        module: .tts, kind: .fatal, code: "voice-dead", message: "the voice cannot be rebuilt")

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { chunks in
            chunks.yield(TTSChunk(samples: [0.1], sampleRate: 16_000))
            let isBroken = lock.withLock {
                speaking[request.id] = chunks
                return broken.contains(request.id)
            }
            if isBroken { chunks.finish(throwing: failure) }
        }
    }

    func cancel(_ id: TTSRequestID) async { fail(id) }

    func fail(_ id: TTSRequestID) {
        let chunks = lock.withLock {
            broken.insert(id)
            return speaking[id]
        }
        chunks?.finish(throwing: failure)
    }
}

private final class BreakableSTT: STTEngine, @unchecked Sendable {
    let id = ModuleID(rawValue: "breakable-stt")
    let capabilities: STTCapabilities
    private let lock = NSLock()
    private var listening: AsyncThrowingStream<STTResult, Error>.Continuation?
    private var isBroken = false
    private let failure = EngineFailure(
        module: .stt, kind: .fatal, code: "decoder-dead", message: "the decoder cannot be rebuilt")

    init(streaming: Bool) {
        capabilities = STTCapabilities(streaming: streaming, wantsSampleRate: 16_000)
    }

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { results in
            let failsAtOnce = lock.withLock {
                listening = results
                return isBroken
            }
            if failsAtOnce { results.finish(throwing: failure) }
        }
    }

    func fail() {
        let results = lock.withLock {
            isBroken = true
            return listening
        }
        results?.finish(throwing: failure)
    }
}

private actor HeldAudioInput: AudioInput {
    enum Call { case start, stop }

    private var callToHold: Call?
    private var heldCall: CheckedContinuation<Void, Never>?
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var chunks: AsyncStream<AudioChunk>.Continuation?

    var isOpen: Bool { chunks != nil }

    init(holding call: Call) {
        callToHold = call
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}
    func push(_ samples: [Float]) async -> Bool { true }

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        await holdIfNeeded(.start)
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        chunks = continuation
        return stream
    }

    func stop() async {
        chunks?.finish()
        chunks = nil
        await holdIfNeeded(.stop)
    }

    func waitUntilHeld() async {
        guard heldCall == nil else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func release() {
        heldCall?.resume()
        heldCall = nil
    }

    private func holdIfNeeded(_ call: Call) async {
        guard callToHold == call else { return }
        callToHold = nil
        await withCheckedContinuation { continuation in
            heldCall = continuation
            for arrival in arrivals { arrival.resume() }
            arrivals.removeAll()
        }
    }
}
