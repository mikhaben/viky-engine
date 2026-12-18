import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineServer

@Suite struct SessionEndpointTests {

    private actor ScriptedEndpoint: SessionEndpoint {
        private let eventStream: AsyncStream<EngineEvent>
        private let eventSink: AsyncStream<EngineEvent>.Continuation
        nonisolated let commands: AsyncStream<EngineCommand>
        private let commandSink: AsyncStream<EngineCommand>.Continuation

        init() {
            let events = AsyncStream.makeStream(of: EngineEvent.self)
            eventStream = events.stream
            eventSink = events.continuation
            let received = AsyncStream.makeStream(of: EngineCommand.self)
            commands = received.stream
            commandSink = received.continuation
        }

        func events() -> AsyncStream<EngineEvent> { eventStream }

        func send(_ command: EngineCommand) { commandSink.yield(command) }

        nonisolated func emit(_ event: EngineEvent) { eventSink.yield(event) }

        nonisolated func finish() { eventSink.finish() }
    }

    private struct Timeout: Error, CustomStringConvertible {
        let description: String
    }

    private func frame(from client: TestWebSocketClient) async throws -> [String: Any] {
        let text = try await client.nextText(within: 10, "an event frame")
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
        return try #require(object as? [String: Any])
    }

    private func awaitRegistration(on server: EngineServer) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await server.connectedClients == 1 { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw Timeout(description: "the server never registered the client")
    }

    @Test(.timeLimit(.minutes(1)))
    func aCommandReachesTheSuppliedEndpointAndItsEventsComeBackAsV1Frames() async throws {
        let endpoint = ScriptedEndpoint()
        let server = EngineServer(endpoint: endpoint)
        let port = try await server.start()
        let client = try await TestWebSocketClient.connect(port: port)
        try await awaitRegistration(on: server)

        client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
        var commands = endpoint.commands.makeAsyncIterator()
        let received = await commands.next()
        #expect(received == .startTurn(origin: .human))

        endpoint.emit(.turnStarted(turn: TurnID(rawValue: 1), origin: .human))
        let started = try await frame(from: client)
        #expect(started["v"] as? Int == 1)
        #expect(started["seq"] as? Int == 1)
        #expect(started["type"] as? String == "turn.started")
        #expect(started["origin"] as? String == "human")

        await client.close()
        await server.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func anEventTheWireCannotCarryLeavesASequenceGapAndTheClientConnected() async throws {
        let endpoint = ScriptedEndpoint()
        let server = EngineServer(endpoint: endpoint)
        let port = try await server.start()
        let client = try await TestWebSocketClient.connect(port: port)
        try await awaitRegistration(on: server)

        endpoint.emit(.unknown(type: "future.event"))
        endpoint.emit(.sessionState(.idle))

        let next = try await frame(from: client)
        #expect(next["type"] as? String == "session.state")
        #expect(next["seq"] as? Int == 2)

        await client.close()
        await server.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func theTokenGateAnswersBeforeAnythingReachesTheSuppliedEndpoint() async throws {
        let endpoint = ScriptedEndpoint()
        let server = EngineServer(endpoint: endpoint, configuration: .init(token: "s3cret"))
        let port = try await server.start()

        let refused = try await RawHTTP.upgradeRequest(port: port, token: "guess")
        #expect(refused.hasPrefix("HTTP/1.1 401 Unauthorized"))
        await #expect(throws: TestWebSocketClient.Failure.self) {
            _ = try await TestWebSocketClient.connect(port: port)
        }

        let client = try await TestWebSocketClient.connect(port: port, token: "s3cret")
        client.send(text: #"{"v":1,"type":"turn.stop"}"#)
        var commands = endpoint.commands.makeAsyncIterator()
        let received = await commands.next()
        #expect(received == .stopTurn)

        await client.close()
        await server.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func theEndpointEndingClosesClientsWithoutTheServerTouchingIt() async throws {
        let endpoint = ScriptedEndpoint()
        let server = EngineServer(endpoint: endpoint)
        let port = try await server.start()
        let client = try await TestWebSocketClient.connect(port: port)
        try await awaitRegistration(on: server)

        endpoint.finish()

        let closure = try await client.closure(within: 10)
        #expect(closure.code == .normalClosure)
        #expect(closure.reason == "the engine session ended")

        await endpoint.send(.stopTurn)
        var commands = endpoint.commands.makeAsyncIterator()
        let received = await commands.next()
        #expect(received == .stopTurn)

        await client.close()
        await server.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppingTheServerLeavesTheSuppliedEndpointRunning() async throws {
        let endpoint = ScriptedEndpoint()
        let server = EngineServer(endpoint: endpoint)
        _ = try await server.start()

        await server.stop()

        await endpoint.send(.cancelTurn(reason: .user))
        var commands = endpoint.commands.makeAsyncIterator()
        let received = await commands.next()
        #expect(received == .cancelTurn(reason: .user))
    }
}
