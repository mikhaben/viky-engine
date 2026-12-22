import Foundation
import Network
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio
@testable import VikyEngineAppleCloudTTS
@testable import VikyEngineAppleSupport
@testable import VikyEngineAppleTTSSupport

@Suite("Streaming speech decoder and HTTP transport", .timeLimit(.minutes(1)))
struct StreamingSpeechDecoderTests {
    private static func multiSecondMP3(repeats: Int = 20) -> Data {
        let base = AudioBytesDecoderTests.mp3Fixture
        guard let firstFrame = mp3FrameOffsets(in: base).dropFirst().first else { return base }
        let body = Data(base[firstFrame...])
        var out = Data(capacity: body.count * repeats)
        for _ in 0..<repeats { out.append(body) }
        return out
    }

    private static func mp3FrameOffsets(in data: Data) -> [Int] {
        var offsets: [Int] = []
        let bytes = [UInt8](data)
        var i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 0xFF, (bytes[i + 1] & 0xE0) == 0xE0 {
                offsets.append(i)
                i += 2
            } else {
                i += 1
            }
        }
        return offsets
    }

    @Test(arguments: [1, 3, 7, 137, 4_096])
    func streamingMP3MatchesWholeFileDecodeAcrossArbitraryByteSplits(chunkSize: Int) async throws {
        let mp3 = AudioBytesDecoderTests.mp3Fixture
        let expected = try await AudioBytesDecoder.decode(mp3, fileExtension: "mp3", source: "OpenAI")

        let input = byteStream(mp3, chunkSize: chunkSize)
        let collected = Mutex<[TTSChunk]>([])
        try await StreamingAudioDecoder.decode(
            input, fileExtension: "mp3", source: "OpenAI", startBufferSeconds: 0.05, chunkSeconds: 0.05
        ) { chunk in
            collected.withLock { $0.append(chunk) }
        }

        let chunks = collected.withLock { $0 }
        #expect(chunks.isEmpty == false)
        #expect(chunks.allSatisfy { $0.sampleRate == expected.sampleRate })
        let streamedSamples = chunks.flatMap(\.samples)
        #expect(streamedSamples.count == expected.samples.count)
        let maxDiff = zip(streamedSamples, expected.samples).map { abs($0 - $1) }.max() ?? 0
        #expect(maxDiff < 1e-5)
    }

    @Test func xingHeaderMP3MatchesWholeDecodeForEveryFirstPieceSize() async throws {
        for clip in MP3XingFixtures.all {
            let expected = try await AudioBytesDecoder.decode(clip.data, fileExtension: "mp3", source: "OpenAI")
            for firstSize in 1...clip.headerPastBytes {
                let input = AsyncThrowingStream<Data, any Error> { continuation in
                    continuation.yield(Data(clip.data.prefix(firstSize)))
                    var offset = firstSize
                    while offset < clip.data.count {
                        let end = min(offset + 1_024, clip.data.count)
                        continuation.yield(Data(clip.data[offset..<end]))
                        offset = end
                    }
                    continuation.finish()
                }
                let collected = Mutex<[TTSChunk]>([])
                try await StreamingAudioDecoder.decode(
                    input, fileExtension: "mp3", source: "OpenAI", startBufferSeconds: 0.05, chunkSeconds: 0.05
                ) { chunk in
                    collected.withLock { $0.append(chunk) }
                }
                let actual = collected.withLock { $0 }.flatMap(\.samples)
                let maxDiff = zip(actual, expected.samples).map { abs($0 - $1) }.max() ?? 0
                if actual.count != expected.samples.count || maxDiff >= 1e-5 {
                    Issue.record(
                        "\(clip.name) firstSize=\(firstSize): count \(actual.count) != \(expected.samples.count), maxDiff=\(maxDiff)"
                    )
                    break
                }
            }
        }
    }

    @Test func veryShortAndMultiSecondMP3MatchWholeFileDecodeAndStreamIncrementally() async throws {
        let tiny = AudioBytesDecoderTests.mp3Fixture
        let expectedTiny = try await AudioBytesDecoder.decode(tiny, fileExtension: "mp3", source: "OpenAI")
        let tinyCollected = Mutex<[TTSChunk]>([])
        try await StreamingAudioDecoder.decode(
            byteStream(tiny, chunkSize: 128), fileExtension: "mp3", source: "OpenAI",
            startBufferSeconds: 1.0, chunkSeconds: 0.2
        ) { chunk in tinyCollected.withLock { $0.append(chunk) } }
        let tinyChunks = tinyCollected.withLock { $0 }
        #expect(tinyChunks.count == 1)
        #expect(tinyChunks[0].samples.count == expectedTiny.samples.count)

        let longMP3 = Self.multiSecondMP3(repeats: 20)
        let expectedLong = try await AudioBytesDecoder.decode(longMP3, fileExtension: "mp3", source: "OpenAI")
        let decodedOnMain = Mutex(false)
        let input = byteStream(longMP3, chunkSize: 257)
        let longCollected = Mutex<[TTSChunk]>([])
        try await StreamingAudioDecoder.decode(
            input, fileExtension: "mp3", source: "OpenAI"
        ) { chunk in
            if isOnMainThread() { decodedOnMain.withLock { $0 = true } }
            longCollected.withLock { $0.append(chunk) }
        }
        #expect(decodedOnMain.withLock { $0 } == false)
        let longChunks = longCollected.withLock { $0 }
        #expect(longChunks.count > 5)
        let actualLong = longChunks.flatMap(\.samples)
        #expect(actualLong.count == expectedLong.samples.count)
        let maxDiff = zip(actualLong, expectedLong.samples).map { abs($0 - $1) }.max() ?? 0
        #expect(maxDiff < 1e-5)
    }

    @Test func streamingMP3RejectsEmptyAndNonAudioBodiesWithExactCodes() async throws {
        do {
            try await StreamingAudioDecoder.decode(
                byteStream(Data(), chunkSize: 16), fileExtension: "mp3", source: "OpenAI"
            ) { _ in }
            Issue.record("empty stream succeeded")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-empty-audio")
            #expect(failure.message.contains("OpenAI"))
        }

        do {
            try await StreamingAudioDecoder.decode(
                byteStream(Data("<html>captive portal</html>".utf8), chunkSize: 7),
                fileExtension: "mp3", source: "OpenAI"
            ) { _ in }
            Issue.record("HTML stream succeeded")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-decode-failed")
            #expect(failure.message.contains("OpenAI"))
            #expect(failure.message.contains("27"))
        }
    }

    @Test func undecodableStreamMatchesAudioBytesDecoderErrorContract() async throws {
        let bodies = [
            Data("<html>captive portal</html>".utf8),
            Data(("<html>" + String(repeating: "proxy error ", count: 1_000) + "</html>").utf8),
        ]
        for body in bodies {
            var wholeFailure: EngineFailure?
            do {
                _ = try await AudioBytesDecoder.decode(body, fileExtension: "mp3", source: "OpenAI")
                Issue.record("AudioBytesDecoder accepted undecodable body")
            } catch let failure as EngineFailure {
                wholeFailure = failure
            }
            let expected = try #require(wholeFailure)

            var streamFailure: EngineFailure?
            do {
                try await StreamingAudioDecoder.decode(
                    byteStream(body, chunkSize: 1_024), fileExtension: "mp3", source: "OpenAI"
                ) { _ in }
                Issue.record("StreamingAudioDecoder accepted undecodable body")
            } catch let failure as EngineFailure {
                streamFailure = failure
            }
            let actual = try #require(streamFailure)

            #expect(actual.code == expected.code)
            #expect(actual.message == expected.message)
            #expect(actual.underlying?.isEmpty == false)
        }
    }

    @Test func truncatedXingMP3FailsAfterYieldingPlayedAudioMatchingWholeFileErrorContract() async throws {
        var verifiedTruncations = 0
        for clip in MP3XingFixtures.all {
            for cut in [2_500, clip.data.count / 2, clip.data.count - 50] {
                let truncated = Data(clip.data.prefix(cut))
                var wholeFailure: EngineFailure?
                do {
                    _ = try await AudioBytesDecoder.decode(truncated, fileExtension: "mp3", source: "OpenAI")
                } catch let failure as EngineFailure {
                    wholeFailure = failure
                }

                let collected = Mutex<[TTSChunk]>([])
                var streamFailure: EngineFailure?
                do {
                    try await StreamingAudioDecoder.decode(
                        byteStream(truncated, chunkSize: 512), fileExtension: "mp3", source: "OpenAI",
                        startBufferSeconds: 0.05, chunkSeconds: 0.05
                    ) { chunk in
                        collected.withLock { $0.append(chunk) }
                    }
                } catch let failure as EngineFailure {
                    streamFailure = failure
                }

                if let expected = wholeFailure {
                    verifiedTruncations += 1
                    #expect(expected.code == "tts-decode-failed")
                    let actual = try #require(streamFailure, "\(clip.name) cut=\(cut) succeeded instead of failing")
                    let played = collected.withLock { $0 }.reduce(0) { $0 + $1.samples.count }
                    #expect(played > 0)
                    #expect(actual.code == expected.code)
                    #expect(
                        actual.message
                            == "OpenAI's audio stopped decoding \(played) samples in — the response is truncated or corrupt"
                    )
                    #expect(actual.underlying?.isEmpty == false)
                } else {
                    #expect(streamFailure == nil, "\(clip.name) cut=\(cut) failed when AudioBytesDecoder succeeded")
                }
            }
        }
        #expect(verifiedTruncations >= 8)
    }

    @Test(arguments: [3, 19, 1024])
    func googleSSEStreamMatchesPCMDecodeAcrossOddByteSplits(chunkSize: Int) async throws {
        let sampleCount = 9_600
        let pcm = (0..<sampleCount).map { Int16(clamping: Int(sin(Double($0) * 0.1) * 20_000)) }
        var raw = Data(capacity: sampleCount * 2)
        for sample in pcm {
            withUnsafeBytes(of: sample.littleEndian) { raw.append(contentsOf: $0) }
        }

        let firstHalf = raw.prefix(5_001)
        let secondHalf = raw.dropFirst(5_001)
        let sse =
            "event: step.delta\r\n"
            + "data: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"audio\","
            + "\"mime_type\":\"audio/l16;rate=24000\",\"data\":\"\(firstHalf.base64EncodedString())\"}}\r\n\r\n"
            + "event: step.delta\r\n"
            + "data: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"audio\","
            + "\"data\":\"\(secondHalf.base64EncodedString())\"}}\r\n\r\n"
            + "data: [DONE]\r\n\r\n"

        let expected = try WAVCodec.floatSamples(fromPCM16LE: raw, module: .tts, channels: 1)
        let collected = Mutex<[TTSChunk]>([])
        try await GoogleSSEAudioDecoder.decode(
            byteStream(Data(sse.utf8), chunkSize: chunkSize),
            contentType: "text/event-stream",
            startBufferSeconds: 0.1,
            chunkSeconds: 0.1,
            decodeJSONFallback: { _ in
                Issue.record("SSE stream fell back to JSON")
                return TTSChunk(samples: [], sampleRate: 24_000)
            },
            yield: { chunk in collected.withLock { $0.append(chunk) } })

        let chunks = collected.withLock { $0 }
        #expect(chunks.count >= 2)
        #expect(chunks.allSatisfy { $0.sampleRate == 24_000 })
        let actual = chunks.flatMap(\.samples)
        #expect(actual.count == expected.count)
        let maxDiff = zip(actual, expected).map { abs($0 - $1) }.max() ?? 0
        #expect(maxDiff < 1e-6)
    }

    @Test func googleSSELargeSingleEventDecodesInLinearTime() async throws {
        let frames = 24_000 * 60
        let raw = Data(count: frames * 2)
        let sse =
            "event: step.delta\r\n"
            + "data: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"audio\","
            + "\"mime_type\":\"audio/l16;rate=24000\",\"data\":\"\(raw.base64EncodedString())\"}}\r\n\r\n"
            + "data: [DONE]\r\n\r\n"
        let payload = Data(sse.utf8)

        let totalSamples = Mutex(0)
        let start = ContinuousClock.now
        try await GoogleSSEAudioDecoder.decode(
            byteStream(payload, chunkSize: 16_384),
            contentType: "text/event-stream",
            decodeJSONFallback: { _ in
                Issue.record("SSE stream fell back to JSON")
                return TTSChunk(samples: [], sampleRate: 24_000)
            },
            yield: { chunk in totalSamples.withLock { $0 += chunk.samples.count } })
        let elapsed = ContinuousClock.now - start

        #expect(totalSamples.withLock { $0 } == frames)
        #expect(elapsed < .seconds(1))
    }

    @Test func utteranceAssemblerRequestsResumeRampOnlyAfterAnUnderrun() {
        var assembler = UtteranceAssembler(sampleRate: 24_000, coalesceSeconds: 0.1)
        let block = [Float](repeating: 0.5, count: 2_400)

        let first = assembler.append(block)
        #expect(first != nil)
        #expect(assembler.consumeResumeRamp() == false)
        assembler.bufferScheduled(frames: 2_400)

        let second = assembler.append(block)
        #expect(second != nil)
        #expect(assembler.consumeResumeRamp() == false)
        assembler.bufferScheduled(frames: 2_400)

        #expect(assembler.bufferCompleted(frames: 2_400) == .notYet)
        #expect(assembler.consumeResumeRamp() == false)

        #expect(assembler.bufferCompleted(frames: 2_400) == .notYet)
        #expect(assembler.consumeResumeRamp() == true)
        #expect(assembler.consumeResumeRamp() == false)
    }

    @Test func openAIAdapterStreamsFirstChunkBeforeSlowBurstyServerFinishesAndDecodesOffMainThread() async throws {
        let longMP3 = Self.multiSecondMP3(repeats: 20)
        let expected = try await AudioBytesDecoder.decode(longMP3, fileExtension: "mp3", source: "OpenAI")
        let serverFinished = Mutex(false)
        let gate = AsyncStream<Void>.makeStream()

        let server = try ScriptedStreamingHTTPServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            let midpoint = longMP3.count / 2
            var offset = 0
            while offset < midpoint {
                let end = min(offset + 509, midpoint)
                writer.sendChunk(Data(longMP3[offset..<end]))
                offset = end
            }
            var iterator = gate.stream.makeAsyncIterator()
            _ = await iterator.next()
            while offset < longMP3.count {
                let end = min(offset + 521, longMP3.count)
                writer.sendChunk(Data(longMP3[offset..<end]))
                offset = end
                try? await Task.sleep(for: .milliseconds(5))
            }
            serverFinished.withLock { $0 = true }
            writer.finishChunked()
        }
        defer {
            gate.continuation.finish()
            server.stop()
        }
        let serverURL = try await server.start()

        let engine = OpenAISpeechTTSEngine(
            apiKey: "sk-test", model: "gpt-4o-mini-tts", voice: "alloy", style: nil,
            stream: { request, timeout in
                var redirected = request
                redirected.url = serverURL
                return try await STTHTTP.stream(redirected, timeout: timeout, module: .tts)
            })

        var allSamples: [Float] = []
        var chunkCount = 0
        var firstArrivedBeforeServerFinished = false
        for try await chunk in engine.synthesize(TTSRequest(id: "slow-bursty", text: "hello world")) {
            if chunkCount == 0 {
                firstArrivedBeforeServerFinished = serverFinished.withLock { $0 } == false
                gate.continuation.yield()
            }
            chunkCount += 1
            allSamples.append(contentsOf: chunk.samples)
        }

        #expect(firstArrivedBeforeServerFinished)
        #expect(chunkCount >= 2)
        #expect(allSamples.count == expected.samples.count)
        let maxDiff = zip(allSamples, expected.samples).map { abs($0 - $1) }.max() ?? 0
        #expect(maxDiff < 1e-5)
    }

    @Test func httpStreamDeliversChunksIncrementallyAndNeverRetriesAfterFirstByte() async throws {
        let server = try ScriptedStreamingHTTPServer { attempt, writer in
            if attempt == 1 {
                writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
                writer.sendChunk(Data("first-chunk".utf8))
                writer.sendRaw(Data("1000\r\npartial".utf8))
                try? await Task.sleep(for: .milliseconds(30))
                writer.drop()
            }
        }
        defer { server.stop() }
        var request = URLRequest(url: try await server.start())
        request.httpMethod = "POST"

        let response = try await STTHTTP.stream(
            request, timeout: .seconds(5), module: .tts, retriesStaleConnection: true)
        #expect(response.contentType == "audio/mpeg")

        var received = Data()
        do {
            for try await chunk in response.chunks {
                received.append(chunk)
            }
            Issue.record("dropped stream finished without throwing")
        } catch let failure as EngineFailure {
            #expect(failure.code == "network")
            #expect(failure.module == .tts)
        }
        #expect(received.starts(with: Data("first-chunk".utf8)))
        #expect(server.requestCount == 1)
    }

    @Test func httpStreamRetriesOnceWhenDroppedBeforeFirstByteAndStandardPolicyIsUsed() async throws {
        let server = try ScriptedStreamingHTTPServer { attempt, writer in
            if attempt == 1 {
                writer.drop()
            } else {
                writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
                writer.sendChunk(Data("recovered".utf8))
                writer.finishChunked()
            }
        }
        defer { server.stop() }
        var request = URLRequest(url: try await server.start())
        request.httpMethod = "POST"

        let response = try await STTHTTP.stream(
            request, timeout: .seconds(5), module: .tts, retriesStaleConnection: true)
        var received = Data()
        for try await chunk in response.chunks { received.append(chunk) }
        #expect(received == Data("recovered".utf8))
        #expect(server.requestCount == 2)
    }

    @Test(arguments: ["before-headers", "after-headers-before-audio", "mid-stream"])
    func cancellingHTTPStreamClosesTheConnectionAtEveryStage(stage: String) async throws {
        let connected = AsyncStream<Void>.makeStream()
        let closed = AsyncStream<Void>.makeStream()
        let server = try ScriptedStreamingHTTPServer(
            onClientClosed: {
                closed.continuation.yield()
            },
            handler: { _, writer in
                if stage == "before-headers" {
                    connected.continuation.yield()
                    try? await Task.sleep(for: .seconds(30))
                    return
                }
                writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
                if stage == "after-headers-before-audio" {
                    connected.continuation.yield()
                    try? await Task.sleep(for: .seconds(30))
                    return
                }
                writer.sendChunk(Data("part-1".utf8))
                try? await Task.sleep(for: .seconds(30))
            })
        defer { server.stop() }
        var request = URLRequest(url: try await server.start())
        request.httpMethod = "POST"

        if stage == "mid-stream" {
            let response = try await STTHTTP.stream(
                request, timeout: .seconds(10), module: .tts, retriesStaleConnection: false)
            var iterator = response.chunks.makeAsyncIterator()
            let first = try await iterator.next()
            #expect(first == Data("part-1".utf8))
            let reader = Task { while try await iterator.next() != nil {} }
            reader.cancel()
        } else {
            let openTask = Task {
                _ = try await STTHTTP.stream(
                    request, timeout: .seconds(10), module: .tts, retriesStaleConnection: false)
            }
            var connIter = connected.stream.makeAsyncIterator()
            _ = await connIter.next()
            openTask.cancel()
            _ = await openTask.result
        }

        var closedIterator = closed.stream.makeAsyncIterator()
        #expect(await closedIterator.next() != nil)
    }

    @Test func timeoutIsATotalLimitUntilFirstSoundEvenWhenHeadersOrTrickleBytesArrive() async throws {
        let mp3 = Self.multiSecondMP3(repeats: 16)
        let timeout = Duration.milliseconds(350)

        let delayedAfterHeaders = try ScriptedStreamingHTTPServer { _, writer in
            try? await Task.sleep(for: .milliseconds(200))
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            try? await Task.sleep(for: .milliseconds(250))
            writer.sendChunk(mp3)
            writer.finishChunked()
        }
        defer { delayedAfterHeaders.stop() }
        var headersRequest = URLRequest(url: try await delayedAfterHeaders.start())
        headersRequest.httpMethod = "POST"

        do {
            let response = try await STTHTTP.stream(
                headersRequest, timeout: timeout, module: .tts, retriesStaleConnection: false)
            try await StreamingAudioDecoder.decode(
                response.chunks, fileExtension: "mp3", source: "OpenAI", onFirstSound: response.markFirstSound
            ) { _ in }
            Issue.record("delayed-after-headers stream exceeded total timeout before first sound without failing")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-timeout")
        }

        let tricklingBeforeFirstSound = try ScriptedStreamingHTTPServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            var offset = 0
            for _ in 0..<8 {
                let end = min(offset + 64, mp3.count)
                writer.sendChunk(Data(mp3[offset..<end]))
                offset = end
                try? await Task.sleep(for: .milliseconds(80))
            }
            writer.sendChunk(Data(mp3[offset...]))
            writer.finishChunked()
        }
        defer { tricklingBeforeFirstSound.stop() }
        var trickleRequest = URLRequest(url: try await tricklingBeforeFirstSound.start())
        trickleRequest.httpMethod = "POST"

        do {
            let response = try await STTHTTP.stream(
                trickleRequest, timeout: timeout, module: .tts, retriesStaleConnection: false)
            try await StreamingAudioDecoder.decode(
                response.chunks, fileExtension: "mp3", source: "OpenAI", onFirstSound: response.markFirstSound
            ) { _ in }
            Issue.record("trickling stream exceeded total timeout before first sound without failing")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-timeout")
        }
    }

    @Test func timeoutBecomesAStallLimitAfterFirstSoundAllowsLongStreamAndFailsOnSilentStall() async throws {
        let mp3 = Self.multiSecondMP3(repeats: 20)
        let expected = try await AudioBytesDecoder.decode(mp3, fileExtension: "mp3", source: "OpenAI")
        let timeout = Duration.milliseconds(350)

        let slowButActive = try ScriptedStreamingHTTPServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            let initial = min(6_000, mp3.count)
            writer.sendChunk(Data(mp3.prefix(initial)))
            var offset = initial
            let remaining = mp3.count - initial
            let step = max(512, remaining / 5)
            while offset < mp3.count {
                try? await Task.sleep(for: .milliseconds(110))
                let end = min(offset + step, mp3.count)
                writer.sendChunk(Data(mp3[offset..<end]))
                offset = end
            }
            writer.finishChunked()
        }
        defer { slowButActive.stop() }
        var slowRequest = URLRequest(url: try await slowButActive.start())
        slowRequest.httpMethod = "POST"

        let collected = Mutex<[TTSChunk]>([])
        let slowResponse = try await STTHTTP.stream(
            slowRequest, timeout: timeout, module: .tts, retriesStaleConnection: false)
        try await StreamingAudioDecoder.decode(
            slowResponse.chunks, fileExtension: "mp3", source: "OpenAI", onFirstSound: slowResponse.markFirstSound
        ) { chunk in
            collected.withLock { $0.append(chunk) }
        }
        #expect(collected.withLock { $0 }.flatMap(\.samples).count == expected.samples.count)

        let stallingAfterFirstSound = try ScriptedStreamingHTTPServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            writer.sendChunk(Data(mp3.prefix(min(6_000, mp3.count))))
            try? await Task.sleep(for: .milliseconds(700))
            writer.finishChunked()
        }
        defer { stallingAfterFirstSound.stop() }
        var stallRequest = URLRequest(url: try await stallingAfterFirstSound.start())
        stallRequest.httpMethod = "POST"

        let playedBeforeStall = Mutex(0)
        do {
            let stallResponse = try await STTHTTP.stream(
                stallRequest, timeout: timeout, module: .tts, retriesStaleConnection: false)
            try await StreamingAudioDecoder.decode(
                stallResponse.chunks, fileExtension: "mp3", source: "OpenAI",
                onFirstSound: stallResponse.markFirstSound
            ) { chunk in
                playedBeforeStall.withLock { $0 += chunk.samples.count }
            }
            Issue.record("stalled stream after first sound did not fail")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-timeout")
            #expect(playedBeforeStall.withLock { $0 } > 0)
        }
    }
}

