import Foundation
import Synchronization
import Testing
import VikyEngineAppleSupport
import VikyEngineCore

@testable import VikyRustCore

struct SpeechRealtimeTests {
    private static let rustCoreBackend = RealtimeSpeechBackend(
        name: "VikyRustCore",
        synthesize: synthesizeRustCore)

    @Sendable
    private static func synthesizeRustCore(_ call: RealtimeSpeechCall) async throws {
        let onMismatch: (@Sendable (CloudRealtimeTranscriptMismatch) -> Void)? =
            call.onMismatch.map { handler in
                { @Sendable mismatch in
                    handler(
                        RealtimeSpeechTranscriptNote(
                            expectedWords: mismatch.expectedWords,
                            spokenWords: mismatch.spokenWords,
                            expectedCharacters: mismatch.expectedCharacters,
                            spokenCharacters: mismatch.spokenCharacters,
                            logLine: mismatch.logLine))
                }
            }
        let speech = CloudSpeech(
            provider: .openAI, model: call.model, voice: call.voice, style: call.style, apiKey: call.apiKey)
        let stream = speech.frames(
            TTSRequest(id: "rt", text: call.text),
            send: { _, _ in
                Issue.record("HTTP send was called for a Realtime model")
                return Data()
            },
            stream: { _, _ in
                Issue.record("HTTP stream was called for a Realtime model")
                throw CancellationError()
            },
            connectRealtime: call.connect,
            realtimeTimeout: call.timeout,
            onTranscriptMismatch: onMismatch)
        for try await chunk in stream { call.yield(chunk) }
        try Task.checkCancellation()
    }

