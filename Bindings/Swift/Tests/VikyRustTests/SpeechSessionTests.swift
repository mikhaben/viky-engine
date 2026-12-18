import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyRustCore

struct SpeechSessionTests {
    @Test(.timeLimit(.minutes(1)))
    func eachQueuedRequestIsSpokenByTheProviderItWasGiven() async throws {
        let output = ScriptedOutput()
        let local = ScriptedVoice(.speaks([chunk(frames: 2, rate: 24_000)]))
        let remote = ScriptedVoice(.speaks([chunk(frames: 3, rate: 16_000), chunk(frames: 4, rate: 16_000)]))
        let session = try RustSpeechSession(output: output)

        let first = try await session.speak(request("a"), using: .engine(local), mode: .enqueue)
        let second = try await session.speak(request("b"), using: .engine(remote), mode: .enqueue)
        #expect(first.ahead == 0)
        #expect(second.ahead == 1)
        #expect(await first.ended().reason == .finished)
        #expect(await second.ended().reason == .finished)

        #expect(local.texts == ["text of a"])
        #expect(remote.texts == ["text of b"])
        #expect(
            await output.log == [
                "open 24000.0", "enqueue 2", "finish", "open 16000.0", "enqueue 3", "enqueue 4", "finish",
            ])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingDuringADelayedOpenFlushesItBeforeTheNextRequestOpens() async throws {
        let opening = Settlement<Void>()
        let output = ScriptedOutput(openGate: opening)
        let voice = ScriptedVoice(.speaks([chunk(frames: 2)]))
        let session = try RustSpeechSession(output: output)

        let cut = try await session.speak(request("a"), using: .engine(voice), mode: .enqueue)
        await output.openEntered.value
        let next = try await session.speak(request("b"), using: .engine(voice), mode: .enqueue)
        await session.cancel("a")
        opening.settle(())

        let refusal = await #expect(throws: EngineFailure.self) { try await cut.opened() }
        #expect(refusal?.code == "tts-cancelled")
        #expect(await cut.ended().reason == .cancelled)
        try await next.opened()
        #expect(await next.ended().reason == .finished)
        #expect(
            await output.log == ["open 24000.0", "flush", "open 24000.0", "enqueue 2", "finish"])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aDeviceFailureAfterOpeningEndsTheRequestAndStopsTheDevice() async throws {
        let failure = outputFailure("device-gone")
        let output = ScriptedOutput(enqueueFailure: failure)
        let voice = ScriptedVoice(.speaks([chunk(frames: 2)]))
        let session = try RustSpeechSession(output: output)

        let ticket = try await session.speak(request("a"), using: .engine(voice))
        try await ticket.opened()
        #expect(await ticket.ended().reason == .failed(failure: failure))
        #expect(await output.log == ["open 24000.0", "enqueue 2", "flush", "stop", "stopped"])
        await session.shutdown()
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            (chunks: [], code: "audio-output-no-utterance", log: []),
            (
                chunks: [chunk(frames: 2, rate: 24_000), chunk(frames: 2, rate: 48_000)],
                code: "audio-output-rate-mismatch",
                log: ["open 24000.0", "enqueue 2", "flush", "stop", "stopped"]
            ),
        ] as [(chunks: [TTSChunk], code: String, log: [String])]
    )
    func unplayableSpeechFailsWithItsReason(
        _ expected: (chunks: [TTSChunk], code: String, log: [String])
    ) async throws {
        let output = ScriptedOutput()
        let session = try RustSpeechSession(output: output)
        let ticket = try await session.speak(
            request("a"), using: .engine(ScriptedVoice(.speaks(expected.chunks))))

        #expect(await failureCode(of: ticket) == expected.code)
        #expect(await output.log == expected.log)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingDoesNotWaitForAProviderThatWillNotStop() async throws {
        let neverStops = Settlement<Void>()
        let stuck = ScriptedVoice(.stalls(untilCancelReturns: neverStops))
        let session = try RustSpeechSession(output: ScriptedOutput())

        let cut = try await session.speak(request("a"), using: .engine(stuck))
        await session.cancel("a")
        #expect(await cut.ended().reason == .cancelled)

        let reused = try await session.speak(
            request("a"), using: .engine(ScriptedVoice(.speaks([chunk(frames: 2)]))))
        #expect(await reused.ended().reason == .finished)
        neverStops.settle(())
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aReusedRequestIDReachesTheProviderAsADifferentAttempt() async throws {
        let voice = ScriptedVoice(.speaks([chunk(frames: 2)]))
        let session = try RustSpeechSession(output: ScriptedOutput())
        for _ in 0..<2 {
            let ticket = try await session.speak(request("a"), using: .engine(voice))
            #expect(ticket.request == "a")
            #expect(await ticket.ended().reason == .finished)
        }
        #expect(Set(voice.attempts).count == 2)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusedRequestThrowsAndLeavesNoEvent() async throws {
        var policy = SessionPolicy()
        policy.speechQueueLimit = 1
        let session = try RustSpeechSession(output: ScriptedOutput(), policy: policy)
        let events = await session.events()
        let voice = ScriptedVoice(.speaks([chunk(frames: 2)]))
        await session.holdForCapture()
        let first = try await session.speak(request("a"), using: .engine(voice), mode: .enqueue)
        let second = try await session.speak(request("b"), using: .engine(voice), mode: .enqueue)
        #expect(first.ahead == 1)
        #expect(second.ahead == 2)

        for (id, code) in [("a", "speech-request-duplicate"), ("c", "speech-queue-full")] {
            let refusal = await #expect(throws: EngineFailure.self) {
                try await session.speak(request(id), using: .engine(voice), mode: .enqueue)
            }
            #expect(refusal?.code == code)
        }
        await session.shutdown()
        #expect(
            await trace(of: events) == [
                "scheduled a 1", "scheduled b 2", "ended a cancelled", "ended b cancelled",
            ])
        #expect(voice.attempts.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownWaitsForTheDeviceToStop() async throws {
        let stopping = Settlement<Void>()
        let output = ScriptedOutput(stopGate: stopping)
        let session = try RustSpeechSession(output: output)

        let shutdown = Task {
            await session.shutdown()
            await output.note("shutdown returned")
        }
        await output.stopEntered.value
        #expect(await trace(of: session.events()).isEmpty)
        stopping.settle(())
        await shutdown.value
        #expect(await output.log == ["stop", "stopped", "shutdown returned"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aRenderedFrameSeenAfterPlaybackIsReportedBeforeTheRequestEnds() async throws {
        let rendered = Settlement<Bool>()
        let output = ScriptedOutput()
        let session = try observedSession(output: output) { await rendered.value }
        let events = await session.events()

        let ticket = try await session.speak(
            request("a"), using: .engine(ScriptedVoice(.speaks([chunk(frames: 2)]))))
        await output.finishEntered.value
        rendered.settle(true)
        #expect(await ticket.ended().reason == .finished)
        await session.shutdown()

        #expect(
            await trace(of: events) == [
                "scheduled a 0", "speaking true", "started a", "opened a", "rendered a", "ended a finished",
                "speaking false",
            ])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func playedSpeechWithoutAnObservedFrameClaimsNone(observes: Bool) async throws {
        let output = ScriptedOutput()
        let session = try observedSession(output: output, through: observes ? { @Sendable in false } : nil)
        let events = await session.events()

        let ticket = try await session.speak(
            request("a"), using: .engine(ScriptedVoice(.speaks([chunk(frames: 2)]))))
        let outcome = await ticket.ended()
        #expect(outcome.playedSeconds > 0)
        await session.shutdown()
        #expect(await trace(of: events).contains("rendered a") == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aProviderErrorIsReportedWithoutTheRequestItCarries() async throws {
        let keyedURL = try #require(URL(string: "https://127.0.0.1/speech?key=planted-fake-key"))
        let error = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: keyedURL])
        let session = try RustSpeechSession(output: ScriptedOutput())
        let ticket = try await session.speak(request("a"), using: .engine(ScriptedVoice(.fails(error))))

        guard case .failed(let failure) = await ticket.ended().reason else {
            Issue.record("the request did not fail")
            return
        }
        #expect(failure.code == "tts-failed")
        #expect(failure.underlying == "\(NSURLErrorDomain) \(URLError.Code.timedOut.rawValue)")
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func releasingTheSessionEndsARequestThatNeverStarted() async throws {
        let ticket = try await heldTicket()
        #expect(await ticket.ended().reason == .cancelled)
    }

    private func heldTicket() async throws -> SpeechTicket {
        let session = try RustSpeechSession(output: ScriptedOutput())
        await session.holdForCapture()
        return try await session.speak(request("a"), using: .engine(ScriptedVoice(.speaks([]))))
    }
}