private func isOnMainThread() -> Bool {
    Thread.isMainThread
}

private func byteStream(_ data: Data, chunkSize: Int) -> AsyncThrowingStream<Data, any Error> {
    AsyncThrowingStream { continuation in
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: chunkSize, limitedBy: data.endIndex) ?? data.endIndex
            continuation.yield(Data(data[offset..<end]))
            offset = end
        }
        continuation.finish()
    }
}

final class ScriptedStreamingHTTPServer: @unchecked Sendable {
    final class Writer: @unchecked Sendable {
        private let connection: NWConnection
        private let closed = Mutex(false)

        init(_ connection: NWConnection) {
            self.connection = connection
        }

        func sendHeaders(status: Int, contentType: String, chunked: Bool, contentLength: Int? = nil) {
            var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
            head += "Content-Type: \(contentType)\r\n"
            if chunked {
                head += "Transfer-Encoding: chunked\r\n"
            } else if let contentLength {
                head += "Content-Length: \(contentLength)\r\n"
            }
            head += "Connection: close\r\n\r\n"
            sendRaw(Data(head.utf8))
        }

        func sendChunk(_ data: Data) {
            guard data.isEmpty == false else { return }
            let prefix = String(format: "%x\r\n", data.count)
            sendRaw(Data(prefix.utf8) + data + Data("\r\n".utf8))
        }

