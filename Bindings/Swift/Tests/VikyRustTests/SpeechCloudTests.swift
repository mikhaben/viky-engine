import Foundation
import Network
import Synchronization
import Testing
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

@testable import VikyRustCore
@testable import VikyRustRecognition

private let credential = "planted-fake-key"

struct SpeechCloudTests {
    private static let rustCoreBackend = StreamingSpeechBackend(
        name: "VikyRustCore",
        streamHTTP: { request, timeout in
            let response = try await CloudSpeechHTTP.streamOnce(request, timeout: timeout)
            return StreamingSpeechBackend.StreamResponse(
                contentType: response.contentType, chunks: response.chunks, markFirstSound: response.markFirstSound)
        },
        decodeMP3: { chunks, source, startBuffer, chunkSeconds, onFirstSound, yield in
            try await CloudMP3StreamDecoder.decode(
                chunks, source: source, startBufferSeconds: startBuffer, chunkSeconds: chunkSeconds,
                onFirstSound: onFirstSound, yield: yield)
        },
        decodeGoogleSSE: { chunks, contentType, startBuffer, chunkSeconds, onFirstSound, onScanBytes, fallback, yield in
            try await CloudGoogleSSEDecoder.decode(
                chunks, contentType: contentType, startBufferSeconds: startBuffer, chunkSeconds: chunkSeconds,
                onFirstSound: onFirstSound, onScanBytes: onScanBytes, decodeJSONFallback: fallback, yield: yield)
        },
        decodeWholeMP3: { data, source in
            try await NativeSynthesis.decode(container: data, fileExtension: "mp3", source: source)
        })

