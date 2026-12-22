import Foundation
import Synchronization
import Testing
import VikyEngineAppleSupport
import VikyEngineCore

@testable import VikyEngineAppleCloudTTS

struct OpenAIRealtimeTTSTests {
    private static let appleBackend = RealtimeSpeechBackend(
        name: "OpenAISpeechTTSEngine",
        synthesize: synthesizeApple)

    @Sendable
    private static func synthesizeApple(_ call: RealtimeSpeechCall) async throws {
        let onMismatch: (@Sendable (OpenAIRealtimeTranscriptMismatch) -> Void)? =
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
        let engine = OpenAISpeechTTSEngine(
            apiKey: call.apiKey,
            model: call.model,
            voice: call.voice,
            style: call.style,
            stream: { _, _ in
                Issue.record("HTTP /v1/audio/speech was called for a Realtime model")
                throw CancellationError()
            },
            connectRealtime: call.connect,
            realtimeTimeout: call.timeout,
            onTranscriptMismatch: onMismatch)
        for try await chunk in engine.synthesize(TTSRequest(id: "rt", text: call.text)) {
            call.yield(chunk)
        }
        try Task.checkCancellation()
    }

    @Test func modelSelectionKeepsSpeechHTTPAndPublishesRealtimeVoicesAndLimits() {
        #expect(OpenAISpeechTTSEngine.isRealtimeModel("gpt-realtime-2.1-mini"))
        #expect(OpenAISpeechTTSEngine.isRealtimeModel("gpt-realtime-1.5"))
        #expect(OpenAISpeechTTSEngine.isRealtimeModel("gpt-4o-mini-tts") == false)
        #expect(OpenAISpeechTTSEngine.isRealtimeModel("tts-1") == false)

        let realtime = OpenAISpeechTTSEngine(apiKey: "sk-test", model: "gpt-realtime-2.1-mini", voice: "marin")
        #expect(realtime.capabilities.voices == OpenAISpeechTTSEngine.realtimeVoices.map(\.id))
        #expect(realtime.capabilities.voices.count == 10)
        #expect(realtime.capabilities.voices.contains("marin"))
        #expect(realtime.capabilities.voices.contains("cedar"))
        #expect(realtime.capabilities.voices.contains("fable") == false)
        #expect(realtime.capabilities.voices.contains("nova") == false)
        #expect(realtime.capabilities.voices.contains("onyx") == false)
        #expect(realtime.capabilities.inputCharacterLimit == 32_000)
        #expect(realtime.capabilities.outputSampleRate == 24_000)

        let legacy = OpenAISpeechTTSEngine(apiKey: "sk-test", model: "gpt-4o-mini-tts", voice: "marin")
        #expect(legacy.capabilities.voices == OpenAISpeechTTSEngine.voices.map(\.id))
        #expect(legacy.capabilities.voices.count == 13)
        #expect(legacy.capabilities.inputCharacterLimit == 4_096)
    }

    @Test(.timeLimit(.minutes(1)))
    func speechModelStillUsesHTTPPathWithoutOpeningRealtimeSocket() async throws {
        let httpCalled = Mutex(false)
        let wsCalled = Mutex(false)
        let engine = OpenAISpeechTTSEngine(
            apiKey: "sk-test",
            model: "gpt-4o-mini-tts",
            voice: "marin",
            style: nil,
            stream: { request, _ in
                httpCalled.withLock { $0 = true }
                #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/speech")
                let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
                continuation.yield(AudioBytesDecoderTests.mp3Fixture)
                continuation.finish()
                return StreamedHTTPResponse(contentType: "audio/mpeg", chunks: chunks)
            },
            connectRealtime: { request in
                wsCalled.withLock { $0 = true }
                return RealtimeConnection.open(request)
            })
        var emitted = 0
        for try await chunk in engine.synthesize(TTSRequest(id: "http", text: "hello")) {
            emitted += chunk.samples.count
        }
        #expect(httpCalled.withLock { $0 } == true)
        #expect(wsCalled.withLock { $0 } == false)
        #expect(emitted > 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func realtimeEngineStreamsExactTextAndClosesSocket() async throws {
        try await OpenAIRealtimeTTSContract.verifySessionSetupExactTextAndStreamingParity(
            backend: Self.appleBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func realtimeEngineLogsTranscriptMismatchWithoutTextOrReplay() async throws {
        try await OpenAIRealtimeTTSContract.verifyTranscriptMismatchLogsOnceWithoutTextAndDoesNotReplay(
            backend: Self.appleBackend)
    }

    @Test func realtimeSplitterHandlesUnspacedScriptsAndCombinedCharacters() {
        OpenAIRealtimeTTSContract.verifyUnspacedAndCombinedCharacterSplitting(
            name: "OpenAIRealtimeSpeech",
            split: { text, limit in OpenAIRealtimeSpeech.splitIntoSegments(text, limit: limit) })
    }

    @Test(.timeLimit(.minutes(1)))
    func realtimeEngineSplitsLongTextAtSentenceEndsOnOneConnection() async throws {
        try await OpenAIRealtimeTTSContract.verifyLongTextSplitsAtSentenceEndsOnOneConnection(
            backend: Self.appleBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func realtimeEngineMapsHandshakeRejectionsLikeSpeechHTTP() async throws {
        try await OpenAIRealtimeTTSContract.verifyHandshakeRejectionErrors(
            backend: Self.appleBackend,
            referenceStatusFailure: { status, retryAfter, endpoint in
                STTHTTP.failure(
                    status: status, body: Data(), retryAfter: retryAfter, endpoint: endpoint,
                    requestBytes: 0, module: .tts)
            })
    }

    @Test(.timeLimit(.minutes(1)))
    func realtimeEngineMapsWebSocketErrorsLikeSpeechHTTP() async throws {
        try await OpenAIRealtimeTTSContract.verifyWebSocketProviderErrors(backend: Self.appleBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func realtimeEngineMapsOfflineAndDroppedConnectionsLikeSpeechHTTP() async throws {
        try await OpenAIRealtimeTTSContract.verifyOfflineAndDroppedConnections(backend: Self.appleBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func realtimeEngineTimeoutIsTotalBeforeFirstSoundAndStallAfterFirstSound() async throws {
        try await OpenAIRealtimeTTSContract.verifyTimeoutTotalBeforeFirstSoundAndStallAfterFirstSound(
            backend: Self.appleBackend)
    }

    @Test(.timeLimit(.minutes(1)))
    func realtimeEngineCancelsAndClosesSocketAtEveryStage() async throws {
        try await OpenAIRealtimeTTSContract.verifyCancelAtEveryStageClosesSocket(
            backend: Self.appleBackend)
    }
}