        func sendRaw(_ data: Data) {
            guard closed.withLock({ $0 }) == false else { return }
            connection.send(content: data, completion: .idempotent)
        }

        func finishChunked() {
            let shouldFinish = closed.withLock { state -> Bool in
                guard state == false else { return false }
                state = true
                return true
            }
            guard shouldFinish else { return }
            connection.send(
                content: Data("0\r\n\r\n".utf8),
                completion: .contentProcessed { [connection] _ in connection.cancel() })
        }

        func drop() {
            closed.withLock { $0 = true }
            connection.cancel()
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "scripted-streaming-http-server")
    private let handler: @Sendable (Int, Writer) async -> Void
    private let onClientClosed: (@Sendable () -> Void)?
    private let connections = Mutex<[NWConnection]>([])
    private let count = Mutex(0)

    var requestCount: Int { count.withLock { $0 } }

    init(
        onClientClosed: (@Sendable () -> Void)? = nil,
        handler: @escaping @Sendable (Int, Writer) async -> Void
    ) throws {
        self.onClientClosed = onClientClosed
        self.handler = handler
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [self] connection in
            connections.withLock { $0.append(connection) }
            connection.start(queue: queue)
            readRequest(from: connection, buffer: Data())
        }
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { if case .ready = $0 { ready.continuation.yield() } }
        listener.start(queue: queue)
        var iterator = ready.stream.makeAsyncIterator()
        await iterator.next()
        guard let port = listener.port?.rawValue else {
            throw EngineFailure(module: .tts, kind: .recoverable, code: "test-server", message: "no port")
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/speech") else {
            throw EngineFailure(module: .tts, kind: .recoverable, code: "test-server", message: "bad url")
        }
        return url
    }

    func stop() {
        listener.cancel()
        connections.withLock { all in
            for connection in all { connection.cancel() }
        }
    }

    private func readRequest(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            var next = buffer
            if let data { next.append(data) }
            if let range = next.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: next[..<range.lowerBound], as: UTF8.self)
                let contentLength =
                    head.components(separatedBy: "\r\n").compactMap { line -> Int? in
                        let parts = line.split(separator: ":", maxSplits: 1)
                        guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                        return Int(parts[1].trimmingCharacters(in: .whitespaces))
                    }.first ?? 0
                let bodyCount = next.count - next.distance(from: next.startIndex, to: range.upperBound)
                if bodyCount >= contentLength {
                    let attempt = count.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    watchForClientClose(on: connection)
                    let writer = Writer(connection)
                    Task { await handler(attempt, writer) }
                    return
                }
            }
            if error == nil && isComplete == false {
                readRequest(from: connection, buffer: next)
            }
        }
    }

    private func watchForClientClose(on connection: NWConnection) {
        guard let onClientClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16) { [self] _, _, isComplete, error in
            if isComplete || error != nil {
                onClientClosed()
            } else {
                watchForClientClose(on: connection)
            }
        }
    }
}