private func observedSession(
    output: ScriptedOutput, through observation: RenderObservation?
) throws(EngineFailure) -> RustSpeechSession {
    try RustSpeechSession(
        output: output, policy: SessionPolicy(), send: CloudSpeech.sendOnce,
        openUtterance: { (sampleRate: Double) async throws(EngineFailure) -> RenderObservation? in
            try await output.beginUtterance(sampleRate: sampleRate)
            return observation
        })
}

private func request(_ id: String) -> TTSRequest {
    TTSRequest(id: TTSRequestID(rawValue: id), text: "text of \(id)")
}

private func chunk(frames: Int, rate: Double = 24_000) -> TTSChunk {
    TTSChunk(samples: [Float](repeating: 0.5, count: frames), sampleRate: rate)
}

private func outputFailure(_ code: String) -> EngineFailure {
    EngineFailure(module: .audioOutput, kind: .recoverable, code: code, message: "the test output refused")
}

private func failureCode(of ticket: SpeechTicket) async -> String? {
    if case .failed(let failure) = await ticket.ended().reason { failure.code } else { nil }
}

private func trace(of events: AsyncStream<SpeechSessionEvent>) async -> [String] {
    var trace: [String] = []
    for await event in events { trace.append(describe(event)) }
    return trace
}

private func describe(_ event: SpeechSessionEvent) -> String {
    switch event {
    case .speaking(let isSpeaking): "speaking \(isSpeaking)"
    case .scheduled(let request, let ahead): "scheduled \(request.rawValue) \(ahead)"
    case .started(let request, _): "started \(request.rawValue)"
    case .outputOpened(let request, _): "opened \(request.rawValue)"
    case .firstFrameRendered(let request): "rendered \(request.rawValue)"
    case .level: "level"
    case .ended(let request, let outcome):
        switch outcome.reason {
        case .finished: "ended \(request.rawValue) finished"
        case .cancelled: "ended \(request.rawValue) cancelled"
        case .failed(let failure): "ended \(request.rawValue) \(failure.code)"
        }
    case .failed(let failure): "failed \(failure.code)"
    }
}

