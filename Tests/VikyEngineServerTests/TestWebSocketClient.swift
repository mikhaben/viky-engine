import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import Synchronization

/// A WebSocket client, written for this suite against swift-nio's own typed upgrade path.
///
/// It exists because the facade's contract is only worth what a second implementation can observe:
/// every test here drives a real socket and asserts on bytes that actually crossed it. Two things it
/// does that a convenience client would not — mask its outbound frames (RFC 6455 requires it of
/// clients, and NIO's encoder will happily omit it) and, on request, *stop reading*, which is the
/// shape of the slow consumer the server's cap exists for.
///
/// Every wait is bounded. A hang in the server has to fail a test, not wedge the run.
final class TestWebSocketClient: Sendable {

    enum Failure: Error, CustomStringConvertible {
        case notUpgraded
        case timedOut(String, Double)
        case ended(String, delivered: Int)
        case unexpectedFrame(String, WebSocketOpcode)

        var description: String {
            switch self {
            case .notUpgraded:
                return "the server refused the WebSocket upgrade"
            case .timedOut(let what, let seconds):
                return "waited \(seconds)s for \(what) and it never came"
            case .ended(let what, let delivered):
                return "the connection ended after \(delivered) frame(s), still waiting for \(what)"
            case .unexpectedFrame(let what, let opcode):
                return "expected \(what), got a \(opcode) frame"
            }
        }
    }

    private enum Outcome: Sendable {
        case websocket(NIOAsyncChannel<WebSocketFrame, WebSocketFrame>)
        case notUpgraded
    }

    private let channel: any Channel
    private let outgoing: AsyncStream<WebSocketFrame>.Continuation
    private let release: AsyncStream<Void>.Continuation?
    private let received = Mutex<[WebSocketFrame]>([])
    private let ended = Mutex(false)
    /// Every frame this client was handed, ever. Only a failure message reads it — a client that
    /// stopped mid-stream is a lot easier to diagnose when it says how far it got.
    private let delivered = Mutex(0)

    // MARK: - Connecting

