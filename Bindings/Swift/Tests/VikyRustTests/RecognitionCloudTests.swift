import AVFoundation
import Foundation
import Synchronization
import Testing
import VikyEngineAppleSTT
import VikyEngineCore

@testable import VikyRustCore
@testable import VikyRustRecognition

struct RecognitionCloudTests {
    private static let key = "synthetic-key"

    private static let descriptor = STTWireDescriptor(
        name: "Example", baseURL: nil, languageField: "language", languageSupport: .any, promptField: "prompt",
        promptCharacterLimit: nil, vocabulary: .prompt, uploadByteCeiling: nil, requiresKey: true,
        keyProbe: .junkAudio, segmentSeconds: 10)

    private static func engine(
        _ script: UploadScript, apiKey: String = RecognitionCloudTests.key,
        configure: (inout URLComponents) -> Void = { _ in }
    ) throws -> RustCloudSTTEngine {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "stt.example.test"
        components.path = "/v1"
        configure(&components)
        return RustCloudSTTEngine(
            route: .openAICompatible(descriptor, baseURL: try #require(components.url), model: "m"),
            apiKey: apiKey, send: script.send, retryWait: script.retryWait)
    }

    private static let onePart = STTAudioSource.samples(tone(5_000), sampleRate: 1_000)
    private static let twoParts = STTAudioSource.samples(tone(15_000), sampleRate: 1_000)

    private static func refusal(status: Int, retryable: Bool) -> EngineFailure {
        EngineFailure(
            module: .stt, kind: .recoverable, code: "http-\(status)", message: "scripted refusal",
            retryable: retryable)
    }

    @Test(.timeLimit(.minutes(1)))
    func theKeyAndPrivateURLPartsAreAttachedOnlyToTheRequest() async throws {
        let script = UploadScript([.text("hello")])
        let engine = try Self.engine(script) { components in
            components.user = "tenant"
            components.password = "synthetic"
            components.query = "region=eu"
        }

        let heard = try await results(of: engine.transcribe(Self.onePart))

        #expect(heard.map(\.text) == ["hello"])
        let request = try #require(script.requests.first)
        let sent = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        #expect(sent.path == "/v1/audio/transcriptions")
        #expect(sent.user == "tenant")
        #expect(sent.password == "synthetic")
        #expect(sent.query == "region=eu")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.key)")
        let body = try #require(request.httpBody)
        #expect(body.range(of: Data(Self.key.utf8)) == nil)
        #expect(body.range(of: Data("name=\"model\"\r\n\r\nm\r\n".utf8)) != nil)
        #expect(body.range(of: Data("filename=\"audio.wav\"".utf8)) != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func elevenLabsReceivesItsOwnCredentialHeader() async throws {
        let script = UploadScript([.text("hello")])
        let engine = RustCloudSTTEngine(
            route: .elevenLabs(model: "scribe_v2"), apiKey: Self.key, send: script.send,
            retryWait: script.retryWait)

        _ = try await results(of: engine.transcribe(.samples(tone(16_000), sampleRate: 16_000)))

        let request = try #require(script.requests.first)
        #expect(request.value(forHTTPHeaderField: "xi-api-key") == Self.key)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRetryablePartIsSentAgainAfterItsBackoff() async throws {
        let script = UploadScript([.failure(Self.refusal(status: 503, retryable: true)), .text("part"), .text("part")])
        let engine = try Self.engine(script)

        let heard = try await results(of: engine.transcribe(Self.twoParts))

        #expect(heard.map(\.text) == ["part part"])
        #expect(script.requests.count == 3)
        let wait = try #require(script.waits.first)
        #expect(script.waits.count == 1)
        #expect(wait >= .seconds(5) && wait <= .seconds(6))
    }

    @Test(.timeLimit(.minutes(1)))
    func aPartLostInTransitIsMarkedInsteadOfSentTwice() async throws {
        let script = UploadScript([.lost, .text("part")])
        let engine = try Self.engine(script)

        let heard = try #require(try await results(of: engine.transcribe(Self.twoParts)).first)

        #expect(script.requests.count == 2)
        #expect(script.waits.isEmpty)
        #expect(heard.segments?.compactMap { $0.failure?.code } == ["network"])
        #expect(heard.text.contains("[untranscribed "))
        #expect(heard.text.contains("part"))
    }

    @Test(.timeLimit(.minutes(1)))
    func aGatewayTimeoutWithRetryMetadataLeavesOneFailedSpan() async throws {
        let failure = EngineFailure(
            module: .stt, kind: .recoverable, code: "http-504", message: "gateway timed out",
            retryAfterSeconds: 10, retryable: true)
        let script = UploadScript([.failure(failure), .text("received part")])
        let engine = try Self.engine(script)

        let heard = try await results(of: engine.transcribe(Self.twoParts))

        #expect(script.requests.count == 2)
        #expect(script.waits.isEmpty)
        #expect(heard.map(\.state) == [.final])
        let final = try #require(heard.first)
        let segments = try #require(final.segments)
        #expect(segments.count == 2)
        #expect(segments.first?.start == 0)
        #expect(segments.last?.end == 15)
        #expect(segments.first?.end == segments.last?.start)
        let gap = try #require(segments.first { $0.failure != nil })
        #expect(gap.failure?.code == "http-504")
        #expect(gap.failure?.retryAfterSeconds == 10)
        #expect(gap.failure?.retryable == true)
        #expect(gap.end > gap.start)
        #expect(segments.filter { $0.failure == nil }.map(\.text) == ["received part"])
        #expect(final.text.contains("[untranscribed "))
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusedKeyEndsTheWholeTake() async throws {
        let refusal = UploadScript.Answer.failure(Self.refusal(status: 401, retryable: false))
        let script = UploadScript([refusal, refusal])
        let engine = try Self.engine(script)

        let error = await recognitionError(of: engine.transcribe(Self.twoParts))

        #expect((error as? EngineFailure)?.code == "http-401")
        #expect(script.waits.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aMissingKeySendsNothing() async throws {
        let script = UploadScript([.text("unreachable")])
        let engine = try Self.engine(script, apiKey: "")

        let error = await recognitionError(of: engine.transcribe(Self.onePart))

        #expect(await engine.isAvailable() == false)
        #expect((error as? EngineFailure)?.code == "missing-api-key")
        #expect(script.requests.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [0.5, 4_294_967_296, Double.infinity])
    func aRateNoUploadCanDeclareFailsTheTakeBeforeAnythingIsSent(sampleRate: Double) async throws {
        let script = UploadScript([.text("unreachable")])
        let engine = try Self.engine(script)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(1_000), sampleRate: sampleRate)))

        #expect((error as? EngineFailure)?.code == "stt-sample-rate-mismatch")
        #expect(script.requests.isEmpty)
    }

