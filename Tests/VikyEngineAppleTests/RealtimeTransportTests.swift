import Foundation
import Testing

@testable import VikyEngineAppleSupport
@testable import VikyEngineCore

@Suite struct RealtimeTransportTests {
    private final class TaskSpy: RealtimeWebSocketTasking, @unchecked Sendable {
        private let lock = NSLock()
        private var queued: [URLSessionWebSocketTask.Message]
        private var sent: [URLSessionWebSocketTask.Message] = []
        private var _resumeCount = 0
        private var _cancelCount = 0
        private var receiveFailure: Error?
        let httpResponse: HTTPURLResponse?
        let closeCode: URLSessionWebSocketTask.CloseCode
        let closeReason: Data?

        init(
            messages: [URLSessionWebSocketTask.Message] = [],
            receiveFailure: Error? = nil,
            httpResponse: HTTPURLResponse? = nil,
            closeCode: URLSessionWebSocketTask.CloseCode = .invalid,
            closeReason: Data? = nil
        ) {
            queued = messages
            self.receiveFailure = receiveFailure
            self.httpResponse = httpResponse
            self.closeCode = closeCode
            self.closeReason = closeReason
        }

        func resume() { lock.withLock { _resumeCount += 1 } }

        func send(_ message: URLSessionWebSocketTask.Message) async throws {
            lock.withLock { sent.append(message) }
        }

        func receive() async throws -> URLSessionWebSocketTask.Message {
            try lock.withLock {
                if let receiveFailure { throw receiveFailure }
                guard !queued.isEmpty else { throw RealtimeTransportError.scriptExhausted }
                return queued.removeFirst()
            }
        }

        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            lock.withLock { _cancelCount += 1 }
        }

