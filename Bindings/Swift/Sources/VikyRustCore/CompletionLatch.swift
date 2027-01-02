@MainActor
public final class CompletionLatch {
    public private(set) var isSettled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func wait() async {
        if isSettled { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func settle() {
        guard !isSettled else { return }
        isSettled = true
        let parked = waiters
        waiters.removeAll()
        for continuation in parked { continuation.resume() }
    }
}
