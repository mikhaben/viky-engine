import Foundation

/// A sample-budgeted FIFO for timestamped live capture packets. Producers may offer from a realtime
/// callback; consumers pull directly from the mailbox without an intermediate stream queue.
public final class MeetingCaptureMailbox: @unchecked Sendable {
    private struct State {
        var queue: [MeetingCapturePacket] = []
        var bufferedSamples = 0
        var finished = false
        var failure: EngineFailure?
        var waiter: CheckedContinuation<MeetingCapturePacket?, Error>?
    }

    public let capacitySamples: Int
    private let lock = NSLock()
    private var state: State

    public init(capacitySamples: Int = BoundedAudioMailbox.initialCapacitySamples) {
        precondition(capacitySamples > 0)
        self.capacitySamples = capacitySamples
        self.state = State()
    }

    public var bufferedSamples: Int { lock.withLock { state.bufferedSamples } }
    public var lastFailure: EngineFailure? { lock.withLock { state.failure } }

    @discardableResult
    public func offer(_ packet: MeetingCapturePacket) -> Bool {
        guard !packet.chunk.samples.isEmpty else { return true }
        var waiter: CheckedContinuation<MeetingCapturePacket?, Error>?
        var overflowFailure: EngineFailure?
        let accepted = lock.withLock { () -> Bool in
            guard !state.finished, state.failure == nil else { return false }
            let asked = packet.chunk.samples.count
            guard state.bufferedSamples + asked <= capacitySamples else {
                let failure = overflow(buffered: state.bufferedSamples, asked: asked)
                state.failure = failure
                overflowFailure = failure
                waiter = state.waiter
                state.waiter = nil
                return false
            }
            if let pending = state.waiter {
                state.waiter = nil
                waiter = pending
            } else {
                state.queue.append(packet)
                state.bufferedSamples += asked
            }
            return true
        }
        if let overflowFailure { waiter?.resume(throwing: overflowFailure) } else { waiter?.resume(returning: packet) }
        return accepted
    }

    public func next() async throws -> MeetingCapturePacket? {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var value: MeetingCapturePacket?
                var error: Error?
                var ended = false
                lock.withLock {
                    if let first = state.queue.first {
                        state.queue.removeFirst()
                        state.bufferedSamples -= first.chunk.samples.count
                        value = first
                    } else if let failure = state.failure {
                        error = failure
                    } else if state.finished {
                        ended = true
                    } else {
                        state.waiter = continuation
                    }
                }
                if let error {
                    continuation.resume(throwing: error)
                } else if let value {
                    continuation.resume(returning: value)
                } else if ended {
                    continuation.resume(returning: nil)
                }
            }
        } onCancel: {
            finish(
                error: EngineFailure(
                    module: .audioInput, kind: .recoverable, code: "meeting-audio-mailbox-cancelled",
                    message: "meeting capture mailbox cancelled"))
        }
    }

    public func finish(error: EngineFailure? = nil) {
        let waiter = lock.withLock { () -> CheckedContinuation<MeetingCapturePacket?, Error>? in
            guard !state.finished else { return nil }
            state.finished = true
            if let error { state.failure = error }
            defer { state.waiter = nil }
            return state.waiter
        }
        if let error { waiter?.resume(throwing: error) } else { waiter?.resume(returning: nil) }
    }

    private func overflow(buffered: Int, asked: Int) -> EngineFailure {
        EngineFailure(
            module: .audioInput, kind: .recoverable, code: "meeting-audio-mailbox-overflow",
            message: "max_buffered_samples=\(capacitySamples), buffered_samples=\(buffered), asked_samples=\(asked)")
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