        var resumeCount: Int { lock.withLock { _resumeCount } }
        var cancelCount: Int { lock.withLock { _cancelCount } }
        var sentMessages: [URLSessionWebSocketTask.Message] { lock.withLock { sent } }
    }

    private final class SessionSpy: RealtimeWebSocketSessioning, @unchecked Sendable {
        let task: TaskSpy
        private let lock = NSLock()
        private var _createCount = 0
        private var _invalidateCount = 0

        init(task: TaskSpy) { self.task = task }

        func webSocketTask(with request: URLRequest) -> any RealtimeWebSocketTasking {
            lock.withLock { _createCount += 1 }
            return task
        }

        func invalidateAndCancel() { lock.withLock { _invalidateCount += 1 } }

        var createCount: Int { lock.withLock { _createCount } }
        var invalidateCount: Int { lock.withLock { _invalidateCount } }
    }

    @Test func productionTransportResumesMapsMessagesAndClosesOnce() async throws {
        let task = TaskSpy(messages: [.string("text"), .data(Data([1, 2, 3]))])
        let session = SessionSpy(task: task)
        let request = URLRequest(url: URL(string: "wss://example.test/realtime")!)
        let transport = URLSessionRealtimeTransport(request: request, session: session)

        #expect(task.resumeCount == 1)
        #expect(session.createCount == 1)
        try await transport.send(.text("outbound"))
        try await transport.send(.binary(Data([4])))
        #expect(try await transport.receive() == .text("text"))
        #expect(try await transport.receive() == .binary(Data([1, 2, 3])))

        await transport.close()
        await transport.close()
        #expect(task.cancelCount == 1)
        #expect(session.invalidateCount == 1)
        #expect(await transport.receiveFailureIsClosed())
    }

    @Test func defaultProductionSessionIsDedicatedEphemeralAndNeverShared() {
        let session = URLSessionRealtimeSession()
        #expect(session.configuration !== URLSession.shared.configuration)
        #expect(session.configuration.urlCache == nil)
        #expect(session.configuration.httpCookieStorage == nil)
        #expect(session.configuration.urlCredentialStorage == nil)
    }

    @Test func receiveAfterCloseAndConcurrentReceiveAreNamedAndSecretFree() async throws {
        let task = TaskSpy(
            receiveFailure: NSError(
                domain: "transport", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Authorization: Bearer super-secret-token"
                ]))
        let session = SessionSpy(task: task)
        let transport = URLSessionRealtimeTransport(
            request: URLRequest(url: URL(string: "wss://example.test")!), session: session)

        do {
            _ = try await transport.receive()
            Issue.record("receive unexpectedly succeeded")
        } catch {
            #expect(!String(describing: error).contains("super-secret-token"))
        }
        await transport.close()
        do {
            _ = try await transport.receive()
            Issue.record("receive after close unexpectedly succeeded")
        } catch let error as RealtimeTransportError {
            #expect(error == .closed)
        }
    }

    private static func frame(of message: URLSessionWebSocketTask.Message) -> RealtimeFrame {
        switch message {
        case .string(let text): .text(text)
        case .data(let data): .binary(data)
        @unknown default: .text("unknown message")
        }
    }

    @Test func publicConnectionCarriesBothFrameKindsInOrderAndClosesTheTransportOnce() async throws {
        let task = TaskSpy(messages: [.data(Data([9])), .string("reply")])
        let session = SessionSpy(task: task)
        let connection = RealtimeConnection(
            transport: URLSessionRealtimeTransport(
                request: URLRequest(url: URL(string: "wss://example.test/realtime")!), session: session))

        try await connection.send(.text("hello"))
        try await connection.send(.binary(Data([1, 2])))
        #expect(try await connection.receive() == .binary(Data([9])))
        #expect(try await connection.receive() == .text("reply"))
        #expect(task.sentMessages.map(Self.frame(of:)) == [.text("hello"), .binary(Data([1, 2]))])

        await connection.close()
        await connection.close()
        #expect(task.cancelCount == 1)
        #expect(session.invalidateCount == 1)
    }

    @Test func publicConnectionRefusesWorkAfterCloseWithTheNamedError() async throws {
        let task = TaskSpy(messages: [.string("never read")])
        let connection = RealtimeConnection(
            transport: URLSessionRealtimeTransport(
                request: URLRequest(url: URL(string: "wss://example.test/realtime")!),
                session: SessionSpy(task: task)))
        await connection.close()

        await #expect(throws: RealtimeTransportError.closed) { try await connection.send(.text("late")) }
        await #expect(throws: RealtimeTransportError.closed) { _ = try await connection.receive() }
        #expect(task.sentMessages.isEmpty)
    }

    @Test func publicConnectionFailuresNeverEchoTheRequestCredentials() async throws {
        let task = TaskSpy(
            receiveFailure: NSError(
                domain: "transport", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Authorization: Bearer fixture-secret"]))
        var request = URLRequest(url: URL(string: "wss://example.test/realtime")!)
        request.setValue("Bearer fixture-secret", forHTTPHeaderField: "Authorization")
        let connection = RealtimeConnection(
            transport: URLSessionRealtimeTransport(request: request, session: SessionSpy(task: task)))

        let error = await #expect(throws: RealtimeTransportError.self) { _ = try await connection.receive() }

        #expect(error == .operationFailed)
        #expect(String(describing: error).contains("fixture-secret") == false)
    }

    @Test func publicConnectionSurfacesHandshakeHTTPStatusWithoutLeakingSecrets() async throws {
        let url = URL(string: "wss://example.test/realtime")!
        let rejected = HTTPURLResponse(
            url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "12"])
        let task = TaskSpy(
            receiveFailure: NSError(
                domain: "transport", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Authorization: Bearer secret-key"]),
            httpResponse: rejected)
        var request = URLRequest(url: url)
        request.setValue("Bearer secret-key", forHTTPHeaderField: "Authorization")
        let connection = RealtimeConnection(
            transport: URLSessionRealtimeTransport(request: request, session: SessionSpy(task: task)))

        let error = await #expect(throws: RealtimeTransportError.self) { _ = try await connection.receive() }

        #expect(error == .handshakeRejected(status: 429, retryAfter: "12"))
        #expect(String(describing: error).contains("secret-key") == false)
    }

    @Test func publicConnectionSurfacesPeerCloseReasonWithSecretsRedacted() async throws {
        let url = URL(string: "wss://example.test/realtime")!
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: 3_000) ?? .abnormalClosure
        let task = TaskSpy(
            receiveFailure: NSError(domain: NSPOSIXErrorDomain, code: 57),
            closeCode: closeCode,
            closeReason: Data("invalid_api_key: sk-secret-echo-123456".utf8))
        let connection = RealtimeConnection(
            transport: URLSessionRealtimeTransport(request: URLRequest(url: url), session: SessionSpy(task: task)))

        let error = await #expect(throws: RealtimeTransportError.self) { _ = try await connection.receive() }

        #expect(error == .closedByPeer(code: 3_000, reason: "invalid_api_key: ***"))
        #expect(String(describing: error).contains("sk-secret-echo-123456") == false)

        let emptyTask = TaskSpy(
            receiveFailure: NSError(domain: NSPOSIXErrorDomain, code: 57),
            closeCode: closeCode,
            closeReason: Data())
        let emptyConnection = RealtimeConnection(
            transport: URLSessionRealtimeTransport(request: URLRequest(url: url), session: SessionSpy(task: emptyTask)))

        let emptyError = await #expect(throws: RealtimeTransportError.self) { _ = try await emptyConnection.receive() }
        #expect(emptyError == .operationFailed)
    }

    @Test func scriptedTransportCapturesOrderedFramesAndCounters() async throws {
        let transport = ScriptedRealtimeTransport(frames: [.text("one"), .binary(Data([2]))])
        try await transport.send(.text("a"))
        try await transport.send(.binary(Data([3])))
        #expect(try await transport.receive() == .text("one"))
        #expect(try await transport.receive() == .binary(Data([2])))
        #expect(await transport.sentFrames() == [.text("a"), .binary(Data([3]))])
        #expect(await transport.sendCount() == 2)
        #expect(await transport.receiveCount() == 2)
        #expect(await transport.maximumConcurrentReceiveCount() == 1)
        await transport.close()
        #expect(await transport.isClosed())
    }
}

extension URLSessionRealtimeTransport {
    fileprivate func receiveFailureIsClosed() async -> Bool {
        do {
            _ = try await receive()
            return false
        } catch let error as RealtimeTransportError {
            return error == .closed
        } catch {
            return false
        }
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
