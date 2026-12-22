import Foundation
import VikyEngineCore

/// The only frame shape shared by the realtime connection and its WebSocket implementation.
public enum RealtimeFrame: Sendable, Equatable {
    case text(String)
    case binary(Data)
}

package protocol RealtimeTransport: Sendable {
    func send(_ frame: RealtimeFrame) async throws
    func receive() async throws -> RealtimeFrame
    func close() async
}

package typealias RealtimeTransportFactory = @Sendable (URLRequest) -> any RealtimeTransport

public struct RealtimeConnection: Sendable {
    private let transport: any RealtimeTransport

    package init(transport: any RealtimeTransport) {
        self.transport = transport
    }

    public static func open(_ request: URLRequest) -> RealtimeConnection {
        RealtimeConnection(transport: URLSessionRealtimeTransport(request: request))
    }

    public func send(_ frame: RealtimeFrame) async throws {
        try await transport.send(frame)
    }

    public func receive() async throws -> RealtimeFrame {
        try await transport.receive()
    }

    public func close() async {
        await transport.close()
    }
}

/// The small Foundation seam the production wrapper needs. Keeping URLSession behind these
/// operations makes resume and close lifecycle testable without a socket or URLProtocol.
package protocol RealtimeWebSocketTasking: AnyObject, Sendable {
    var httpResponse: HTTPURLResponse? { get }
    var closeCode: URLSessionWebSocketTask.CloseCode { get }
    var closeReason: Data? { get }
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension RealtimeWebSocketTasking {
    package var httpResponse: HTTPURLResponse? { nil }
    package var closeCode: URLSessionWebSocketTask.CloseCode { .invalid }
    package var closeReason: Data? { nil }
}

package protocol RealtimeWebSocketSessioning: Sendable {
    func webSocketTask(with request: URLRequest) -> any RealtimeWebSocketTasking
    func invalidateAndCancel()
}

/// A pull-compatible actor wrapper around one URLSessionWebSocketTask.
package actor URLSessionRealtimeTransport: RealtimeTransport {
    private let task: any RealtimeWebSocketTasking
    private let session: any RealtimeWebSocketSessioning
    private var isClosed = false
    private var isReceiving = false

    package init(
        request: URLRequest,
        session: any RealtimeWebSocketSessioning = URLSessionRealtimeSession()
    ) {
        self.session = session
        self.task = session.webSocketTask(with: request)
        // URLSession does not begin a WebSocket until resume. This is intentionally in init so a
        // factory never returns a transport whose first send races a missing resume call.
        self.task.resume()
    }

    package func send(_ frame: RealtimeFrame) async throws {
        guard !isClosed else { throw RealtimeTransportError.closed }
        do {
            try await task.send(Self.message(for: frame))
        } catch {
            throw redacted(error)
        }
    }

    package func receive() async throws -> RealtimeFrame {
        guard !isClosed else { throw RealtimeTransportError.closed }
        guard !isReceiving else { throw RealtimeTransportError.concurrentReceive }
        isReceiving = true
        defer { isReceiving = false }
        do {
            return try Self.frame(from: await task.receive())
        } catch {
            throw redacted(error)
        }
    }

    package func close() async {
        guard !isClosed else { return }
        isClosed = true
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    private static func message(for frame: RealtimeFrame) -> URLSessionWebSocketTask.Message {
        switch frame {
        case .text(let text): .string(text)
        case .binary(let data): .data(data)
        }
    }

    private static func frame(from message: URLSessionWebSocketTask.Message) throws -> RealtimeFrame {
        switch message {
        case .string(let text): .text(text)
        case .data(let data): .binary(data)
        @unknown default: throw RealtimeTransportError.unknownMessage
        }
    }

    private func redacted(_ error: any Error) -> Error {
        if let error = error as? RealtimeTransportError { return error }
        if let http = task.httpResponse, http.statusCode != 101 {
            return RealtimeTransportError.handshakeRejected(
                status: http.statusCode,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        if task.closeCode != .invalid,
            let rawReason = task.closeReason, rawReason.isEmpty == false
        {
            let text = Redaction.message(
                String(decoding: rawReason.prefix(512), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines))
            if text.isEmpty == false {
                return RealtimeTransportError.closedByPeer(code: task.closeCode.rawValue, reason: text)
            }
        }
        return RealtimeTransportError.operationFailed
    }
}

public enum RealtimeTransportError: Error, Sendable, Equatable {
    case closed
    case concurrentReceive
    case unknownMessage
    case operationFailed
    case scriptExhausted
    case handshakeRejected(status: Int, retryAfter: String?)
    case closedByPeer(code: Int, reason: String?)
}

/// URLSession's concrete objects are Objective-C reference types. They are only touched through
/// the actor above; the unchecked marker records that ownership rather than making the URLSession
/// object part of the public/package contract.
package final class URLSessionRealtimeSession: RealtimeWebSocketSessioning, @unchecked Sendable {
    private let session: URLSession
    package let configuration: URLSessionConfiguration

    package init(configuration: URLSessionConfiguration = .ephemeral) {
        // `.ephemeral` only makes these stores in-memory; it does not remove them. A realtime socket
        // authenticates with a Bearer header and caches nothing, so the cache, cookie jar, and
        // credential store are detached outright rather than kept as unused per-session copies.
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        self.configuration = configuration
        self.session = URLSession(configuration: configuration)
    }

    package func webSocketTask(with request: URLRequest) -> any RealtimeWebSocketTasking {
        URLSessionRealtimeTask(task: session.webSocketTask(with: request))
    }

    package func invalidateAndCancel() { session.invalidateAndCancel() }
}

private final class URLSessionRealtimeTask: RealtimeWebSocketTasking, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) { self.task = task }

    var httpResponse: HTTPURLResponse? { task.response as? HTTPURLResponse }
    var closeCode: URLSessionWebSocketTask.CloseCode { task.closeCode }
    var closeReason: Data? { task.closeReason }

    func resume() { task.resume() }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await task.send(message)
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await task.receive()
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        task.cancel(with: closeCode, reason: reason)
    }
}
