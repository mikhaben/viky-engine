import Foundation
import VikyEngineCore

func levelDBFS(of samples: [Float]) -> Float {
    let sum = samples.reduce(0.0) { partial, sample in
        let value = Double(sample)
        return partial + value * value
    }
    let rms = samples.isEmpty ? 0 : sqrt(sum / Double(samples.count))
    return Float(max(-160, min(0, 20 * log10(max(rms, 1e-7)))))
}

final class MeetingTake {
    var settling = false
    private(set) var result: MeetingResult?
    private var waiters: [CheckedContinuation<MeetingResult, Never>] = []

    func join(_ waiter: CheckedContinuation<MeetingResult, Never>) {
        if let result { waiter.resume(returning: result) } else { waiters.append(waiter) }
    }

    func settle(_ result: MeetingResult) {
        self.result = result
        let waiters = waiters
        self.waiters.removeAll()
        for waiter in waiters { waiter.resume(returning: result) }
    }
}

final class MeetingTaskTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func add() {
        lock.withLock { remaining += 1 }
    }

    func completed() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            remaining = max(0, remaining - 1)
            guard remaining == 0 else { return nil }
            let waiter = self.waiter
            self.waiter = nil
            return waiter
        }
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            var resumeNow = false
            lock.withLock {
                if remaining == 0 { resumeNow = true } else { waiter = continuation }
            }
            if resumeNow { continuation.resume() }
        }
    }
}

enum ReplayReadOutcome: Sendable {
    case data(Bool)
    case failure(EngineFailure)
}

enum ReplayWindowOutcome: Sendable, Equatable {
    case finished
    case deadline
    case cancelled
}

actor ReplayWindowGate {
    private var outcome: ReplayWindowOutcome?
    private var waiter: CheckedContinuation<ReplayWindowOutcome, Never>?

    func resolve(_ outcome: ReplayWindowOutcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        waiter?.resume(returning: outcome)
        waiter = nil
    }

    func wait() async -> ReplayWindowOutcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { waiter = $0 }
    }
}

actor MeetingSettlementGate {
    private var settled: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    func resolve(settled: Bool) {
        guard self.settled == nil else { return }
        self.settled = settled
        waiter?.resume(returning: settled)
        waiter = nil
    }

    func wait() async -> Bool {
        if let settled { return settled }
        return await withCheckedContinuation { waiter = $0 }
    }
}

actor ReplayWindowCursor {
    private let cursor: ReplayCursor
    private let limit: Int
    private var sent = 0

    init(cursor: ReplayCursor, limit: Int) {
        self.cursor = cursor
        self.limit = limit
    }

    func next() async throws -> [Float]? {
        guard sent < limit else { return nil }
        guard let chunk = try await cursor.next(maxSamples: limit - sent) else { return nil }
        sent += chunk.count
        return chunk
    }

    func sentSamples() -> Int { sent }
}

actor ReplayCursor {
    private let reader: MeetingAudioFileReader
    private var remainder: [Float] = []
    private var sentSamples = 0
    private var recordedFailure: EngineFailure?

    init(reader: MeetingAudioFileReader) { self.reader = reader }

    func hasData() async throws -> Bool {
        if !remainder.isEmpty { return true }
        guard let chunk = try await reader.nextChunk() else { return false }
        remainder = chunk.samples
        return !remainder.isEmpty
    }

    func next(maxSamples: Int) async throws -> [Float]? {
        guard maxSamples > 0 else { return nil }
        if remainder.isEmpty {
            guard let chunk = try await reader.nextChunk() else { return nil }
            remainder = chunk.samples
        }
        let count = min(maxSamples, remainder.count)
        let result = Array(remainder.prefix(count))
        remainder.removeFirst(count)
        sentSamples += count
        return result
    }

    func totalSamples() -> Int { sentSamples }
    func recordFailure(_ failure: EngineFailure) { recordedFailure = failure }
    func failure() -> EngineFailure? { recordedFailure }
}