    @Test(.timeLimit(.minutes(1)))
    func speechModelStillRoutesToHTTPAndDoesNotOpenRealtimeSocket() async throws {
        let httpCalled = Mutex(false)
        let wsCalled = Mutex(false)
        let speech = CloudSpeech(provider: .openAI, model: "gpt-4o-mini-tts", voice: "marin", apiKey: "sk-test")
        let stream = speech.frames(
            TTSRequest(id: "http", text: "hello"),
            send: { _, _ in Data() },
            stream: { request, _ in
                httpCalled.withLock { $0 = true }
                #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/speech")
                let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
                continuation.yield(MP3XingFixtures.all[0].data)
                continuation.finish()
                return CloudHTTPStream(contentType: "audio/mpeg", chunks: chunks)
            },
            connectRealtime: { request in
                wsCalled.withLock { $0 = true }
                return RealtimeConnection.open(request)
            })
        var emitted = 0
        for try await chunk in stream { emitted += chunk.samples.count }
        #expect(httpCalled.withLock { $0 } == true)
        #expect(wsCalled.withLock { $0 } == false)
        #expect(emitted > 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudSpeechRealtimeStreamsExactTextAndClosesSocket() async throws {
        try await OpenAIRealtimeTTSContract.verifySessionSetupExactTextAndStreamingParity(
            backend: Self.rustCoreBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudSpeechRealtimeLogsTranscriptMismatchWithoutTextOrReplay() async throws {
        try await OpenAIRealtimeTTSContract.verifyTranscriptMismatchLogsOnceWithoutTextAndDoesNotReplay(
            backend: Self.rustCoreBackend)
    }

    @Test func cloudRealtimeSplitterHandlesUnspacedScriptsAndCombinedCharacters() {
        OpenAIRealtimeTTSContract.verifyUnspacedAndCombinedCharacterSplitting(
            name: "CloudRealtimeSpeech",
            split: { text, limit in CloudRealtimeSpeech.splitIntoSegments(text, limit: limit) })
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudSpeechRealtimeSplitsLongTextAtSentenceEndsOnOneConnection() async throws {
        try await OpenAIRealtimeTTSContract.verifyLongTextSplitsAtSentenceEndsOnOneConnection(
            backend: Self.rustCoreBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudSpeechRealtimeMapsHandshakeRejectionsLikeSpeechHTTP() async throws {
        try await OpenAIRealtimeTTSContract.verifyHandshakeRejectionErrors(
            backend: Self.rustCoreBackend,
            referenceStatusFailure: { status, retryAfter, endpoint in
                CloudSpeechHTTP.statusFailure(
                    status: status, body: Data(), retryAfter: retryAfter, endpoint: endpoint, requestBytes: 0)
            })
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudSpeechRealtimeMapsWebSocketErrorsLikeSpeechHTTP() async throws {
        try await OpenAIRealtimeTTSContract.verifyWebSocketProviderErrors(backend: Self.rustCoreBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudSpeechRealtimeMapsOfflineAndDroppedConnectionsLikeSpeechHTTP() async throws {
        try await OpenAIRealtimeTTSContract.verifyOfflineAndDroppedConnections(backend: Self.rustCoreBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudSpeechRealtimeTimeoutIsTotalBeforeFirstSoundAndStallAfterFirstSound() async throws {
        try await OpenAIRealtimeTTSContract.verifyTimeoutTotalBeforeFirstSoundAndStallAfterFirstSound(
            backend: Self.rustCoreBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudSpeechRealtimeCancelsAndClosesSocketAtEveryStage() async throws {
        try await OpenAIRealtimeTTSContract.verifyCancelAtEveryStageClosesSocket(
            backend: Self.rustCoreBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func rustSpeechSessionStreamsRealtimeAudioEmitsLevelsAndOpensBeforeDone() async throws {
        let (pcm1, _) = OpenAIRealtimeTTSContract.pcm16LE(frames: 8_000, phaseOffset: 0)
        let (pcm2, _) = OpenAIRealtimeTTSContract.pcm16LE(frames: 4_000, phaseOffset: 8_000)
        let releaseSecond = AsyncGate()
        let serverDone = Mutex(false)
        let clientClosed = AsyncGate()

        let server = try LocalRealtimeSpeechServer(
            onConnectionClosed: { _ in clientClosed.signal() },
            handler: { _, frames, socket in
                for await raw in frames {
                    let type = OpenAIRealtimeTTSContract.parseJSON(raw)["type"] as? String ?? ""
                    if type == "session.update" {
                        socket.sendJSON(["type": "session.updated"])
                    } else if type == "response.create" {
                        socket.sendJSON(["type": "response.created", "response": ["id": "resp_s1"]])
                        socket.sendJSON([
                            "type": "response.output_audio.delta",
                            "response_id": "resp_s1",
                            "delta": pcm1.base64EncodedString(),
                        ])
                        await releaseSecond.wait()
                        socket.sendJSON([
                            "type": "response.output_audio.delta",
                            "response_id": "resp_s1",
                            "delta": pcm2.base64EncodedString(),
                        ])
                        socket.sendJSON([
                            "type": "response.output_audio_transcript.done",
                            "response_id": "resp_s1",
                            "transcript": "Hello from Realtime.",
                        ])
                        serverDone.withLock { $0 = true }
                        socket.sendJSON([
                            "type": "response.done",
                            "response": ["id": "resp_s1", "status": "completed"],
                        ])
                    }
                }
            })
        defer { server.stop() }
        let wsURL = try await server.start()

        let output = RealtimeRecordingOutput()
        let session = try RustSpeechSession(
            output: output,
            policy: SessionPolicy(),
            send: CloudSpeech.sendOnce,
            stream: CloudSpeech.streamOnce,
            connectRealtime: OpenAIRealtimeTTSContract.redirectedConnector(to: wsURL))
        let events = await session.events()
        let adapter = SpeechAdapter.cloud(
            CloudSpeech(provider: .openAI, model: "gpt-realtime-2.1-mini", voice: "marin", apiKey: "sk-test"))
        let ticket = try await session.speak(
            TTSRequest(id: "rt-live", text: "Hello from Realtime."), using: adapter)

        try await ticket.opened()
        #expect(serverDone.withLock { $0 } == false)
        releaseSecond.signal()

        let outcome = await ticket.ended()
        await clientClosed.wait()
        await session.shutdown()

        #expect(outcome.reason == .finished)
        #expect(await output.recordedSamples.count == 12_000)
        #expect(server.activeConnections == 0)

        var openedRates: [Double] = []
        var sawLevel = false
        for await event in events {
            switch event {
            case .outputOpened(_, let rate):
                openedRates.append(rate)
            case .level:
                sawLevel = true
            default:
                break
            }
        }
        #expect(openedRates == [24_000])
        #expect(sawLevel)
    }

    @Test(.timeLimit(.minutes(1)))
    func rustSpeechSessionQueuesBackToBackRealtimeUtterancesInOrderWithNoIdleSocket() async throws {
        let receivedTexts = Mutex<[String]>([])
        let closedCount = Mutex(0)
        let bothClosed = AsyncGate()

        let server = try LocalRealtimeSpeechServer(
            onConnectionClosed: { _ in
                let total = closedCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if total == 2 { bothClosed.signal() }
            },
            handler: { id, frames, socket in
                for await raw in frames {
                    let event = OpenAIRealtimeTTSContract.parseJSON(raw)
                    let type = event["type"] as? String ?? ""
                    if type == "session.update" {
                        socket.sendJSON(["type": "session.updated"])
                    } else if type == "response.create" {
                        let response = event["response"] as? [String: Any]
                        let input = (response?["input"] as? [[String: Any]])?.first
                        let content = (input?["content"] as? [[String: Any]])?.first
                        let text = content?["text"] as? String ?? ""
                        receivedTexts.withLock { $0.append(text) }
                        let (pcm, _) = OpenAIRealtimeTTSContract.pcm16LE(frames: 4_800, phaseOffset: id * 1_000)
                        socket.sendJSON(["type": "response.created", "response": ["id": "resp_\(id)"]])
                        socket.sendJSON([
                            "type": "response.output_audio.delta",
                            "response_id": "resp_\(id)",
                            "delta": pcm.base64EncodedString(),
                        ])
                        socket.sendJSON([
                            "type": "response.output_audio_transcript.done",
                            "response_id": "resp_\(id)",
                            "transcript": text,
                        ])
                        socket.sendJSON([
                            "type": "response.done",
                            "response": ["id": "resp_\(id)", "status": "completed"],
                        ])
                    }
                }
            })
        defer { server.stop() }
        let wsURL = try await server.start()

        let output = RealtimeRecordingOutput()
        let session = try RustSpeechSession(
            output: output,
            policy: SessionPolicy(),
            send: CloudSpeech.sendOnce,
            stream: CloudSpeech.streamOnce,
            connectRealtime: OpenAIRealtimeTTSContract.redirectedConnector(to: wsURL))
        let adapter = SpeechAdapter.cloud(
            CloudSpeech(provider: .openAI, model: "gpt-realtime-2.1-mini", voice: "cedar", apiKey: "sk-test"))

        let first = try await session.speak(
            TTSRequest(id: "q1", text: "First queued line."), using: adapter, mode: .enqueue)
        let second = try await session.speak(
            TTSRequest(id: "q2", text: "Second queued line."), using: adapter, mode: .enqueue)

        #expect(first.ahead == 0)
        #expect(second.ahead == 1)
        #expect(await first.ended().reason == .finished)
        #expect(await second.ended().reason == .finished)
        await bothClosed.wait()
        await session.shutdown()

        #expect(receivedTexts.withLock { $0 } == ["First queued line.", "Second queued line."])
        #expect(server.connectionCount == 2)
        #expect(server.activeConnections == 0)
        #expect(await output.recordedSamples.count == 9_600)
    }

    @Test(.timeLimit(.minutes(1)))
    func rustSpeechSessionCancelMidRealtimeStreamFlushesOutputAndClosesSocket() async throws {
        let (pcm, _) = OpenAIRealtimeTTSContract.pcm16LE(frames: 8_000)
        let clientClosed = AsyncGate()

        let server = try LocalRealtimeSpeechServer(
            onConnectionClosed: { _ in clientClosed.signal() },
            handler: { _, frames, socket in
                for await raw in frames {
                    let type = OpenAIRealtimeTTSContract.parseJSON(raw)["type"] as? String ?? ""
                    if type == "session.update" {
                        socket.sendJSON(["type": "session.updated"])
                    } else if type == "response.create" {
                        socket.sendJSON(["type": "response.created", "response": ["id": "resp_c"]])
                        socket.sendJSON([
                            "type": "response.output_audio.delta",
                            "response_id": "resp_c",
                            "delta": pcm.base64EncodedString(),
                        ])
                        return
                    }
                }
            })
        defer { server.stop() }
        let wsURL = try await server.start()

        let output = RealtimeRecordingOutput()
        let session = try RustSpeechSession(
            output: output,
            policy: SessionPolicy(),
            send: CloudSpeech.sendOnce,
            stream: CloudSpeech.streamOnce,
            connectRealtime: OpenAIRealtimeTTSContract.redirectedConnector(to: wsURL))
        let adapter = SpeechAdapter.cloud(
            CloudSpeech(provider: .openAI, model: "gpt-realtime-2.1-mini", voice: "marin", apiKey: "sk-test"))

        let ticket = try await session.speak(
            TTSRequest(id: "rt-cancel", text: "Stop me mid stream."), using: adapter)
        try await ticket.opened()
        await session.cancel("rt-cancel")

        #expect(await ticket.ended().reason == .cancelled)
        await clientClosed.wait()
        #expect(await output.events.contains("flush"))
        #expect(server.activeConnections == 0)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func rustSpeechSessionSurfacesRealtimeAuthErrorIdenticallyToSpeechHTTP() async throws {
        let server = try LocalHTTPRejectionServer(statusLine: "401 Unauthorized")
        defer { server.stop() }
        let url = try await server.start()

        let output = RealtimeRecordingOutput()
        let session = try RustSpeechSession(
            output: output,
            policy: SessionPolicy(),
            send: CloudSpeech.sendOnce,
            stream: CloudSpeech.streamOnce,
            connectRealtime: OpenAIRealtimeTTSContract.redirectedConnector(to: url))
        let adapter = SpeechAdapter.cloud(
            CloudSpeech(provider: .openAI, model: "gpt-realtime-2.1-mini", voice: "marin", apiKey: "sk-bad"))

        let ticket = try await session.speak(
            TTSRequest(id: "rt-auth", text: "Hello."), using: adapter)
        let outcome = await ticket.ended()
        #expect(await output.events.isEmpty)
        await session.shutdown()

        guard case .failed(let failure) = outcome.reason else {
            Issue.record("expected auth failure")
            return
        }
        #expect(failure.code == "http-401")
        #expect(failure.retryable == false)
        #expect(failure.message == "wss://api.openai.com/v1/realtime rejected the API key (HTTP 401)")
    }
}

private actor RealtimeRecordingOutput: AudioOutput {
    private(set) var events: [String] = []
    private(set) var recordedSamples: [Float] = []
    private let levelContinuation = Mutex<AsyncStream<AudioLevelSample>.Continuation?>(nil)

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    nonisolated func levelEvents() -> AsyncStream<AudioLevelSample> {
        let (stream, continuation) = AsyncStream<AudioLevelSample>.makeStream()
        levelContinuation.withLock { $0 = continuation }
        return stream
    }

    func beginUtterance(sampleRate: Double) async throws(EngineFailure) {
        events.append("open")
    }

    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        events.append("enqueue")
        recordedSamples.append(contentsOf: samples)
        let peak = samples.map { abs($0) }.max() ?? 0
        levelContinuation.withLock { $0 }?.yield(AudioLevelSample(rms: peak * 0.707, peak: peak))
    }

    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        events.append("finish")
        levelContinuation.withLock { $0 }?.finish()
        return .rendered(seconds: Double(recordedSamples.count) / 24_000)
    }

    func flush() async -> Double {
        events.append("flush")
        levelContinuation.withLock { $0 }?.finish()
        return Double(recordedSamples.count) / 24_000
    }

    func stop() async {
        events.append("stop")
        levelContinuation.withLock { $0 }?.finish()
    }
}
