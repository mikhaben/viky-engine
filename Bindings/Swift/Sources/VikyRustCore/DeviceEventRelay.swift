import Synchronization
import VikyEngineCore

protocol LeaseBoundInput: AudioInput {}

final class DeviceEventRelay: Sendable {
    private struct State {
        var subscriber: AsyncStream<AudioDeviceEvent>.Continuation?
        var unread: [AudioDeviceEvent] = []
    }

    private let state = Mutex(State())

    deinit {
        finish()
    }

    func subscribe() -> AsyncStream<AudioDeviceEvent> {
        let (stream, subscriber) = AsyncStream<AudioDeviceEvent>.makeStream()
        state.withLock { state in
            state.subscriber?.finish()
            for event in state.unread { subscriber.yield(event) }
            state.unread = []
            state.subscriber = subscriber
        }
        return stream
    }

    func send(_ event: AudioDeviceEvent) {
        state.withLock { state in
            if let subscriber = state.subscriber, case .enqueued = subscriber.yield(event) { return }
            state.unread.append(event)
        }
    }

    func finish() {
        state.withLock { state in
            state.subscriber?.finish()
            state = State()
        }
    }
}
