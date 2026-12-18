import Foundation
import NIOCore
import NIOWebSocket
import VikyEngineCore

/// Identifies one connected client for the lifetime of its connection.
struct ClientID: Hashable, Sendable {
    let rawValue: UInt64
}

/// The canonical stamper and the fan-out: one sequence space, one encode, identical bytes to every
/// client.
///
/// **One sequence space.** `seq` numbers *everything the server ever sends* — the session's events
/// and the per-client `server.error` frames alike — and `at` is milliseconds since the server
/// started. A client therefore sees a strictly increasing `seq` with gaps in it: the numbers it is
/// missing were spent on frames addressed to somebody else, or produced while it was not yet
/// connected. Its first frame's `seq` is how it can tell how much it missed.
///
/// Stamping, encoding, and queueing all happen inside one non-suspending call on this actor, which
/// is what makes "strictly increasing" true *per client* rather than merely true on average: two
/// frames can never be numbered in one order and queued in another.
///
/// **One encode.** Each event is serialized once and the same `ByteBuffer` goes to every client, so
/// two consumers' transcripts are byte-comparable — the property multi-client debugging is built on.
actor FrameBroadcaster {
    private let capacityPerClient: Int
    private let allocator = ByteBufferAllocator()
    private let epoch = ContinuousClock.now

    /// Sorted keys so two clients' captures, and a capture and a golden fixture, diff cleanly.
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private var seq: UInt64 = 0
    private var nextClientID: UInt64 = 0
    private var clients: [ClientID: ClientMailbox] = [:]
    private var closedReason: String?

    init(capacityPerClient: Int) {
        self.capacityPerClient = capacityPerClient
    }

    // MARK: - Membership

    /// A client that finished its handshake while the server was closing gets a mailbox that is
    /// already closed, rather than one nobody will ever write to.
    ///
    /// The window is real: an upgrade completes on the socket before the connection has registered
    /// here, so `stop()` can land in between. `EventBus` answers a late subscriber the same way — a
    /// clean end beats a stream that never produces.
    func register() -> ClientMailbox {
        nextClientID += 1
        let mailbox = ClientMailbox(id: ClientID(rawValue: nextClientID), capacity: capacityPerClient)
        guard let closedReason else {
            clients[mailbox.id] = mailbox
            return mailbox
        }
        mailbox.close(code: .normalClosure, reason: closedReason)
        return mailbox
    }

    func unregister(_ id: ClientID) {
        clients.removeValue(forKey: id)
    }

    /// The clients the fan-out is still addressing. Read by the socket tests and by nothing else:
    /// a client dropping out of this table *is* the moment its cap fired, and that moment is
    /// otherwise invisible from outside — the alternative in a test is a sleep, which is how a suite
    /// becomes a coin toss.
    var clientCount: Int { clients.count }

    /// Closes every client, letting whatever is already queued for each of them go out first, and
    /// leaves the reason behind for anyone still arriving.
    func closeAll(reason: String) {
        closedReason = reason
        for mailbox in clients.values {
            mailbox.close(code: .normalClosure, reason: reason)
        }
        clients.removeAll()
    }

    // MARK: - Sending

    /// Stamps one event, encodes it once, and hands the same bytes to every client.
    func broadcast(_ event: EngineEvent) {
        // The counter advances even with nobody connected: it counts the frames the server produced,
        // which is what makes a late joiner's first `seq` mean something. Encoding, which is the
        // expensive half, does not.
        seq += 1
        guard !clients.isEmpty else { return }
        guard let frame = encode(EventFrame(seq: seq, at: elapsedMilliseconds, event: event)) else { return }
        deliver(frame, to: Array(clients.keys))
    }

    /// A transport-level error, addressed to the client that caused it and numbered from the same
    /// space as every event, so a consumer can order it against them.
    func sendError(to id: ClientID, code: ServerErrorFrame.Code, message: String) {
        seq += 1
        guard clients[id] != nil else { return }
        let error = ServerErrorFrame(seq: seq, at: elapsedMilliseconds, code: code, message: message)
        guard let frame = encode(error) else { return }
        deliver(frame, to: [id])
    }

    /// Queueing never blocks and never waits on a socket. A client whose queue is full is dropped
    /// here and closed by its own writer, so one stalled consumer cannot hold up the pump or anyone
    /// else on it.
    ///
    /// One `WebSocketFrame` value is handed to everyone; it carries the one encoded `ByteBuffer`, so
    /// "the same bytes" survives all the way to the socket rather than only as far as this function.
    private func deliver(_ payload: ByteBuffer, to recipients: [ClientID]) {
        let frame = WebSocketFrame(fin: true, opcode: .text, data: payload)
        var refused: [ClientID] = []
        for id in recipients {
            guard let mailbox = clients[id] else { continue }
            if !mailbox.enqueue(frame) { refused.append(id) }
        }
        for id in refused { clients.removeValue(forKey: id) }
    }

    private func encode(_ value: some Encodable) -> ByteBuffer? {
        // The only frame that can refuse to encode is an `EventFrame` carrying `EngineEvent.unknown`,
        // which exists solely as a decoding outcome — a session never emits one. Skipping it keeps
        // one impossible event from taking down the transport for every client.
        guard let data = try? encoder.encode(value) else { return nil }
        return allocator.buffer(bytes: data)
    }

    private var elapsedMilliseconds: Double {
        durationMilliseconds(epoch.duration(to: ContinuousClock.now))
    }
}
