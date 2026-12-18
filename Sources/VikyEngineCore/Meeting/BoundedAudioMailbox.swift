import Foundation

/// A sample-budgeted FIFO for live capture. It never grows with meeting duration: producers either
/// wait for demand (`send`) or receive an explicit overflow from the realtime callback (`offer`).
public final class BoundedAudioMailbox: @unchecked Sendable {
    public static let initialCapacitySamples = 32_768

    private struct CapacityWaiter {
        let requested: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var queue: [[Float]] = []
        var buffered = 0
        var finished = false
        var failure: EngineFailure?
        var waiter: CheckedContinuation<[Float]?, Error>?
        var capacityWaiters: [CapacityWaiter] = []
        var overflow: EngineFailure?
    }

    public let capacitySamples: Int
    private let lock = NSLock()
    private var state: State

    public init(capacitySamples: Int = BoundedAudioMailbox.initialCapacitySamples) {
        precondition(capacitySamples > 0)
        self.capacitySamples = capacitySamples
        self.state = State()
    }

    public var bufferedSamples: Int { lock.withLock { state.buffered } }
    public var lastOverflow: EngineFailure? { lock.withLock { state.overflow } }

    /// Nonblocking callback path. `false` means the chunk was not accepted; `lastOverflow` names
    /// the configured cap, current buffered amount, and requested amount.
    @discardableResult
    public func offer(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return true }
        var consumer: CheckedContinuation<[Float]?, Error>?
        var capacityWaiters: [CheckedContinuation<Void, Error>] = []
        var overflowFailure: EngineFailure?
        let accepted = lock.withLock { () -> Bool in
            guard !state.finished, state.failure == nil else { return false }
            guard state.buffered + samples.count <= capacitySamples else {
                let failure = makeOverflow(buffered: state.buffered, asked: samples.count)
                state.failure = failure
                state.overflow = failure
                overflowFailure = failure
                consumer = state.waiter
                state.waiter = nil
                capacityWaiters = state.capacityWaiters.map(\.continuation)
                state.capacityWaiters.removeAll()
                return false
            }
            if let pending = state.waiter {
                state.waiter = nil
                consumer = pending
            } else {
                state.queue.append(samples)
                state.buffered += samples.count
            }
            return true
        }
        if let overflowFailure {
            consumer?.resume(throwing: overflowFailure)
            for waiter in capacityWaiters { waiter.resume(throwing: overflowFailure) }
        } else {
            consumer?.resume(returning: samples)
        }
        return accepted
    }

    public func offerChecked(_ samples: [Float]) throws(EngineFailure) {
        guard offer(samples) else {
            throw lastOverflow
                ?? EngineFailure(
                    module: .stt, kind: .recoverable, code: "meeting-audio-mailbox-finished",
                    message: "meeting audio mailbox is closed")
        }
    }

    /// Backpressured path used by replay and other pull-driven producers. A request larger than the
    /// measured budget fails immediately; it can never fit and must not wait forever.
    public func send(_ samples: [Float]) async throws(EngineFailure) {
        guard !samples.isEmpty else { return }
        guard samples.count <= capacitySamples else {
            let failure = lock.withLock { () -> EngineFailure in
                let failure = makeOverflow(buffered: state.buffered, asked: samples.count)
                state.overflow = failure
                return failure
            }
            throw failure
        }

        while true {
            do { try Task.checkCancellation() } catch { throw cancellationFailure() }
            var consumer: CheckedContinuation<[Float]?, Error>?
            let outcome = lock.withLock { () -> EnqueueOutcome in
                if state.finished { return .finished }
                if let failure = state.failure { return .failed(failure) }
                guard state.buffered + samples.count <= capacitySamples else { return .wait }
                if let pending = state.waiter {
                    state.waiter = nil
                    consumer = pending
                } else {
                    state.queue.append(samples)
                    state.buffered += samples.count
                }
                return .accepted
            }
            switch outcome {
            case .accepted:
                consumer?.resume(returning: samples)
                return
            case .finished:
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "meeting-audio-mailbox-finished",
                    message: "meeting audio mailbox is closed")
            case .failed(let failure):
                throw failure
            case .wait:
                try await waitForCapacity(requested: samples.count)
            }
        }
    }

    public func next() async throws -> [Float]? {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var value: [Float]?
                var error: Error?
                var capacityWaiter: CheckedContinuation<Void, Error>?
                var isFinished = false
                lock.withLock {
                    if let first = state.queue.first {
                        state.queue.removeFirst()
                        state.buffered -= first.count
                        if let index = state.capacityWaiters.firstIndex(where: {
                            state.buffered + $0.requested <= capacitySamples
                        }) {
                            capacityWaiter = state.capacityWaiters.remove(at: index).continuation
                        }
                        value = first
                    } else if let failure = state.failure {
                        error = failure
                    } else if state.finished {
                        isFinished = true
                    } else {
                        state.waiter = continuation
                    }
                }
                capacityWaiter?.resume()
                if let error {
                    continuation.resume(throwing: error)
                } else if let value {
                    continuation.resume(returning: value)
                } else if isFinished {
                    continuation.resume(returning: nil)
                }
            }
        } onCancel: {
            finish(error: cancellationFailure())
        }
    }

    public func finish() { finish(error: nil) }

    public func finish(error: EngineFailure?) {
        var consumer: CheckedContinuation<[Float]?, Error>?
        var capacityWaiters: [CheckedContinuation<Void, Error>] = []
        var terminalError: EngineFailure?
        lock.withLock {
            guard !state.finished else { return }
            state.finished = true
            if let error { state.failure = error }
            terminalError = state.failure
            consumer = state.waiter
            state.waiter = nil
            capacityWaiters = state.capacityWaiters.map(\.continuation)
            state.capacityWaiters.removeAll()
        }
        for waiter in capacityWaiters {
            if let terminalError {
                waiter.resume(throwing: terminalError)
            } else {
                waiter.resume(
                    throwing: EngineFailure(
                        module: .stt, kind: .recoverable, code: "meeting-audio-mailbox-finished",
                        message: "meeting audio mailbox is closed"))
            }
        }
        if let terminalError { consumer?.resume(throwing: terminalError) } else { consumer?.resume(returning: nil) }
    }

    private func waitForCapacity(requested: Int) async throws(EngineFailure) {
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    var immediate: Result<Void, Error>?
                    lock.withLock {
                        if state.finished {
                            immediate = .failure(
                                state.failure
                                    ?? EngineFailure(
                                        module: .stt, kind: .recoverable, code: "meeting-audio-mailbox-finished",
                                        message: "meeting audio mailbox is closed"))
                        } else if let failure = state.failure {
                            immediate = .failure(failure)
                        } else if state.buffered + requested <= capacitySamples {
                            immediate = .success(())
                        } else {
                            state.capacityWaiters.append(
                                CapacityWaiter(requested: requested, continuation: continuation))
                        }
                    }
                    if let immediate {
                        switch immediate {
                        case .success: continuation.resume()
                        case .failure(let error): continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                finish(error: cancellationFailure())
            }
        } catch let failure as EngineFailure {
            throw failure
        } catch {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "meeting-audio-mailbox-cancelled",
                message: "meeting audio mailbox cancelled", underlying: "\(error)")
        }
    }

    private func makeOverflow(buffered: Int, asked: Int) -> EngineFailure {
        EngineFailure(
            module: .stt, kind: .recoverable, code: "meeting-audio-mailbox-overflow",
            message: "max_buffered_samples=\(capacitySamples), buffered_samples=\(buffered), asked_samples=\(asked)")
    }

    private func cancellationFailure() -> EngineFailure {
        EngineFailure(
            module: .stt, kind: .recoverable, code: "meeting-audio-mailbox-cancelled",
            message: "meeting audio mailbox cancelled")
    }

    private enum EnqueueOutcome {
        case accepted, wait, finished
        case failed(EngineFailure)
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
