import FluidAudio
import Foundation
import Synchronization

/// Coordinates FluidAudio's process-global offline switch and download races.
package enum OfflinePin {
    private struct Pin {
        var depth = 0
        var restore = false
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    }

    package enum RetryError: Error, LocalizedError {
        case modelLoadBlocked

        public var errorDescription: String? {
            "a FluidAudio model load held offline mode while the download was retried"
        }
    }

    private static let state = Mutex(Pin())

    /// Runs `body` with FluidAudio's offline switch held on, restoring the value it had before the
    /// first concurrent caller entered once the last one has returned.
    package static func withPinned<T>(_ body: () async throws -> T) async rethrows -> T {
        enter()
        defer { leave() }
        return try await body()
    }

    /// Waits until no model load owns the offline pin. The timeout is the D12 retry bound; this
    /// uses waiter continuations rather than polling so a concurrent install does not burn a CPU
    /// while a large model is loading.
    package static func waitUntilUnpinned(timeout: Duration) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler(
            operation: {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume(returning: false)
                        return
                    }
                    let shouldWait = state.withLock { pin -> Bool in
                        guard pin.depth > 0 else { return false }
                        pin.waiters[id] = continuation
                        return true
                    }
                    guard shouldWait else {
                        continuation.resume(returning: true)
                        return
                    }
                    Task {
                        do { try await Task.sleep(for: timeout) } catch { return }
                        finishWaiter(id, result: false)
                    }
                }
            },
            onCancel: {
                finishWaiter(id, result: false)
            })
    }

    /// Retries one FluidAudio download after a model load releases offline mode. A second
    /// `networkDisabled` result becomes a named error instead of a generic partial-install failure.
    package static func retryAfterLoad<T>(
        timeout: Duration = .seconds(30),
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch {
            guard isNetworkDisabled(error) else { throw error }
            guard await waitUntilUnpinned(timeout: timeout) else {
                throw RetryError.modelLoadBlocked
            }
            do {
                return try await operation()
            } catch {
                if isNetworkDisabled(error) { throw RetryError.modelLoadBlocked }
                throw error
            }
        }
    }

    package static func isNetworkDisabled(_ error: any Error) -> Bool {
        guard let error = error as? DownloadError else { return false }
        if case .networkDisabled = error { return true }
        return false
    }

    private static func enter() {
        state.withLock { pin in
            if pin.depth == 0 {
                pin.restore = ModelHub.offlineMode
                ModelHub.offlineMode = true
            }
            pin.depth += 1
        }
    }

    private static func leave() {
        let waiters = state.withLock { pin -> [CheckedContinuation<Bool, Never>] in
            pin.depth -= 1
            guard pin.depth == 0 else { return [] }
            ModelHub.offlineMode = pin.restore
            let waiters = Array(pin.waiters.values)
            pin.waiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    private static func finishWaiter(_ id: UUID, result: Bool) {
        let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.resume(returning: result)
    }
}
