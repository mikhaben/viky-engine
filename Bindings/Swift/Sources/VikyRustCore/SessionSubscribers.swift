import VikyEngineCore

struct SessionSubscribers {
    private struct Subscriber {
        let continuation: AsyncStream<EngineEvent>.Continuation
        var openWork: OpenWork
        var hasOverflowed = false
    }

    private struct OpenWork {
        var turn: TurnID?
        var speech: TTSRequestID?

        var isEmpty: Bool { turn == nil && speech == nil }

        mutating func open(with event: EngineEvent) {
            switch event {
            case .turnStarted(let started, _): turn = started
            case .speechStarted(let started, _): speech = started
            default: break
            }
        }

        mutating func close(with event: EngineEvent) -> Bool {
            switch event {
            case .turnCompleted(let ended, _, _), .turnFailed(let ended, _, _), .turnCancelled(let ended, _, _):
                guard turn == ended else { return false }
                turn = nil
            case .speechEnded(let ended, _, _, _):
                guard speech == ended else { return false }
                speech = nil
            default: return false
            }
            return true
        }
    }

    private static let reservedSlots = (firstOverLimit: 1, failure: 1, turnTerminal: 1, speechTerminal: 1)
    private static let reserve =
        reservedSlots.firstOverLimit + reservedSlots.failure + reservedSlots.turnTerminal
        + reservedSlots.speechTerminal

    private let limit: Int?
    private var subscribers: [Subscriber] = []
    private var liveWork = OpenWork()
    private var hasFinished = false

    init(limit: Int?) {
        self.limit = limit
    }

    mutating func subscribe() -> AsyncStream<EngineEvent> {
        let policy: AsyncStream<EngineEvent>.Continuation.BufferingPolicy =
            limit.map { .bufferingOldest($0 + Self.reserve) } ?? .unbounded
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream(bufferingPolicy: policy)
        if hasFinished {
            continuation.finish()
        } else {
            subscribers.append(Subscriber(continuation: continuation, openWork: OpenWork(turn: liveWork.turn)))
        }
        return stream
    }

    mutating func emit(_ event: EngineEvent) {
        liveWork.open(with: event)
        _ = liveWork.close(with: event)
        subscribers = subscribers.compactMap { deliver(event, to: $0) }
    }

    mutating func finish() {
        hasFinished = true
        for subscriber in subscribers { subscriber.continuation.finish() }
        subscribers = []
    }

    private func deliver(_ event: EngineEvent, to subscriber: Subscriber) -> Subscriber? {
        var subscriber = subscriber
        let continuation = subscriber.continuation
        let closesOpenWork = subscriber.openWork.close(with: event)
        if subscriber.hasOverflowed {
            guard closesOpenWork else { return subscriber }
            continuation.yield(event)
        } else {
            subscriber.openWork.open(with: event)
            guard case .enqueued(let remaining) = continuation.yield(event) else { return nil }
            guard let limit, remaining < Self.reserve else { return subscriber }
            continuation.yield(.engineError(failure: Self.overflow(limit: limit)))
            subscriber.hasOverflowed = true
        }
        guard subscriber.openWork.isEmpty else { return subscriber }
        continuation.finish()
        return nil
    }

    private static func overflow(limit: Int) -> EngineFailure {
        EngineFailure(
            module: .session,
            kind: .recoverable,
            code: "event-subscriber-overflow",
            message: "max_buffered_events=\(limit), buffered_events=\(limit), asked_events=1; "
                + "this event stream ends after the live turn and speech, so read it faster or raise "
                + "SessionBudget.eventsPerSubscriber, then call events() again")
    }
}
