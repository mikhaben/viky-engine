import Foundation
import Network
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio
@testable import VikyEngineAppleSupport
@testable import VikyEngineAppleTTSSupport

@Suite("Streaming speech decoder and HTTP transport", .timeLimit(.minutes(1)))
struct StreamingSpeechDecoderTests {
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

    @Test func cancellingHTTPStreamClosesTheConnectionPromptly() async throws {
        let closed = AsyncStream<Void>.makeStream()
        let server = try ScriptedStreamingHTTPServer(
            onClientClosed: {
                closed.continuation.yield()
            },
            handler: { _, writer in
                writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
                writer.sendChunk(Data("part-1".utf8))
                try? await Task.sleep(for: .seconds(30))
            })
        defer { server.stop() }
        var request = URLRequest(url: try await server.start())
        request.httpMethod = "POST"

        let response = try await STTHTTP.stream(
            request, timeout: .seconds(10), module: .tts, retriesStaleConnection: false)
        var iterator = response.chunks.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first == Data("part-1".utf8))

        let reader = Task {
            while try await iterator.next() != nil {}
        }
        reader.cancel()
        var closedIterator = closed.stream.makeAsyncIterator()
        let sawClose = await closedIterator.next() != nil
        #expect(sawClose)
    }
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
