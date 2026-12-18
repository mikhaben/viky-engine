import VikyEngineCore

struct SessionActivity {
    private var turn = SessionState.idle
    private var isSpeaking = false
    private var published: SessionState?

    mutating func turnReduced(by effects: [BridgeEffect]) {
        for case .emit(.sessionState(let state)) in effects where state != .error { turn = state }
    }

    mutating func turnReported(_ state: SessionState) -> SessionState? {
        change(to: isSpeaking && state != .error ? .speaking : state)
    }

    mutating func speechMoved(isSpeaking: Bool) -> SessionState? {
        self.isSpeaking = isSpeaking
        return change(to: isSpeaking ? .speaking : turn)
    }

    private mutating func change(to state: SessionState) -> SessionState? {
        guard published != .error, published != state else { return nil }
        published = state
        return state
    }
}
