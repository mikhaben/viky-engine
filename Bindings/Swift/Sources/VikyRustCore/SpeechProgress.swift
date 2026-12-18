import Synchronization
import VikyEngineCore

final class SpeechProgress: Sendable {
    let begun = Settlement<Void>()
    let opened = Settlement<Result<Void, EngineFailure>>()
    let ended = Settlement<SpeechOutcome>()

    func begin() {
        begun.settle(())
    }

    func open() {
        opened.settle(.success(()))
    }

    func end(_ outcome: SpeechOutcome) {
        begin()
        switch outcome.reason {
        case .finished: opened.settle(.success(()))
        case .failed(let failure): opened.settle(.failure(failure))
        case .cancelled:
            opened.settle(
                .failure(
                    EngineFailure(
                        module: .tts, kind: .recoverable, code: "tts-cancelled",
                        message: "the speech request was cancelled before the output opened")))
        }
        ended.settle(outcome)
    }
}

final class Settlement<Value: Sendable>: Sendable {
    private enum State {
        case pending([CheckedContinuation<Value, Never>])
        case settled(Value)
    }

    private let state = Mutex(State.pending([]))

    var value: Value {
        get async {
            await withCheckedContinuation { continuation in
                let settled = state.withLock { state -> Value? in
                    switch state {
                    case .settled(let value):
                        return value
                    case .pending(let waiting):
                        state = .pending(waiting + [continuation])
                        return nil
                    }
                }
                if let settled { continuation.resume(returning: settled) }
            }
        }
    }

    func settle(_ value: Value) {
        let waiting = state.withLock { state -> [CheckedContinuation<Value, Never>] in
            guard case .pending(let waiting) = state else { return [] }
            state = .settled(value)
            return waiting
        }
        for continuation in waiting { continuation.resume(returning: value) }
    }
}