    @Test func anEncoderRefusalIsATypedFailure() {
        let refusal = #expect(throws: EngineFailure.self) {
            try RecognitionBytes.encoded(tone(10), sampleRate: 0.5, format: .wav)
        }
        #expect(refusal?.code == "stt-upload-encoding-failed")
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingTheTakeCancelsTheUpload() async throws {
        let (started, startedSignal) = AsyncStream<Void>.makeStream()
        let (cancelled, cancelledSignal) = AsyncStream<Void>.makeStream()
        let engine = RustCloudSTTEngine(
            route: .xai, apiKey: Self.key,
            send: { _, _ in
                startedSignal.finish()
                do {
                    try await Task.sleep(for: .seconds(3_600))
                } catch {
                    cancelledSignal.finish()
                    throw error
                }
                return Data()
            })
        let take = Task { await recognitionError(of: engine.transcribe(.samples(tone(16_000), sampleRate: 16_000))) }

        for await _ in started {}
        take.cancel()

        for await _ in cancelled {}
        _ = await take.value
    }

    @Test(.timeLimit(.minutes(1)))
    func progressiveAACDecodesToTheSameLengthAndContentAsBatchAAC() async throws {
        let samples = tone(160_000)
        let directory = FileManager.default.temporaryDirectory.appending(path: "viky-aac-eq-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let batchScript = UploadScript([.text("batch")])
        let batchEngine = RustCloudSTTEngine(
            route: .openAICompatible(
                .groq, baseURL: try #require(URL(string: "https://stt.example.test/v1")), model: "m"),
            apiKey: Self.key, compress: true, send: batchScript.send, retryWait: batchScript.retryWait)
        _ = try await results(of: batchEngine.transcribe(.samples(samples, sampleRate: 16_000)))
        let batch = try extractUploadedFile(from: try #require(batchScript.requests.first))

        let tempBefore = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        let encoder = ProgressiveAACEncoder(sampleRate: 16_000, maxSinglePartSamples: 600 * 16_000)
        for start in stride(from: 0, to: samples.count, by: 1_600) {
            encoder.append(Array(samples[start..<min(start + 1_600, samples.count)]))
        }
        try await Task.sleep(for: .milliseconds(150))
        let tempDuring = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        #expect(tempDuring.subtracting(tempBefore).filter { $0.hasSuffix(".m4a") }.isEmpty)
        let progressive = try #require(await encoder.finish(expectedSamples: samples.count))
        let tempAfter = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        #expect(tempAfter.subtracting(tempBefore).filter { $0.hasSuffix(".m4a") }.isEmpty)

        let batchPCM = try decodeM4A(batch, in: directory)
        let progressivePCM = try decodeM4A(progressive, in: directory)
        #expect(progressivePCM.count == batchPCM.count)
        let maxDiff = zip(batchPCM, progressivePCM).reduce(Float(0)) { max($0, abs($1.0 - $1.1)) }
        #expect(maxDiff < 1e-5)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelledProgressiveAACLeavesNoTemporaryFileBehind() async throws {
        let samples = tone(160_000)
        let tempBefore = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])

        let encoder = ProgressiveAACEncoder(sampleRate: 16_000, maxSinglePartSamples: 600 * 16_000)
        for start in stride(from: 0, to: samples.count, by: 1_600) {
            encoder.append(Array(samples[start..<min(start + 1_600, samples.count)]))
        }
        encoder.cancel()
        _ = await encoder.finish(expectedSamples: samples.count)
        let tempAfter = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
        #expect(tempAfter.subtracting(tempBefore).filter { $0.hasSuffix(".m4a") }.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailingProgressiveEncoderFallsBackToBatchAAC() async throws {
        let samples = tone(160_000)
        let script = UploadScript([.text("fallback ok")])
        let engine = RustCloudSTTEngine(
            route: .openAICompatible(
                .groq, baseURL: try #require(URL(string: "https://stt.example.test/v1")), model: "m"),
            apiKey: Self.key, compress: true, send: script.send, retryWait: script.retryWait)
        let encoder = ProgressiveAACEncoder(
            sampleRate: 16_000, maxSinglePartSamples: 600 * 16_000, injectFailure: true)
        for start in stride(from: 0, to: samples.count, by: 1_600) {
            encoder.append(Array(samples[start..<min(start + 1_600, samples.count)]))
        }

        let heard = try await results(
            of: engine.transcribe(.samples(samples, sampleRate: 16_000), progressiveEncoder: encoder))

        #expect(heard.map(\.text) == ["fallback ok"])
        let body = try #require(script.requests.first?.httpBody)
        #expect(body.range(of: Data("filename=\"audio.m4a\"".utf8)) != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func progressiveUploadThroughRustSessionPreservesRetainedTakeAudio() async throws {
        let samples = tone(160_000)
        let script = UploadScript([.text("session ok")])
        let engine = RustCloudSTTEngine(
            route: .openAICompatible(
                .groq, baseURL: try #require(URL(string: "https://stt.example.test/v1")), model: "m"),
            apiKey: Self.key, compress: true, send: script.send, retryWait: script.retryWait)
        let input = PushOnlyInput()
        var policy = SessionPolicy()
        policy.retainTakeAudio = true
        policy.maxTakeSeconds = 0
        policy.sttTimeoutSeconds = 0
        let session = try RustSession(modules: EngineModules(audio: input, stt: engine), policy: policy)
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: true))
        for start in stride(from: 0, to: samples.count, by: 1_600) {
            await session.pushAudio(Array(samples[start..<min(start + 1_600, samples.count)]))
        }
        await session.send(.stopTurn)

        var completedText: String?
        var completedTurn: TurnID?
        for await event in events {
            if case .turnCompleted(let turn, let transcript, _) = event {
                completedTurn = turn
                completedText = transcript.text
                break
            }
        }
        #expect(completedText == "session ok")
        let turn = try #require(completedTurn)
        #expect(await session.takeAudio(for: turn) == samples)
        let body = try #require(script.requests.first?.httpBody)
        #expect(body.range(of: Data("filename=\"audio.m4a\"".utf8)) != nil)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func speechDetectorIsSkippedOnNonBlankCloudAnswersAndRunsOnBlankAnswers() async throws {
        let calls = Atomic<Int>(0)
        let detector = RecognitionSpeechDetector(id: "scripted", qualified: true) { _, _ in
            _ = calls.wrappingAdd(1, ordering: .relaxed)
            return true
        }
        let script = UploadScript([.text("non empty answer"), .text("   ")])
        let engine = RustCloudSTTEngine(
            route: .openAICompatible(
                .groq, baseURL: try #require(URL(string: "https://stt.example.test/v1")), model: "m"),
            apiKey: Self.key, compress: false, speechDetector: detector, send: script.send,
            retryWait: script.retryWait)

        let first = try await results(of: engine.transcribe(Self.onePart))
        #expect(first.map(\.text) == ["non empty answer"])
        #expect(calls.load(ordering: .relaxed) == 0)

        let error = await recognitionError(of: engine.transcribe(Self.onePart))
        #expect((error as? EngineFailure)?.code == "stt-suspicious-blank")
        #expect(calls.load(ordering: .relaxed) == 1)
    }
}

private func extractUploadedFile(from request: URLRequest) throws -> Data {
    let body = try #require(request.httpBody)
    let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
    let boundary = try #require(contentType.components(separatedBy: "boundary=").last)
    let headerEnd = try #require(body.range(of: Data("Content-Type: audio/m4a\r\n\r\n".utf8)))
    let trailer = try #require(
        body.range(of: Data("\r\n--\(boundary)--\r\n".utf8), in: headerEnd.upperBound..<body.endIndex))
    return Data(body[headerEnd.upperBound..<trailer.lowerBound])
}

private func decodeM4A(_ data: Data, in directory: URL) throws -> [Float] {
    let url = directory.appending(path: "\(UUID().uuidString)-decode.m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try data.write(to: url)
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192))
    var samples: [Float] = []
    while file.framePosition < file.length {
        try file.read(into: buffer)
        if buffer.frameLength == 0 { break }
        let channel = try #require(buffer.floatChannelData?[0])
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
    return samples
}

private actor PushOnlyInput: AudioInput {
    private var sink: AsyncStream<AudioChunk>.Continuation?
    private var nextSample: Int64 = 0

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        let (stream, sink) = AsyncStream<AudioChunk>.makeStream()
        self.sink = sink
        return stream
    }

    func stop() async {
        sink?.finish()
        sink = nil
    }

    func push(_ samples: [Float]) async -> Bool {
        sink?.yield(AudioChunk(samples: samples, startSample: nextSample))
        nextSample += Int64(samples.count)
        return true
    }
}