private actor ScriptedOutput: AudioOutput {
    nonisolated let openEntered = Settlement<Void>()
    nonisolated let finishEntered = Settlement<Void>()
    nonisolated let stopEntered = Settlement<Void>()
    private(set) var log: [String] = []

    private let openGate: Settlement<Void>?
    private let stopGate: Settlement<Void>?
    private let enqueueFailure: EngineFailure?

    init(
        openGate: Settlement<Void>? = nil, stopGate: Settlement<Void>? = nil,
        enqueueFailure: EngineFailure? = nil
    ) {
        self.openGate = openGate
        self.stopGate = stopGate
        self.enqueueFailure = enqueueFailure
    }

    func note(_ entry: String) {
        log.append(entry)
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }

    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func beginUtterance(sampleRate: Double) async throws(EngineFailure) {
        log.append("open \(sampleRate)")
        openEntered.settle(())
        await openGate?.value
    }

    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        log.append("enqueue \(samples.count)")
        if let enqueueFailure { throw enqueueFailure }
    }

    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        log.append("finish")
        finishEntered.settle(())
        return .rendered(seconds: 1)
    }

    func flush() async -> Double {
        log.append("flush")
        return 0
    }

    func stop() async {
        log.append("stop")
        stopEntered.settle(())
        await stopGate?.value
        log.append("stopped")
    }
}

private final class ScriptedVoice: TTSEngine {
    enum Script: Sendable {
        case speaks([TTSChunk])
        case fails(any Error)
        case stalls(untilCancelReturns: Settlement<Void>)
    }

    let id = ModuleID(rawValue: "scripted-voice")
    let capabilities = TTSCapabilities(voices: [], streamingAudioOut: true, outputSampleRate: 24_000)

    private let script: Script
    private let requests = Mutex<[TTSRequest]>([])

    var attempts: [TTSRequestID] { requests.withLock { $0.map(\.id) } }
    var texts: [String] { requests.withLock { $0.map(\.text) } }

    init(_ script: Script) {
        self.script = script
    }

    func isAvailable() async -> Bool { true }

    func prepare() async throws(EngineFailure) {}

    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        requests.withLock { $0.append(request) }
        let (stream, continuation) = AsyncThrowingStream<TTSChunk, Error>.makeStream()
        switch script {
        case .speaks(let chunks):
            for chunk in chunks { continuation.yield(chunk) }
            continuation.finish()
        case .fails(let error):
            continuation.finish(throwing: error)
        case .stalls(let release):
            Task {
                await release.value
                continuation.finish()
            }
        }
        return stream
    }

    func cancel(_ id: TTSRequestID) async {
        if case .stalls(let release) = script { await release.value }
    }
}
