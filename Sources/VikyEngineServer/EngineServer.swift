import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import VikyEngineCore

/// The engine's second transport: a running ``EngineSession`` exposed over a local WebSocket.
///
/// Commands arrive as JSON text frames and decode through ``CommandFrame``; every event the session
/// emits leaves as one canonically stamped ``EventFrame``. The vocabulary is Core's — this target
/// adds no events and no commands, so a socket consumer and an in-process consumer program against
/// the identical contract.
///
/// **A view, not an owner.** The host assembled the session and the host ends it. When the session's
/// event stream finishes — a clean `shutdown()` or a fatal failure — the server closes every client
/// with a normal closure and stops accepting. It never calls `shutdown()` itself: two owners of one
/// lifecycle is how shutdown races are made.
///
/// **No replay.** `EngineSession.events()` vends a stream that starts at the moment of subscription,
/// so a client that connects mid-turn sees the rest of that turn and nothing before it. The frame
/// it arrives on carries the sequence number reached so far, which is how it can tell.
///
/// **No audio on the wire in v1.** `pushAudio` is an in-process escape hatch and is deliberately not
/// in the command vocabulary; synthesis chunks are not transported either. The host owns the
/// microphone and the speaker, and the dictation contract works end to end without either crossing
/// the socket.
///
/// **Call ``stop()``.** The listening socket and the two tasks behind it are not anchored to this
/// object's lifetime, so dropping a running server leaves the port bound for the life of the process.
public actor EngineServer {

    /// How the socket is exposed. Every field is a decision a host might have to make; nothing here
    /// is discovered by a consumer at runtime.
    public struct Configuration: Sendable {
        /// The interface to bind. Loopback by default — a local engine socket has the same threat
        /// model as a local MCP listener, and a wider bind should be something somebody typed.
        public var host: String

        /// `0` binds an ephemeral port; ``EngineServer/start()`` returns the one the kernel chose.
        public var port: Int

        /// When set, the upgrade request must carry `Authorization: Bearer <token>` or is answered
        /// with a plain HTTP 401 and closed — before the upgrade, so an unauthorized client never
        /// sees a frame. Value-captured at ``EngineServer/start()``: rotating the token means
        /// restarting the server.
        public var token: String?

        /// Frames handed to one client but not yet written to its socket. The frame that would
        /// exceed this closes that client instead of being buffered, and the close names the number.
        ///
        /// Receipt: the busiest stream the engine emits is `audio.level`, throttled by
        /// `SessionPolicy.levelEventInterval` (0.2 s) to five frames a second. 1 024 frames is about
        /// 3.4 minutes of the loudest the engine ever gets; a consumer that far behind is not
        /// catching up, and buffering for it silently is the alternative this exists to refuse.
        ///
        /// A client can raise that rate on everyone by sending `session.configure` with a shorter
        /// `levelEventInterval` — the policy is part of the command vocabulary — so the receipt holds
        /// for the default policy, not for every policy.
        public var maxQueuedFramesPerClient: Int

        /// Ceiling on one inbound frame, in bytes. A larger frame is a protocol error: NIO closes the
        /// connection with 1009 before this target sees it, so it cannot be answered with a
        /// `server.error`.
        ///
        /// Receipt: the largest command in the vocabulary is `speak`, and its payload is text. 1 MiB
        /// is around 170 000 words — roughly nineteen hours of speech at 150 wpm — so no legitimate
        /// command reaches it. NIO's own default is 16 KiB, which a long `speak` genuinely can hit;
        /// that is the number this one exists to replace.
        public var maxCommandFrameBytes: Int

        public init(
            host: String = "127.0.0.1",
            port: Int = 0,
            token: String? = nil,
            maxQueuedFramesPerClient: Int = 1_024,
            maxCommandFrameBytes: Int = 1 << 20
        ) {
            // A zero or negative cap accepts connections and drops them on their first frame, with a
            // reason that reads like the consumer's bug. Fail where the mistake was made instead.
            precondition(maxQueuedFramesPerClient > 0, "maxQueuedFramesPerClient must be at least 1")
            precondition(maxCommandFrameBytes > 0, "maxCommandFrameBytes must be at least 1")
            self.host = host
            self.port = port
            self.token = token
            self.maxQueuedFramesPerClient = maxQueuedFramesPerClient
            self.maxCommandFrameBytes = maxCommandFrameBytes
        }
    }

    private let session: any SessionEndpoint
    private let configuration: Configuration

    /// `starting` exists because binding is asynchronous: a `stop()` that lands while the socket is
    /// coming up has to win, or the server it was told to stop comes up behind it.
    private enum Lifecycle { case idle, starting, running, stopped }
    private var lifecycle: Lifecycle = .idle

    private var listener: (any Channel)?
    private var acceptTask: Task<Void, any Error>?
    private var pumpTask: Task<Void, Never>?
    private var broadcaster: FrameBroadcaster?

    public init(session: EngineSession, configuration: Configuration = Configuration()) {
        self.session = session
        self.configuration = configuration
    }

    public init(endpoint: any SessionEndpoint, configuration: Configuration = Configuration()) {
        self.session = endpoint
        self.configuration = configuration
    }

    // MARK: - Lifecycle

    /// Binds the socket and starts the pump. Returns the bound port — the only way to learn it when
    /// ``Configuration/port`` is `0`.
    ///
    /// Single-use: a server starts once and stops once. Build another one rather than restarting a
    /// stopped one, so the sequence space a client is reading cannot silently begin again at 1.
    @discardableResult
    public func start() async throws -> Int {
        guard lifecycle == .idle else { throw EngineServerError.notStartable }
        lifecycle = .starting

        let broadcaster = FrameBroadcaster(capacityPerClient: configuration.maxQueuedFramesPerClient)
        let token = configuration.token
        let maxFrameSize = configuration.maxCommandFrameBytes
        let session = self.session

        // Subscribed before the socket exists: events are not replayed, so the pump has to be
        // watching before anyone can ask the session for anything.
        let events = await session.events()

        let listener: NIOAsyncChannel<EventLoopFuture<UpgradeOutcome>, Never>
        do {
            listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .bind(host: configuration.host, port: configuration.port) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try Self.configureUpgrade(on: channel, token: token, maxFrameSize: maxFrameSize)
                    }
                }
        } catch {
            // Only a server still starting goes back to idle: a `stop()` that landed while the bind
            // was in flight has already had the last word, and a failed bind must not undo it.
            if lifecycle == .starting { lifecycle = .idle }
            throw error
        }

        // A stop that landed mid-bind wins; otherwise a portless address is the only way to be here
        // without a port to report.
        let wasStopped = lifecycle != .starting
        guard !wasStopped, let port = listener.channel.localAddress?.port else {
            try? await listener.channel.close()
            if !wasStopped { lifecycle = .idle }
            throw wasStopped ? EngineServerError.notStartable : EngineServerError.noBoundPort
        }

        self.broadcaster = broadcaster
        self.listener = listener.channel
        acceptTask = Task {
            try await Self.accept(on: listener, session: session, broadcaster: broadcaster)
        }
        pumpTask = Task { [weak self] in
            // The pump: one subscriber, one encode per event, the same bytes to everyone.
            for await event in events { await broadcaster.broadcast(event) }
            // The stream finished, which only shutdown or a fatal failure does.
            await self?.sessionEnded()
        }
        lifecycle = .running
        return port
    }

    /// Stops accepting and closes every client with a normal closure. Idempotent, and it never
    /// touches the session — the host owns that.
    ///
    /// It returns without waiting for the close frames to land, because waiting on a client that has
    /// stopped reading is waiting forever. Two things therefore outlive it until their peer goes
    /// away: a client wedged mid-write, and a socket that connected but never sent a request. The
    /// mailbox closes before the server returns, and each reader stops ingesting at the next frame
    /// boundary. A handshake deadline is what would reclaim a socket that never sends a request, and
    /// its duration is a number this version has not measured.
    public func stop() async {
        let wasRunning = lifecycle == .running
        // Claimed even from `.idle` and `.starting`: a stop that lands mid-bind has to be able to
        // stop the server that bind is about to produce.
        lifecycle = .stopped
        guard wasRunning else { return }
        await closeDown(reason: "the server was stopped")
    }

    /// How many clients the fan-out is still addressing. Internal: see ``FrameBroadcaster/clientCount``.
    var connectedClients: Int {
        get async { await broadcaster?.clientCount ?? 0 }
    }

    /// The session's stream ended — shutdown or a fatal failure. Everything the server owns comes
    /// down; the session, which is not its to end, is left exactly as it is.
    private func sessionEnded() async {
        guard lifecycle == .running else { return }
        lifecycle = .stopped
        await closeDown(reason: "the engine session ended")
    }

    private func closeDown(reason: String) async {
        // Accepting stops first: a client must not connect into a server that is already closing
        // everyone else out.
        listener?.close(promise: nil)
        listener = nil

        await broadcaster?.closeAll(reason: reason)
        broadcaster = nil

        pumpTask?.cancel()
        pumpTask = nil

        // The accept task is released, not cancelled. It ends on its own once the listening channel
        // is closed and its connections have written the close frames just queued for them;
        // cancelling it here would truncate exactly the frame that tells a client why it is going.
        acceptTask = nil
    }

    // MARK: - Accepting

    private static func accept(
        on listener: NIOAsyncChannel<EventLoopFuture<UpgradeOutcome>, Never>,
        session: any SessionEndpoint,
        broadcaster: FrameBroadcaster
    ) async throws {
        // Discarding: a finished connection's result is nothing anyone reads, and a plain task group
        // would hold every one of them for the life of the server.
        try await withThrowingDiscardingTaskGroup { group in
            try await listener.executeThenClose { inbound in
                for try await outcome in inbound {
                    group.addTask {
                        await Self.serve(outcome, session: session, broadcaster: broadcaster)
                    }
                }
            }
        }
    }

    private static func serve(
        _ outcome: EventLoopFuture<UpgradeOutcome>,
        session: any SessionEndpoint,
        broadcaster: FrameBroadcaster
    ) async {
        do {
            switch try await outcome.get() {
            case .websocket(let channel):
                await ClientConnection(session: session, broadcaster: broadcaster).run(channel)
            case .refused(let channel, let response):
                try await Self.refuse(channel, with: response)
            }
        } catch {
            // A connection that died before it was usable. There is nobody left to tell, and the
            // engine never heard of it — dropping it is the whole of the handling.
        }
    }

    /// Answers a refused upgrade in plain HTTP and closes.
    private static func refuse(
        _ channel: NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>,
        with head: HTTPResponseHead
    ) async throws {
        try await channel.executeThenClose { inbound, outbound in
            // The request is read to its end before the answer goes out: closing a socket that still
            // has unread bytes in it is what turns a 401 into a connection reset the client never
            // gets to read.
            for try await part in inbound {
                if case .end = part { break }
            }
            try await outbound.write(contentsOf: [.head(head), .end(nil)])
        }
    }

    // MARK: - Upgrade

    /// Builds one accepted connection's pipeline: HTTP in, WebSocket out, with the bearer gate on
    /// the upgrade request itself.
    ///
    /// Runs on the child channel's event loop, which is what lets the refusal reason travel from
    /// `shouldUpgrade` (which sees the request) to `notUpgradingCompletionHandler` (which sees only
    /// the channel) in a loop-bound box rather than through shared mutable state.
    private static func configureUpgrade(
        on channel: any Channel,
        token: String?,
        maxFrameSize: Int
    ) throws -> EventLoopFuture<UpgradeOutcome> {
        let refusal = NIOLoopBoundBox<HTTPResponseStatus?>(nil, eventLoop: channel.eventLoop)

        let upgrader = NIOTypedWebSocketServerUpgrader<UpgradeOutcome>(
            maxFrameSize: maxFrameSize,
            shouldUpgrade: { channel, head in
                switch UpgradeAuthorization.refusal(for: head, token: token) {
                case .unauthorized:
                    refusal.value = .unauthorized
                case .forbiddenOrigin:
                    refusal.value = .forbidden
                case nil:
                    return channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                }
                // A nil header set refuses the upgrade. NIO writes nothing itself — the request falls
                // through to the not-upgrading handler below, which is where the answer is written
                // and where the connection ends.
                return channel.eventLoop.makeSucceededFuture(nil)
            },
            upgradePipelineHandler: { channel, _ in
                // The frame encoder, decoder, and protocol-error handler are already installed by
                // the upgrader; wrapping the channel is all that is left.
                channel.eventLoop.makeCompletedFuture {
                    UpgradeOutcome.websocket(try NIOAsyncChannel(wrappingChannelSynchronously: channel))
                }
            }
        )

        let upgrade = NIOTypedHTTPServerUpgradeConfiguration(
            upgraders: [upgrader],
            notUpgradingCompletionHandler: { channel in
                channel.eventLoop.makeCompletedFuture {
                    // No recorded refusal means this was never a WebSocket handshake — a browser, a
                    // health check, a curl. It is told what the port is for.
                    let status = refusal.value ?? .upgradeRequired
                    return UpgradeOutcome.refused(
                        try NIOAsyncChannel(wrappingChannelSynchronously: channel),
                        Self.response(status)
                    )
                }
            }
        )

        return try channel.pipeline.syncOperations.configureUpgradableHTTPServerPipeline(
            configuration: .init(upgradeConfiguration: upgrade)
        )
    }

    private static func response(_ status: HTTPResponseStatus) -> HTTPResponseHead {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        switch status {
        case .unauthorized:
            // RFC 7235: a 401 names the scheme it wants, so a client knows what to send next.
            headers.add(name: "WWW-Authenticate", value: "Bearer")
        case .upgradeRequired:
            headers.add(name: "Upgrade", value: "websocket")
        default:
            break
        }
        return HTTPResponseHead(version: .http1_1, status: status, headers: headers)
    }
}

/// What one accepted connection turned into.
enum UpgradeOutcome: Sendable {
    case websocket(NIOAsyncChannel<WebSocketFrame, WebSocketFrame>)
    /// The upgrade did not happen, and the HTTP answer to write before closing.
    case refused(NIOAsyncChannel<HTTPServerRequestPart, HTTPServerResponsePart>, HTTPResponseHead)
}

public enum EngineServerError: Error, CustomStringConvertible, Sendable {
    /// `start()` on a server that is already running, or has been stopped. An ``EngineServer`` is
    /// single-use.
    case notStartable
    /// The socket bound to an address with no port — a Unix-domain or otherwise portless address,
    /// which this server has no way to advertise.
    case noBoundPort

    public var description: String {
        switch self {
        case .notStartable:
            return "an EngineServer starts once and stops once; build another one rather than restarting this"
        case .noBoundPort:
            return "the socket bound to an address that has no port number to report"
        }
    }
}
