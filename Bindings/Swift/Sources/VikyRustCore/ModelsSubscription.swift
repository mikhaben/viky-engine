import Synchronization

final class ModelsSubscription: Sendable {
    private enum State {
        case waiting
        case joined(claim: UInt64, transfer: Task<Void, Never>)
        case ended
    }

    private let bridge: ModelsBridge
    private let state = Mutex(State.waiting)

    init(bridge: ModelsBridge) {
        self.bridge = bridge
    }

    func join(_ claim: UInt64, transfer: Task<Void, Never>) {
        let isWanted = state.withLock { state in
            guard case .waiting = state else { return false }
            state = .joined(claim: claim, transfer: transfer)
            return true
        }
        if isWanted == false { leave(claim, transfer) }
    }

    func end() {
        let previous = state.withLock { state in
            defer { state = .ended }
            return state
        }
        if case .joined(let claim, let transfer) = previous { leave(claim, transfer) }
    }

    private func leave(_ claim: UInt64, _ transfer: Task<Void, Never>) {
        if bridge.leaveInstall(claim) { transfer.cancel() }
    }
}
