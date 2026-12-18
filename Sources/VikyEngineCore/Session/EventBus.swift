import Foundation

/// Fan-out for ``EngineSession``'s event stream: one independent, unbounded stream per subscriber.
///
/// Unbounded is a decision, not a default. Two subscribers must see identical sequences (a session
/// test asserts it), and any bounded policy makes a slow consumer silently see a different — shorter
/// — history than a fast one. Event volume is a handful per turn plus metered levels, so the memory
/// this can hold is a slow consumer's own problem, and a visible one.
///
/// Not `Sendable`, deliberately: the bus is a private stored property of the session actor and never
/// leaves it, so its isolation comes from the actor rather than from a lock of its own.
final class EventBus {
    private var subscribers: [AsyncStream<EngineEvent>.Continuation] = []
    private var isFinished = false

    /// A new stream carrying everything emitted from this moment on.
    ///
    /// Subscribing after the session ended yields an already-finished stream rather than one that
    /// never produces — a late consumer gets a clean end, not a hang.
    func subscribe() -> AsyncStream<EngineEvent> {
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream(bufferingPolicy: .unbounded)
        if isFinished {
            continuation.finish()
        } else {
            // No `onTermination` bookkeeping: that handler runs on an arbitrary executor and would
            // need the array to be independently synchronized, trading the actor's isolation for a
            // lock to reclaim a few bytes. A subscriber that walks away leaves a continuation whose
            // yields are no-ops, and `finishAll()` clears the lot when the session ends.
            subscribers.append(continuation)
        }
        return stream
    }

    func emit(_ event: EngineEvent) {
        guard !isFinished else { return }
        for subscriber in subscribers { subscriber.yield(event) }
    }

    /// Ends every stream. Idempotent, and final: nothing is emitted after it.
    func finishAll() {
        guard !isFinished else { return }
        isFinished = true
        for subscriber in subscribers { subscriber.finish() }
        subscribers.removeAll()
    }
}
