public protocol SessionEndpoint: Sendable {
    func events() async -> AsyncStream<EngineEvent>
    func send(_ command: EngineCommand) async
}

extension EngineSession: SessionEndpoint {}
