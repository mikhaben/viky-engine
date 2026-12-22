import Foundation
import Network
import Synchronization
import Testing
import VikyEngineCore

struct StreamingSpeechBackend: Sendable {
    struct StreamResponse: Sendable {
        let contentType: String?
        let chunks: AsyncThrowingStream<Data, any Error>
        let markFirstSound: @Sendable () -> Void
    }

    let name: String
    let streamHTTP: @Sendable (URLRequest, Duration) async throws -> StreamResponse
    let decodeMP3:
        @Sendable (
            AsyncThrowingStream<Data, any Error>,
            String,
            Double,
            Double,
            (@Sendable () -> Void)?,
            @escaping @Sendable (TTSChunk) -> Void
        ) async throws -> Void
    let decodeGoogleSSE:
        @Sendable (
            AsyncThrowingStream<Data, any Error>,
            String?,
            Double,
            Double,
            (@Sendable () -> Void)?,
            (@Sendable (Int) -> Void)?,
            @Sendable (Data) async throws -> TTSChunk,
            @escaping @Sendable (TTSChunk) -> Void
        ) async throws -> Void
    let decodeWholeMP3: @Sendable (Data, String) async throws -> TTSChunk
}

enum StreamingSpeechContract {
    static func byteStream(_ data: Data, chunkSize: Int) -> AsyncThrowingStream<Data, any Error> {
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

    static func verifyXingHeaderFirstPieceSweep(
        backend: StreamingSpeechBackend, clips: [MP3XingFixtures.Clip]
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for clip in clips {
                group.addTask {
                    let expected = try await backend.decodeWholeMP3(clip.data, "OpenAI")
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
                        try await backend.decodeMP3(input, "OpenAI", 0.05, 0.05, nil) { chunk in
                            collected.withLock { $0.append(chunk) }
                        }
                        let actual = collected.withLock { $0 }.flatMap(\.samples)
                        let maxDiff = zip(actual, expected.samples).map { abs($0 - $1) }.max() ?? 0
                        if actual.count != expected.samples.count || maxDiff >= 1e-5 {
                            let detail =
                                "\(backend.name) \(clip.name) firstSize=\(firstSize): count \(actual.count) != "
                                + "\(expected.samples.count), maxDiff=\(maxDiff)"
                            Issue.record("\(detail)")
                            break
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    static func verifyGoogleSSELinearTime(backend: StreamingSpeechBackend) async throws {
        let frames = 24_000 * 60
        let raw = Data(count: frames * 2)
        let sse =
            "event: step.delta\r\n"
            + "data: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"audio\","
            + "\"mime_type\":\"audio/l16;rate=24000\",\"data\":\"\(raw.base64EncodedString())\"}}\r\n\r\n"
            + "data: [DONE]\r\n\r\n"
        let payload = Data(sse.utf8)

        let totalSamples = Mutex(0)
        let scannedBytes = Mutex(0)
        try await backend.decodeGoogleSSE(
            byteStream(payload, chunkSize: 16_384),
            "text/event-stream",
            0.25,
            0.15,
            nil,
            { count in scannedBytes.withLock { $0 += count } },
            { _ in
                Issue.record("\(backend.name): SSE stream fell back to JSON")
                return TTSChunk(samples: [], sampleRate: 24_000)
            },
            { chunk in totalSamples.withLock { $0 += chunk.samples.count } })

        #expect(totalSamples.withLock { $0 } == frames)
        #expect(scannedBytes.withLock { $0 } == payload.count)
    }

    static func verifyEmpty413MatchesReference(
        backend: StreamingSpeechBackend,
        referenceSend: @Sendable (URLRequest, Duration) async throws -> Data
    ) async throws {
        let server = try ContractHTTPServer { _, writer in
            writer.sendAndDrop(
                Data("HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        }
        defer { server.stop() }
        var request = URLRequest(url: try await server.start())
        request.httpMethod = "POST"
        request.httpBody = Data(repeating: 0x61, count: 1_234)

        var expectedFailure: EngineFailure?
        do {
            _ = try await referenceSend(request, .seconds(5))
        } catch let failure as EngineFailure {
            expectedFailure = failure
        }
        let expected = try #require(expectedFailure)

        var actualFailure: EngineFailure?
        do {
            _ = try await backend.streamHTTP(request, .seconds(5))
        } catch let failure as EngineFailure {
            actualFailure = failure
        }
        let actual = try #require(actualFailure)

        #expect(actual.code == expected.code)
        #expect(actual.message == expected.message)
        #expect(actual.underlying == expected.underlying)
    }

    static func verifyUndecodableAudioMatchesWholeDecode(backend: StreamingSpeechBackend) async throws {
        let bodies = [
            Data("<html>captive portal</html>".utf8),
            Data(("<html>" + String(repeating: "proxy error ", count: 1_000) + "</html>").utf8),
        ]
        for body in bodies {
            var wholeFailure: EngineFailure?
            do {
                _ = try await backend.decodeWholeMP3(body, "OpenAI")
                Issue.record("\(backend.name): whole decoder accepted undecodable body")
            } catch let failure as EngineFailure {
                wholeFailure = failure
            }
            let expected = try #require(wholeFailure)

            var streamFailure: EngineFailure?
            do {
                try await backend.decodeMP3(byteStream(body, chunkSize: 1_024), "OpenAI", 0.25, 0.15, nil) { _ in }
                Issue.record("\(backend.name): stream decoder accepted undecodable body")
            } catch let failure as EngineFailure {
                streamFailure = failure
            }
            let actual = try #require(streamFailure)

            #expect(actual.code == expected.code)
            #expect(actual.message == expected.message)
            #expect(actual.underlying?.isEmpty == false)
        }
    }

    static func verifyTruncatedXingMP3FailsAfterPlayedAudio(
        backend: StreamingSpeechBackend, clips: [MP3XingFixtures.Clip]
    ) async throws {
        var verifiedTruncations = 0
        for clip in clips {
            for cut in [2_500, clip.data.count / 2, clip.data.count - 50] {
                let truncated = Data(clip.data.prefix(cut))
                var wholeFailure: EngineFailure?
                do {
                    _ = try await backend.decodeWholeMP3(truncated, "OpenAI")
                } catch let failure as EngineFailure {
                    wholeFailure = failure
                }

                let collected = Mutex<[TTSChunk]>([])
                var streamFailure: EngineFailure?
                do {
                    try await backend.decodeMP3(byteStream(truncated, chunkSize: 512), "OpenAI", 0.05, 0.05, nil) {
                        chunk in
                        collected.withLock { $0.append(chunk) }
                    }
                } catch let failure as EngineFailure {
                    streamFailure = failure
                }

                if let expected = wholeFailure {
                    verifiedTruncations += 1
                    #expect(expected.code == "tts-decode-failed")
                    let actual = try #require(
                        streamFailure, "\(backend.name) \(clip.name) cut=\(cut) succeeded instead of failing")
                    let played = collected.withLock { $0 }.reduce(0) { $0 + $1.samples.count }
                    #expect(played > 0)
                    #expect(actual.code == expected.code)
                    #expect(
                        actual.message
                            == "OpenAI's audio stopped decoding \(played) samples in — the response is truncated or corrupt"
                    )
                    #expect(actual.underlying?.isEmpty == false)
                } else {
                    #expect(
                        streamFailure == nil,
                        "\(backend.name) \(clip.name) cut=\(cut) failed when whole decode succeeded")
                }
            }
        }
        #expect(verifiedTruncations >= 8)
    }

    static func verifyTimeoutTotalBeforeFirstSoundAndStallAfterFirstSound(
        backend: StreamingSpeechBackend, longMP3: Data
    ) async throws {
        let expected = try await backend.decodeWholeMP3(longMP3, "OpenAI")
        let timeout = Duration.milliseconds(350)

        let delayedAfterHeaders = try ContractHTTPServer { _, writer in
            try? await Task.sleep(for: .milliseconds(200))
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            try? await Task.sleep(for: .milliseconds(250))
            writer.sendChunk(longMP3)
            writer.finishChunked()
        }
        defer { delayedAfterHeaders.stop() }
        var headersRequest = URLRequest(url: try await delayedAfterHeaders.start())
        headersRequest.httpMethod = "POST"
        do {
            let response = try await backend.streamHTTP(headersRequest, timeout)
            try await backend.decodeMP3(response.chunks, "OpenAI", 0.25, 0.15, response.markFirstSound) { _ in }
            Issue.record("\(backend.name): delayed-after-headers exceeded total timeout without failing")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-timeout")
        }

        let tricklingBeforeFirstSound = try ContractHTTPServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            var offset = 0
            for _ in 0..<8 {
                let end = min(offset + 64, longMP3.count)
                writer.sendChunk(Data(longMP3[offset..<end]))
                offset = end
                try? await Task.sleep(for: .milliseconds(80))
            }
            writer.sendChunk(Data(longMP3[offset...]))
            writer.finishChunked()
        }
        defer { tricklingBeforeFirstSound.stop() }
        var trickleRequest = URLRequest(url: try await tricklingBeforeFirstSound.start())
        trickleRequest.httpMethod = "POST"
        do {
            let response = try await backend.streamHTTP(trickleRequest, timeout)
            try await backend.decodeMP3(response.chunks, "OpenAI", 0.25, 0.15, response.markFirstSound) { _ in }
            Issue.record("\(backend.name): trickling stream exceeded total timeout without failing")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-timeout")
        }

        let slowButActive = try ContractHTTPServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            let initial = min(6_000, longMP3.count)
            writer.sendChunk(Data(longMP3.prefix(initial)))
            var offset = initial
            let remaining = longMP3.count - initial
            let step = max(512, remaining / 5)
            while offset < longMP3.count {
                try? await Task.sleep(for: .milliseconds(110))
                let end = min(offset + step, longMP3.count)
                writer.sendChunk(Data(longMP3[offset..<end]))
                offset = end
            }
            writer.finishChunked()
        }
        defer { slowButActive.stop() }
        var slowRequest = URLRequest(url: try await slowButActive.start())
        slowRequest.httpMethod = "POST"
        let collected = Mutex<[TTSChunk]>([])
        let slowResponse = try await backend.streamHTTP(slowRequest, timeout)
        try await backend.decodeMP3(slowResponse.chunks, "OpenAI", 0.25, 0.15, slowResponse.markFirstSound) { chunk in
            collected.withLock { $0.append(chunk) }
        }
        #expect(collected.withLock { $0 }.flatMap(\.samples).count == expected.samples.count)

        let stallingAfterFirstSound = try ContractHTTPServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            writer.sendChunk(Data(longMP3.prefix(min(6_000, longMP3.count))))
            try? await Task.sleep(for: .milliseconds(700))
            writer.finishChunked()
        }
        defer { stallingAfterFirstSound.stop() }
        var stallRequest = URLRequest(url: try await stallingAfterFirstSound.start())
        stallRequest.httpMethod = "POST"
        let playedBeforeStall = Mutex(0)
        do {
            let stallResponse = try await backend.streamHTTP(stallRequest, timeout)
            try await backend.decodeMP3(stallResponse.chunks, "OpenAI", 0.25, 0.15, stallResponse.markFirstSound) {
                chunk in
                playedBeforeStall.withLock { $0 += chunk.samples.count }
            }
            Issue.record("\(backend.name): stalled stream after first sound did not fail")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-timeout")
            #expect(playedBeforeStall.withLock { $0 } > 0)
        }
    }
}

private final class ContractHTTPServer: @unchecked Sendable {
    final class Writer: @unchecked Sendable {
        private let connection: NWConnection
        private let closed = Mutex(false)

        init(_ connection: NWConnection) {
            self.connection = connection
        }

        func sendHeaders(status: Int, contentType: String, chunked: Bool) {
            var head = "HTTP/1.1 \(status) OK\r\nContent-Type: \(contentType)\r\n"
            if chunked { head += "Transfer-Encoding: chunked\r\n" }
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

        func sendAndDrop(_ data: Data) {
            let shouldSend = closed.withLock { state -> Bool in
                guard state == false else { return false }
                state = true
                return true
            }
            guard shouldSend else { return }
            connection.send(
                content: data,
                completion: .contentProcessed { [connection] _ in connection.cancel() })
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "contract-streaming-http-server")
    private let handler: @Sendable (Int, Writer) async -> Void
    private let connections = Mutex<[NWConnection]>([])
    private let count = Mutex(0)

    init(handler: @escaping @Sendable (Int, Writer) async -> Void) throws {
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
        guard let port = listener.port?.rawValue,
            let url = URL(string: "http://127.0.0.1:\(port)/speech")
        else {
            throw EngineFailure(module: .tts, kind: .recoverable, code: "test-server", message: "bad server url")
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
}
