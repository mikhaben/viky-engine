import Foundation
import Network
import Synchronization
import Testing
import VikyEngineAppleSupport
import VikyEngineCore

@Suite("STTHTTP over loopback HTTP", .timeLimit(.minutes(1)))
struct STTHTTPLoopbackTests {
    private static let deadline = Duration.seconds(1)

    private func post(to url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        return request
    }

    private func failure(_ send: () async throws -> Data) async throws -> EngineFailure {
        try #require(await #expect(throws: EngineFailure.self) { _ = try await send() })
    }

    @Test func sendOnceNeverRepeatsARequestThatMissedItsDeadline() async throws {
        let server = try LoopbackHTTPServer(.headersThenStall(Data(), declared: 2))
        defer { server.stop() }
        let request = post(to: try await server.start())

        let failure = try await failure {
            try await STTHTTP.sendOnce(request, timeout: Self.deadline, module: .stt)
        }

        #expect(failure.code == "stt-timeout")
        #expect(server.requestCount == 1)
    }

    @Test func sendRepeatsARequestThatMissedItsDeadlineOnce() async throws {
        let server = try LoopbackHTTPServer(.headersThenStall(Data(), declared: 2))
        defer { server.stop() }
        let request = post(to: try await server.start())

        let failure = try await failure {
            try await STTHTTP.send(request, timeout: Self.deadline, module: .stt)
        }

        #expect(failure.code == "stt-timeout")
        #expect(server.requestCount == 2)
    }

    @Test func sendOnceReturnsTheSuccessBody() async throws {
        let server = try LoopbackHTTPServer(.body(Data("ok".utf8)))
        defer { server.stop() }
        let request = post(to: try await server.start())

        let body = try await STTHTTP.sendOnce(request, timeout: .seconds(10), module: .stt)

        #expect(body == Data("ok".utf8))
        #expect(server.requestCount == 1)
    }

    @Test func sendOnceMapsARejectedStatusLikeSend() async throws {
        let server = try LoopbackHTTPServer(.status(503))
        defer { server.stop() }
        let request = post(to: try await server.start())

        let failure = try await failure {
            try await STTHTTP.sendOnce(request, timeout: .seconds(10), module: .tts)
        }

        #expect(failure.code == "http-503")
        #expect(failure.module == .tts)
        #expect(failure.retryable == true)
        #expect(server.requestCount == 1)
    }

    @Test func sendOnceReportsOneFailureWhenTheResponseIsDroppedAfterTheBodyArrived() async throws {
        let server = try RecordingLoopbackServer(.closeWithoutResponse)
        defer { server.stop() }
        var request = post(to: try await server.start())
        request.httpBody = Data("paid-audio".utf8)

        let failure = try await failure {
            try await STTHTTP.sendOnce(request, timeout: .seconds(10), module: .stt)
        }

        #expect(failure.code == "network")
        #expect(failure.retryable == false)
        #expect(server.received.map(\.body) == [Data("paid-audio".utf8)])
    }

    @Test func sendResendsARequestWhoseResponseWasDroppedAfterTheBodyArrived() async throws {
        let server = try RecordingLoopbackServer(.closeWithoutResponse)
        defer { server.stop() }
        var request = post(to: try await server.start())
        request.httpBody = Data("paid-audio".utf8)

        let failure = try await failure {
            try await STTHTTP.send(request, timeout: .seconds(10), module: .stt)
        }

        #expect(failure.code == "network")
        #expect(failure.retryable == nil)
        #expect(server.received.count == 2)
    }

    @Test func sendOnceRefusesARedirectAndNeverContactsItsTarget() async throws {
        let destination = try RecordingLoopbackServer(.body(Data("elsewhere".utf8)))
        defer { destination.stop() }
        let target = try await destination.start()
        let redirector = try RecordingLoopbackServer(.redirect(to: target))
        defer { redirector.stop() }
        var request = post(to: try await redirector.start())
        request.httpBody = Data("paid-audio".utf8)
        request.setValue("Bearer fixture-secret", forHTTPHeaderField: "Authorization")

        let failure = try await failure {
            try await STTHTTP.sendOnce(request, timeout: .seconds(10), module: .stt)
        }

        #expect(failure.code == "http-307")
        #expect(failure.retryable == false)
        #expect(redirector.received.count == 1)
        #expect(destination.received.isEmpty)
    }

    @Test func sendStillFollowsARedirect() async throws {
        let destination = try RecordingLoopbackServer(.body(Data("elsewhere".utf8)))
        defer { destination.stop() }
        let target = try await destination.start()
        let redirector = try RecordingLoopbackServer(.redirect(to: target))
        defer { redirector.stop() }
        var request = post(to: try await redirector.start())
        request.httpBody = Data("body".utf8)

        let body = try await STTHTTP.send(request, timeout: .seconds(10), module: .stt)

        #expect(body == Data("elsewhere".utf8))
        #expect(destination.received.count == 1)
    }
}

private final class RecordingLoopbackServer: @unchecked Sendable {
    struct Received: Sendable {
        let head: String
        let body: Data
    }

    enum Reply: Sendable {
        case closeWithoutResponse
        case redirect(to: URL)
        case body(Data)
    }

    private final class Reader: @unchecked Sendable {
        var buffer = Data()
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "stthttp-recording-loopback")
    private let reply: Reply
    private let connections = Mutex<[NWConnection]>([])
    private let requests = Mutex<[Received]>([])

    var received: [Received] { requests.withLock { $0 } }

    init(_ reply: Reply) throws {
        self.reply = reply
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [self] connection in
            connections.withLock { $0.append(connection) }
            connection.start(queue: queue)
            read(from: connection, into: Reader())
        }
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { if case .ready = $0 { ready.continuation.yield() } }
        listener.start(queue: queue)
        var iterator = ready.stream.makeAsyncIterator()
        await iterator.next()
        let port = try #require(listener.port?.rawValue)
        return URL(string: "http://127.0.0.1:\(port)/transcribe")!
    }

    func stop() {
        listener.cancel()
        connections.withLock { connections in
            for connection in connections { connection.cancel() }
        }
    }

    private func read(from connection: NWConnection, into reader: Reader) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data { reader.buffer.append(data) }
            if let request = Self.completeRequest(in: reader.buffer) {
                requests.withLock { $0.append(request) }
                respond(on: connection)
            } else if error == nil && isComplete == false {
                read(from: connection, into: reader)
            }
        }
    }

    private static func completeRequest(in buffer: Data) -> Received? {
        guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self)
        let declared = head.components(separatedBy: "\r\n").compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
            return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }.first
        let body = buffer[headEnd.upperBound...]
        let length = declared ?? 0
        guard body.count >= length else { return nil }
        return Received(head: head, body: Data(body.prefix(length)))
    }

    private func respond(on connection: NWConnection) {
        switch reply {
        case .closeWithoutResponse:
            connection.cancel()
        case .redirect(let url):
            let head = "HTTP/1.1 307 Temporary Redirect\r\nLocation: \(url.absoluteString)\r\n"
            write(Data((head + "Content-Length: 0\r\nConnection: close\r\n\r\n").utf8), on: connection)
        case .body(let data):
            let head = "HTTP/1.1 200 OK\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
            write(Data(head.utf8) + data, on: connection)
        }
    }

    private func write(_ content: Data, on connection: NWConnection) {
        connection.send(content: content, completion: .contentProcessed { _ in connection.cancel() })
    }
}