    @Test(
        .timeLimit(.minutes(1)),
        arguments: zip(
            CloudSpeech.Provider.allCases,
            [
                ["Authorization": "Bearer \(credential)"],
                ["Authorization": "Bearer \(credential)"],
                ["Authorization": "Bearer \(credential)"],
                ["xi-api-key": credential],
                ["x-goog-api-key": credential],
            ]))
    func aLostResponseSendsOneRequestAndReportsOneFailure(
        provider: CloudSpeech.Provider, credentials: [String: String]
    ) async throws {
        let lost = EngineFailure(
            module: .tts, kind: .recoverable, code: "network", message: "the response was lost")
        let sent = SentRequests()
        let session = try cloudSession { request, _ in
            sent.record(request)
            throw lost
        }
        let events = await session.events()
        let ticket = try await session.speak(
            TTSRequest(id: "a", text: "hello"), using: .cloud(speech(provider)))
        #expect(await ticket.ended().reason == .failed(failure: lost))
        await session.shutdown()

        var endings = 0
        for await event in events {
            if case .ended = event { endings += 1 }
        }
        #expect(endings == 1)
        #expect(sent.all.count == 1)
        let request = try #require(sent.all.first)
        #expect(request.httpMethod == "POST")
        for (field, value) in credentials { #expect(request.value(forHTTPHeaderField: field) == value) }
        let bytes = try #require(request.httpBody)
        let body = String(decoding: bytes, as: UTF8.self)
        #expect(body.contains("hello"))
        #expect(body.contains(credential) == false)
        #expect(request.url?.absoluteString.contains(credential) == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func googleSamplesPlayAtTheirDeclaredRate() async throws {
        let response = #"{"output_audio":{"data":"/38=","mime_type":"audio/l16;rate=16000"}}"#
        let session = try cloudSession { _, _ in Data(response.utf8) }
        let events = await session.events()
        let ticket = try await session.speak(
            TTSRequest(id: "a", text: "hello"), using: .cloud(speech(.google)))
        let outcome = await ticket.ended()
        await session.shutdown()

        #expect(outcome.reason == .finished)
        #expect(outcome.playedSeconds == 1.0 / 16_000)
        var rates: [Double] = []
        for await event in events {
            if case .outputOpened(_, let sampleRate) = event { rates.append(sampleRate) }
        }
        #expect(rates == [16_000])
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnreadableResponseIsQuotedWithoutTheKeyItEchoes() async throws {
        let session = try cloudSession { _, _ in Data(#"{"note":"denied for \#(credential)"}"#.utf8) }
        let ticket = try await session.speak(
            TTSRequest(id: "a", text: "hello"), using: .cloud(speech(.google)))
        guard case .failed(let failure) = await ticket.ended().reason else {
            Issue.record("the request did not fail")
            return
        }
        #expect(failure.code == "tts-no-audio")
        #expect(failure.underlying == #"{"note":"denied for [redacted]"}"#)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aRequestWithoutAKeyIsNeverSent() async throws {
        let sent = SentRequests()
        let session = try cloudSession { request, _ in
            sent.record(request)
            return Data()
        }
        let ticket = try await session.speak(
            TTSRequest(id: "a", text: "hello"), using: .cloud(CloudSpeech(provider: .openAI, apiKey: "")))
        guard case .failed(let failure) = await ticket.ended().reason else {
            Issue.record("the request did not fail")
            return
        }
        #expect(failure.code == "missing-api-key")
        #expect(sent.all.isEmpty)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [CloudSpeech.Provider.openAI, .elevenLabs, .openRouter])
    func streamingMP3OpensOutputBeforeServerFinishesAndMatchesWholeDecode(
        provider: CloudSpeech.Provider
    ) async throws {
        let mp3 = Self.multiSecondMP3(repeats: 16)
        let expected = try await NativeSynthesis.decode(container: mp3, fileExtension: "mp3", source: "ref")
        let serverDone = Mutex(false)
        let releaseSecondHalf = Settlement<Void>()

        let server = try LocalSpeechServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            let split = mp3.count / 2
            var offset = 0
            while offset < split {
                let end = min(offset + 503, split)
                writer.sendChunk(Data(mp3[offset..<end]))
                offset = end
            }
            await releaseSecondHalf.value
            while offset < mp3.count {
                let end = min(offset + 509, mp3.count)
                writer.sendChunk(Data(mp3[offset..<end]))
                offset = end
            }
            serverDone.withLock { $0 = true }
            writer.finishChunked()
        }
        defer { server.stop() }
        let url = try await server.start()

        let output = RecordingAudioOutput()
        let session = try RustSpeechSession(
            output: output, policy: SessionPolicy(), send: CloudSpeech.sendOnce,
            stream: { request, timeout in
                var redirected = request
                redirected.url = url
                return try await CloudSpeechHTTP.streamOnce(redirected, timeout: timeout)
            })
        let ticket = try await session.speak(
            TTSRequest(id: "stream", text: "hello world"), using: .cloud(speech(provider)))

        try await ticket.opened()
        #expect(serverDone.withLock { $0 } == false)
        releaseSecondHalf.settle(())

        let outcome = await ticket.ended()
        await session.shutdown()

        #expect(outcome.reason == .finished)
        let recorded = await output.recordedSamples
        #expect(recorded.count == expected.samples.count)
        let maxDiff = zip(recorded, expected.samples).map { abs($0 - $1) }.max() ?? 0
        #expect(maxDiff < 1e-5)
    }

    @Test(.timeLimit(.minutes(1)))
    func dropAfterFirstSoundStopsCleanlyWithoutRetrying() async throws {
        let mp3 = Self.multiSecondMP3(repeats: 16)
        let dropGate = Settlement<Void>()

        let server = try LocalSpeechServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
            writer.sendChunk(Data(mp3.prefix(mp3.count / 2)))
            await dropGate.value
            writer.sendAndDrop(Data("1000\r\npartial".utf8))
        }
        defer { server.stop() }
        let url = try await server.start()

        let output = RecordingAudioOutput()
        let session = try RustSpeechSession(
            output: output, policy: SessionPolicy(), send: CloudSpeech.sendOnce,
            stream: { request, timeout in
                var redirected = request
                redirected.url = url
                return try await CloudSpeechHTTP.streamOnce(redirected, timeout: timeout)
            })
        let ticket = try await session.speak(
            TTSRequest(id: "drop-mid", text: "hello world"), using: .cloud(speech(.openAI)))

        try await ticket.opened()
        dropGate.settle(())
        let outcome = await ticket.ended()
        await session.shutdown()

        guard case .failed(let failure) = outcome.reason else {
            Issue.record("mid-stream drop did not fail")
            return
        }
        #expect(failure.code == "network")
        #expect(server.requestCount == 1)
        let log = await output.events
        #expect(log.contains("flush"))
        #expect(log.contains("stop"))
    }

    @Test(.timeLimit(.minutes(1)))
    func dropBeforeFirstSoundFailsWithoutOpeningOutput() async throws {
        let server = try LocalSpeechServer { _, writer in
            writer.drop()
        }
        defer { server.stop() }
        let url = try await server.start()

        let output = RecordingAudioOutput()
        let session = try RustSpeechSession(
            output: output, policy: SessionPolicy(), send: CloudSpeech.sendOnce,
            stream: { request, timeout in
                var redirected = request
                redirected.url = url
                return try await CloudSpeechHTTP.streamOnce(redirected, timeout: timeout)
            })
        let ticket = try await session.speak(
            TTSRequest(id: "drop-early", text: "hello world"), using: .cloud(speech(.openAI)))

        let outcome = await ticket.ended()
        #expect(await output.events.isEmpty)
        await session.shutdown()

        guard case .failed(let failure) = outcome.reason else {
            Issue.record("early drop did not fail")
            return
        }
        #expect(failure.code == "network")
        #expect(server.requestCount == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingMidStreamClosesConnectionAndFlushesOutput() async throws {
        let mp3 = Self.multiSecondMP3(repeats: 16)
        let closed = Settlement<Void>()

        let server = try LocalSpeechServer(
            onClientClosed: { closed.settle(()) },
            handler: { _, writer in
                writer.sendHeaders(status: 200, contentType: "audio/mpeg", chunked: true)
                writer.sendChunk(Data(mp3.prefix(mp3.count / 2)))
                try? await Task.sleep(for: .seconds(30))
            })
        defer { server.stop() }
        let url = try await server.start()

        let output = RecordingAudioOutput()
        let session = try RustSpeechSession(
            output: output, policy: SessionPolicy(), send: CloudSpeech.sendOnce,
            stream: { request, timeout in
                var redirected = request
                redirected.url = url
                return try await CloudSpeechHTTP.streamOnce(redirected, timeout: timeout)
            })
        let ticket = try await session.speak(
            TTSRequest(id: "cancel-mid", text: "hello world"), using: .cloud(speech(.openAI)))

        try await ticket.opened()
        await session.cancel("cancel-mid")
        #expect(await ticket.ended().reason == .cancelled)
        await closed.value
        #expect(await output.events.contains("flush"))
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func googleSSEStreamsThroughRustSpeechSessionBeforeCompletion() async throws {
        let firstFrames = 7_200
        let secondFrames = 4_800
        let pcm1 = Self.pcmBytes(frames: firstFrames)
        let pcm2 = Self.pcmBytes(frames: secondFrames)
        let releaseSecond = Settlement<Void>()
        let serverDone = Mutex(false)

        let server = try LocalSpeechServer { _, writer in
            writer.sendHeaders(status: 200, contentType: "text/event-stream", chunked: true)
            let event1 =
                "event: step.delta\r\n"
                + "data: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"audio\","
                + "\"mime_type\":\"audio/l16;rate=24000\",\"data\":\"\(pcm1.base64EncodedString())\"}}\r\n\r\n"
            writer.sendChunk(Data(event1.utf8))
            await releaseSecond.value
            let event2 =
                "event: step.delta\r\n"
                + "data: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"audio\","
                + "\"data\":\"\(pcm2.base64EncodedString())\"}}\r\n\r\n"
                + "data: [DONE]\r\n\r\n"
            writer.sendChunk(Data(event2.utf8))
            serverDone.withLock { $0 = true }
            writer.finishChunked()
        }
        defer { server.stop() }
        let url = try await server.start()

        let output = RecordingAudioOutput()
        let session = try RustSpeechSession(
            output: output, policy: SessionPolicy(), send: CloudSpeech.sendOnce,
            stream: { request, timeout in
                var redirected = request
                redirected.url = url
                return try await CloudSpeechHTTP.streamOnce(redirected, timeout: timeout)
            })
        let ticket = try await session.speak(
            TTSRequest(id: "google-sse", text: "hello world"), using: .cloud(speech(.google)))

        try await ticket.opened()
        #expect(serverDone.withLock { $0 } == false)
        releaseSecond.settle(())
        #expect(await ticket.ended().reason == .finished)
        #expect(await output.recordedSamples.count == firstFrames + secondFrames)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func sharedStreamingSpeechContractMatchesAppleAdapters() async throws {
        try await StreamingSpeechContract.verifyXingHeaderFirstPieceSweep(
            backend: Self.rustCoreBackend, clips: MP3XingFixtures.all)
        try await StreamingSpeechContract.verifyGoogleSSELinearTime(backend: Self.rustCoreBackend)
        try await StreamingSpeechContract.verifyEmpty413MatchesReference(
            backend: Self.rustCoreBackend,
            referenceSend: { request, timeout in
                try await STTHTTP.sendOnce(request, timeout: timeout, module: .tts)
            })
        try await StreamingSpeechContract.verifyUndecodableAudioMatchesWholeDecode(backend: Self.rustCoreBackend)
        try await StreamingSpeechContract.verifyTruncatedXingMP3FailsAfterPlayedAudio(
            backend: Self.rustCoreBackend, clips: MP3XingFixtures.all)
        try await StreamingSpeechContract.verifyTimeoutTotalBeforeFirstSoundAndStallAfterFirstSound(
            backend: Self.rustCoreBackend, longMP3: Self.multiSecondMP3(repeats: 20))
    }

    private static func pcmBytes(frames: Int) -> Data {
        var data = Data(capacity: frames * 2)
        for index in 0..<frames {
            let value = Int16(clamping: Int(sin(Double(index) * 0.05) * 16_000))
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func multiSecondMP3(repeats: Int) -> Data {
        let base64 =
            "//NAxAAUCGKkP08YAAvW27cIeaZpmmaaHubAhhBxCwHcAjAOwVY4zrZ3jx48ePAQBMHwfB/nOD/hiU9/Kef5Tz/R7+jggD4f"
            + "lwICGQB8/gQ539Hg+D4Pg+BAQBAMKrxEoMMGBAGBAKD/80LEChcZHsWfmVACABNIvFoqB5NxQDDF8oNQSDgp8E5JDE3U4eIz"
            + "+gGgFQFfwlANALfiBBtBtGX+IoRRCPR7/4yEUIohHoqkX8sFQVEQV/4KiIKgqIgqd//KiIKhotWWqOmADAAoIAD/80DECRYQ"
            + "WigB3xAAEQAIxgXYGkYGqIrGDQhqBhuIK4YUuMtGSTj5B5taYuZMEOfhAygYEGA1GB0ghxgRIBKYC0AlmAUgFwBAEQUAWzv2"
            + "nJRj/y+r91v//3f/+pU8ht2z/3qhY0YyWv/zQsQLDuhONFTv9kDiAA0egMAFGAbAE5xTBYQdAAixUnC30HT9cVq6i/R/ZZ/q"
            + "/lf+jy2rv+236KNX7v9CxWSCkgOpgbImkAQBYwAAAHMAcAEzAbwGI+dtT7OQhoFG0SDScLV4ElF3X//zQMQrD1hWJAB/+CRB"
            + "TFU/27fpr/q/6PR/+yxtmn11QQBt63WjqSxhpIXgABEAgBGALgBxgLgC+eS8owH7DIOVhYNVE5sXr3MaukvtR/Yw7/q//+j0"
            + "6/+3/q/3f9AYBC1vV2PJKmHS//NCxEgPeFYoMvf2QISGACAgAAAzAFgBEwF0BoPHlWQT9RwFKokHKRc6KVLuq+UKYUT/bYz+"
            + "j+r/o9Gr/s2f9X7/9FUCoPQS24RujdhlBcQEgKmBYI6AQtTETDdMWAfIyCAcD54XEMhM//NAxGYQCFYoSvf2QDPMIoL4wdAR"
            + "jBGAkBICqrmwqja5Y+1v/qUtP+///7v/Z9f+72/R6/cqiQISFbEg0GgtGg1FoAukAJUhexwWczojIcMebjLSQ74/YLWK4abe"
            + "j04A2ONC4ytVv/D/80LEgBNIWkx/XhAA5DoVCmNI0v/wg7PHZVKhpysX//Q9VmgThCFcroL17///0PV7OoFZEZ4VoXtbP///"
            + "/V7OoIlI9NXrXFrZrXH//////fx3jyIzv47I8iP72hZBXBoS/5rLh8EAGHz/80DEjiTiMtJfmngCJA0JQkBqGl7koOAQCCkn"
            + "mcNAIBRYloKAVgoBIjAaiJ8typ1eDUj+Rnv/Ue4KyUseU///+IuVOlXSNn//EtVMQU1FMy4xMDBVVVVVVVVVVVVVVVVVVVVV"
            + "VVVVVf/zQsRVDchaSDfGGAJVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
            + "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVQ=="
        let base = Data(base64Encoded: base64) ?? Data()
        let bytes = [UInt8](base)
        var secondSync = 0
        var found = 0
        var i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 0xFF, (bytes[i + 1] & 0xE0) == 0xE0 {
                found += 1
                if found == 2 {
                    secondSync = i
                    break
                }
                i += 2
            } else {
                i += 1
            }
        }
        let body = Data(base[secondSync...])
        var out = Data(capacity: body.count * repeats)
        for _ in 0..<repeats { out.append(body) }
        return out
    }
}

private actor RecordingAudioOutput: AudioOutput {
    private(set) var events: [String] = []
    private(set) var recordedSamples: [Float] = []

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func beginUtterance(sampleRate: Double) async throws(EngineFailure) {
        events.append("open")
    }

    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        events.append("enqueue")
        recordedSamples.append(contentsOf: samples)
    }

    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        events.append("finish")
        return .rendered(seconds: Double(recordedSamples.count) / 24_000)
    }

    func flush() async -> Double {
        events.append("flush")
        return Double(recordedSamples.count) / 24_000
    }

    func stop() async {
        events.append("stop")
    }
}

private final class LocalSpeechServer: @unchecked Sendable {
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
            sendRaw(Data(String(format: "%x\r\n", data.count).utf8) + data + Data("\r\n".utf8))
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
    private let queue = DispatchQueue(label: "local-speech-server")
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
                    watchClose(on: connection)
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

    private func watchClose(on connection: NWConnection) {
        guard let onClientClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16) { [self] _, _, isComplete, error in
            if isComplete || error != nil {
                onClientClosed()
            } else {
                watchClose(on: connection)
            }
        }
    }
}

private func cloudSession(send: @escaping CloudSpeech.Send) throws(EngineFailure) -> RustSpeechSession {
    try RustSpeechSession(output: NullAudioOutput(), policy: SessionPolicy(), send: send)
}

private func speech(_ provider: CloudSpeech.Provider) -> CloudSpeech {
    CloudSpeech(provider: provider, model: "model", voice: "voice", apiKey: credential)
}

private final class SentRequests: Sendable {
    private let requests = Mutex<[URLRequest]>([])

    var all: [URLRequest] { requests.withLock { $0 } }

    func record(_ request: URLRequest) {
        requests.withLock { $0.append(request) }
    }
}