    /// - Parameters:
    ///   - holdReads: when `true` the client does not touch the wire until ``startReading()``. The
    ///     upgrade still completes — it is the frames afterwards that pile up, first in the async
    ///     channel's own small buffer and then in the kernel, until the server's writes block.
    ///   - receiveBufferBytes: pins `SO_RCVBUF` before connecting, which also switches off Darwin's
    ///     receive-buffer autotuning. Only the slow-consumer test needs it, and only to keep the
    ///     amount of traffic that test has to generate small.
    static func connect(
        port: Int,
        token: String? = nil,
        holdReads: Bool = false,
        receiveBufferBytes: Int? = nil
    ) async throws -> TestWebSocketClient {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "127.0.0.1:\(port)")
        headers.add(name: "Content-Length", value: "0")
        if let token { headers.add(name: "Authorization", value: "Bearer \(token)") }
        let request = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: headers)

        var bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        if let receiveBufferBytes {
            bootstrap = bootstrap.channelOption(.socketOption(.so_rcvbuf), value: CInt(receiveBufferBytes))
        }

        let upgrade: EventLoopFuture<Outcome> =
            try await bootstrap
            .connect(host: "127.0.0.1", port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    let upgrader = NIOTypedWebSocketClientUpgrader<Outcome>(
                        // NIO's decoders default to a 16 KiB frame limit and the facade sends event
                        // frames whole — one long transcript is bigger than that. The ceiling is the
                        // consuming client's to choose, and this one chooses generously; a browser's
                        // WebSocket has no comparable limit.
                        maxFrameSize: 1 << 24,
                        upgradePipelineHandler: { channel, _ in
                            channel.eventLoop.makeCompletedFuture {
                                Outcome.websocket(try NIOAsyncChannel(wrappingChannelSynchronously: channel))
                            }
                        }
                    )
                    let configuration = NIOTypedHTTPClientUpgradeConfiguration(
                        upgradeRequestHead: request,
                        upgraders: [upgrader],
                        notUpgradingCompletionHandler: { channel in
                            channel.eventLoop.makeCompletedFuture { Outcome.notUpgraded }
                        }
                    )
                    return try channel.pipeline.syncOperations.configureUpgradableHTTPClientPipeline(
                        configuration: .init(upgradeConfiguration: configuration)
                    )
                }
            }

        guard case .websocket(let websocket) = try await upgrade.get() else { throw Failure.notUpgraded }
        return TestWebSocketClient(websocket, holdReads: holdReads)
    }

    private init(_ websocket: NIOAsyncChannel<WebSocketFrame, WebSocketFrame>, holdReads: Bool) {
        let (outgoingFrames, outgoing) = AsyncStream<WebSocketFrame>.makeStream()
        self.outgoing = outgoing
        self.channel = websocket.channel

        let gate: AsyncStream<Void>?
        if holdReads {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            gate = stream
            self.release = continuation
        } else {
            gate = nil
            self.release = nil
        }

        Task { [self] in
            do {
                try await websocket.executeThenClose { inbound, outbound in
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            for await frame in outgoingFrames { try await outbound.write(frame) }
                        }
                        group.addTask {
                            if let gate { for await _ in gate {} }
                            for try await frame in inbound {
                                self.received.withLock { $0.append(frame) }
                                self.delivered.withLock { $0 += 1 }
                            }
                        }
                        try await group.next()
                        group.cancelAll()
                    }
                }
            } catch {
                // The server closed, or the socket did. Either way there is nothing left to read and
                // the waiters below are about to be told so.
            }
            self.ended.withLock { $0 = true }
        }
    }

    // MARK: - Sending

    func send(text: String) {
        send(opcode: .text, ByteBuffer(string: text))
    }

    func send(binary bytes: [UInt8]) {
        send(opcode: .binary, ByteBuffer(bytes: bytes))
    }

    func ping(_ text: String) {
        send(opcode: .ping, ByteBuffer(string: text))
    }

    /// A frame exactly as asked for — a non-final text frame, a continuation, a reserved opcode.
    /// The server's answer to a frame no consumer should ever send is part of its contract too.
    func send(opcode: WebSocketOpcode, fin: Bool = true, text: String) {
        outgoing.yield(
            WebSocketFrame(fin: fin, opcode: opcode, maskKey: .random(), data: ByteBuffer(string: text))
        )
    }

    private func send(opcode: WebSocketOpcode, _ data: ByteBuffer) {
        // Masked: RFC 6455 requires it of every client-to-server frame, and NIO leaves the choice to
        // the caller. An unmasked frame here would be testing a server nobody will ever talk to.
        outgoing.yield(WebSocketFrame(fin: true, opcode: opcode, maskKey: .random(), data: data))
    }

    /// Lets a client built with `holdReads` start draining.
    func startReading() {
        release?.finish()
    }

    func close() async {
        outgoing.finish()
        try? await channel.close().get()
    }

    // MARK: - Receiving

    func next(within seconds: Double = 5, _ what: String = "a frame") async throws -> WebSocketFrame {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            // Buffer first, then the end flag: frames that arrived before the connection closed are
            // still owed to the caller.
            if let frame = received.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return frame }
            if ended.withLock({ $0 }) {
                throw Failure.ended(what, delivered: delivered.withLock { $0 })
            }
            guard ContinuousClock.now < deadline else { throw Failure.timedOut(what, seconds) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The next text frame's payload, verbatim — the bytes the server put on the wire.
    func nextText(within seconds: Double = 5, _ what: String = "a text frame") async throws -> String {
        let frame = try await next(within: seconds, what)
        guard frame.opcode == .text else { throw Failure.unexpectedFrame(what, frame.opcode) }
        return String(buffer: frame.unmaskedData)
    }

    /// Reads until the close arrives, discarding whatever is still in flight ahead of it.
    func closure(within seconds: Double = 20) async throws -> (code: WebSocketErrorCode, reason: String) {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while true {
            let remaining = (deadline - ContinuousClock.now) / .seconds(1)
            guard remaining > 0 else { throw Failure.timedOut("a close frame", seconds) }
            let frame = try await next(within: remaining, "a close frame")
            guard frame.opcode == .connectionClose else { continue }
            var payload = frame.unmaskedData
            let code = payload.readWebSocketErrorCode() ?? .unknown(0)
            return (code, payload.readString(length: payload.readableBytes) ?? "")
        }
    }
}

/// A hand-written HTTP upgrade request over a bare TCP socket.
///
/// The point is to see the answer a client that never becomes a WebSocket gets: a real client's
/// upgrade machinery reports "no upgrade" and throws the status away, and the status is exactly what
/// the auth decision is expressed in.
enum RawHTTP {

    static func upgradeRequest(port: Int, token: String? = nil, origin: String? = nil) async throws -> String {
        var request = """
            GET / HTTP/1.1\r
            Host: 127.0.0.1:\(port)\r
            Upgrade: websocket\r
            Connection: Upgrade\r
            Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r
            Sec-WebSocket-Version: 13\r

            """
        if let token { request += "Authorization: Bearer \(token)\r\n" }
        if let origin { request += "Origin: \(origin)\r\n" }
        return try await send(request + "\r\n", to: port)
    }

    static func plainGet(port: Int) async throws -> String {
        try await send("GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n", to: port)
    }

    /// Writes one request and reads until the response headers are complete.
    private static func send(_ request: String, to port: Int) async throws -> String {
        let connection: NIOAsyncChannel<ByteBuffer, ByteBuffer> = try await ClientBootstrap(
            group: MultiThreadedEventLoopGroup.singleton
        )
        .connect(host: "127.0.0.1", port: port) { channel in
            channel.eventLoop.makeCompletedFuture {
                try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            }
        }

        return try await connection.executeThenClose { inbound, outbound in
            try await outbound.write(ByteBuffer(string: request))
            var response = ""
            for try await chunk in inbound {
                response += String(buffer: chunk)
                if response.contains("\r\n\r\n") { break }
            }
            return response
        }
    }
}
