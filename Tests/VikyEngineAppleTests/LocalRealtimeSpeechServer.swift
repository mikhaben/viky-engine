import Foundation
import Network
import Synchronization
import VikyEngineCore

final class AsyncGate: Sendable {
    private enum State {
        case open
        case waiting([CheckedContinuation<Void, Never>])
        case signalled
    }

    private let state = Mutex<State>(.open)

    func signal() {
        let waiters = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            switch current {
            case .open:
                current = .signalled
                return []
            case .waiting(let list):
                current = .signalled
                return list
            case .signalled:
                return []
            }
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { current -> Bool in
                switch current {
                case .open:
                    current = .waiting([continuation])
                    return false
                case .waiting(var list):
                    list.append(continuation)
                    current = .waiting(list)
                    return false
                case .signalled:
                    return true
                }
            }
            if resumeNow { continuation.resume() }
        }
    }
}

final class LocalRealtimeSpeechServer: @unchecked Sendable {
    final class Socket: @unchecked Sendable {
        private let connection: NWConnection
        private let closed = Mutex(false)

        init(_ connection: NWConnection) {
            self.connection = connection
        }

        func sendText(_ text: String) {
            guard closed.withLock({ $0 }) == false else { return }
            let context = NWConnection.ContentContext(
                identifier: "ws-text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            connection.send(
                content: Data(text.utf8), contentContext: context, isComplete: true,
                completion: .contentProcessed { _ in })
        }

        func sendJSON(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
            sendText(String(decoding: data, as: UTF8.self))
        }

        func close(code: UInt16, reason: String?) {
            let shouldClose = closed.withLock { flag -> Bool in
                guard flag == false else { return false }
                flag = true
                return true
            }
            guard shouldClose else { return }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
            metadata.closeCode = .privateCode(code)
            let context = NWConnection.ContentContext(identifier: "ws-close", metadata: [metadata])
            let payload = reason.map { Data($0.utf8) }
            connection.send(
                content: payload, contentContext: context, isComplete: true,
                completion: .contentProcessed { [connection] _ in connection.cancel() })
        }

        func drop() {
            let shouldClose = closed.withLock { flag -> Bool in
                guard flag == false else { return false }
                flag = true
                return true
            }
            guard shouldClose else { return }
            connection.cancel()
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "local-realtime-tts-server")
    private let handler: @Sendable (Int, AsyncStream<String>, Socket) async -> Void
    private let onConnectionClosed: (@Sendable (Int) -> Void)?
    private let connections = Mutex<[NWConnection]>([])
    private let counter = Mutex(0)
    private let active = Mutex(0)

    var connectionCount: Int { counter.withLock { $0 } }
    var activeConnections: Int { active.withLock { $0 } }

    init(
        onConnectionClosed: (@Sendable (Int) -> Void)? = nil,
        handler: @escaping @Sendable (Int, AsyncStream<String>, Socket) async -> Void
    ) throws {
        self.onConnectionClosed = onConnectionClosed
        self.handler = handler
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 4 * 1024 * 1024
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [self] connection in
            connections.withLock { $0.append(connection) }
            let id = counter.withLock { value -> Int in
                value += 1
                return value
            }
            active.withLock { $0 += 1 }
            let (frames, continuation) = AsyncStream<String>.makeStream()
            let socket = Socket(connection)
            let finished = Mutex(false)
            let markClosed: @Sendable () -> Void = { [self] in
                let first = finished.withLock { flag -> Bool in
                    guard flag == false else { return false }
                    flag = true
                    return true
                }
                guard first else { return }
                continuation.finish()
                active.withLock { $0 = max(0, $0 - 1) }
                onConnectionClosed?(id)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .cancelled, .failed:
                    markClosed()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            Task { await handler(id, frames, socket) }
            readLoop(from: connection, continuation: continuation, markClosed: markClosed)
        }
        let ready = AsyncGate()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.start(queue: queue)
        await ready.wait()
        guard let port = listener.port?.rawValue,
            let url = URL(string: "ws://127.0.0.1:\(port)/v1/realtime")
        else {
            throw EngineFailure(module: .tts, kind: .recoverable, code: "test-server", message: "bad ws server url")
        }
        return url
    }

    func stop() {
        listener.cancel()
        connections.withLock { list in
            for connection in list { connection.cancel() }
        }
    }

    private func readLoop(
        from connection: NWConnection,
        continuation: AsyncStream<String>.Continuation,
        markClosed: @escaping @Sendable () -> Void
    ) {
        connection.receiveMessage { [self] data, context, isComplete, error in
            let metadata =
                context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            if let error {
                _ = error
                connection.cancel()
                markClosed()
                return
            }
            if metadata?.opcode == .close {
                connection.cancel()
                markClosed()
                return
            }
            if let data, data.isEmpty == false {
                continuation.yield(String(decoding: data, as: UTF8.self))
            } else if isComplete {
                connection.cancel()
                markClosed()
                return
            }
            readLoop(from: connection, continuation: continuation, markClosed: markClosed)
        }
    }
}

final class LocalHTTPRejectionServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "local-http-rejection-server")
    private let statusLine: String
    private let extraHeaders: [String]
    private let connections = Mutex<[NWConnection]>([])

    init(statusLine: String, extraHeaders: [String] = []) throws {
        self.statusLine = statusLine
        self.extraHeaders = extraHeaders
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [self] connection in
            connections.withLock { $0.append(connection) }
            connection.start(queue: queue)
            readUpgrade(from: connection, buffer: Data())
        }
        let ready = AsyncGate()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.start(queue: queue)
        await ready.wait()
        guard let port = listener.port?.rawValue,
            let url = URL(string: "ws://127.0.0.1:\(port)/v1/realtime")
        else {
            throw EngineFailure(module: .tts, kind: .recoverable, code: "test-server", message: "bad rejection url")
        }
        return url
    }

    func stop() {
        listener.cancel()
        connections.withLock { list in
            for connection in list { connection.cancel() }
        }
    }

    private func readUpgrade(from connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            var next = buffer
            if let data { next.append(data) }
            if next.range(of: Data("\r\n\r\n".utf8)) != nil {
                var response = "HTTP/1.1 \(statusLine)\r\n"
                for header in extraHeaders { response += "\(header)\r\n" }
                response += "Content-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(
                    content: Data(response.utf8),
                    completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            if error == nil && isComplete == false {
                readUpgrade(from: connection, buffer: next)
            }
        }
    }
}
