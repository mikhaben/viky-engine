import NIOCore
import NIOWebSocket
import Synchronization

/// One connected client's outbound side: a bounded queue between everything that wants to send this
/// client something and the single task that is allowed to.
///
/// **Single writer.** Event frames come from the fan-out and pongs come from this connection's own
/// reader, and both go through here, because two tasks writing to one socket have no ordering
/// relation to each other — and the one ordering rule a WebSocket has is that nothing may follow the
/// close frame.
///
/// **Bounded.** A stalled consumer must not be able to make the engine hold its history in memory,
/// and must not be able to slow anyone else down, so the frame that would exceed the cap closes that
/// client instead of being buffered — with a reason that names the number, because a limit nobody can
/// see is worse than no limit at all.
///
/// The count is of frames *handed over but not yet taken by the connection*: ``enqueue(_:)`` raises
/// it and ``delivered()`` lowers it when the writer accepts the frame. "Accepts" is the honest word —
/// NIO's async writer suspends while the channel is over its high-water mark rather than confirming
/// each byte on the socket, so the count grows exactly when a client has stopped draining and not
/// otherwise. A client reading at any pace at all never trips it.
final class ClientMailbox: Sendable {

    /// Why this client is being closed, and what to tell it.
    struct Closure: Sendable {
        let code: WebSocketErrorCode
        let reason: String
        /// Set only when the cap fired. The backlog that overran the queue is exactly what this
        /// client has already proved it cannot take, so it is dropped rather than delivered; every
        /// other kind of close still owes it what was stamped before the decision to close.
        let discardsBacklog: Bool
    }

    let id: ClientID

    private struct State {
        var queued = 0
        var isClosing = false
        var closure: Closure?
    }

    private let capacity: Int
    private let state = Mutex(State())
    private let continuation: AsyncStream<WebSocketFrame>.Continuation

    /// The writer's view: every accepted frame in order, then the stream ends and ``closure`` says
    /// what to send last.
    let frames: AsyncStream<WebSocketFrame>

    init(id: ClientID, capacity: Int) {
        self.id = id
        self.capacity = capacity
        let (stream, continuation) = AsyncStream<WebSocketFrame>.makeStream(bufferingPolicy: .unbounded)
        self.frames = stream
        self.continuation = continuation
    }

    /// Queues one frame. Never blocks.
    ///
    /// Returns `false` once this client is closing — over the cap, or closed for any other reason —
    /// which is the fan-out's signal to stop addressing it, and the reader's signal that its pong has
    /// nowhere to go.
    func enqueue(_ frame: WebSocketFrame) -> Bool {
        enum Action { case queue, overflow, drop }

        // The stream is touched outside the lock. Ordering does not need it — the fan-out is an actor
        // and the reader only ever adds a pong behind whatever it just read — and resuming a consumer
        // while holding a non-reentrant lock is a hazard worth not having.
        let action: Action = state.withLock { state in
            guard !state.isClosing else { return .drop }
            guard state.queued < capacity else {
                state.isClosing = true
                state.closure = Closure(
                    code: .policyViolation,
                    reason: "slow-consumer: more than \(capacity) frames queued for this client",
                    discardsBacklog: true
                )
                return .overflow
            }
            state.queued += 1
            return .queue
        }

        switch action {
        case .queue:
            continuation.yield(frame)
            return true
        case .overflow:
            continuation.finish()
            return false
        case .drop:
            return false
        }
    }

    /// Closes this client once the frames already queued for it have gone out.
    func close(code: WebSocketErrorCode, reason: String) {
        let shouldFinish = state.withLock { state in
            guard !state.isClosing else { return false }
            state.isClosing = true
            state.closure = Closure(code: code, reason: reason, discardsBacklog: false)
            return true
        }
        if shouldFinish { continuation.finish() }
    }

    /// Called by the writer once a frame is away. Without it the count would mean "ever sent" rather
    /// than "still owed", and every client would eventually trip the cap.
    func delivered() {
        state.withLock { $0.queued -= 1 }
    }

    /// Whether the fan-out has closed this mailbox. Readers use this cutoff before decoding a
    /// frame, so commands that arrive after `closeAll` cannot reach the session.
    var isClosing: Bool {
        state.withLock { $0.isClosing }
    }

    /// Set once the queue has ended, and always set by then: the stream is finished only by
    /// ``close(code:reason:)`` or by overflow, and both record why.
    var closure: Closure? {
        state.withLock { $0.closure }
    }
}
