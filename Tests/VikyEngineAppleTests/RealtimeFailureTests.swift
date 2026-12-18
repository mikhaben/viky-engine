import Foundation
import Testing

@testable import VikyEngineAppleCloudSTT
@testable import VikyEngineAppleSupport
@testable import VikyEngineCore

@Suite struct RealtimeFailureTests {
    private func engine(transport: ScriptedRealtimeTransport) -> OpenAIRealtimeSTTEngine {
        OpenAIRealtimeSTTEngine(
            apiKey: "key",
            model: "gpt-4o-mini-transcribe",
            language: nil,
            transportFactory: { _ in transport }
        )
    }

    private func collect(
        _ stream: AsyncThrowingStream<STTResult, Error>
    ) async throws -> [STTResult] {
        var results: [STTResult] = []
        for try await result in stream { results.append(result) }
        return results
    }

    private func handshake() -> [RealtimeFrame] {
        [.text(#"{"type":"session.updated"}"#)]
    }

    @Test func midStreamTransportFailureIsRecoverable() async {
        let transport = ScriptedRealtimeTransport(
            frames: handshake(), receiveFailure: .operationFailed)

        do {
            _ = try await collect(
                engine(transport: transport).transcribe(.samples([0.1], sampleRate: 24_000)))
            Issue.record("a mid-stream transport failure unexpectedly completed")
        } catch let failure as EngineFailure {
            #expect(failure.kind == .recoverable)
            #expect(failure.code == "stt-realtime-failed")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func handshakeFailureIsRecoverable() async {
        let transport = ScriptedRealtimeTransport(sendFailure: .operationFailed)

        do {
            _ = try await collect(
                engine(transport: transport).transcribe(.samples([], sampleRate: 24_000)))
            Issue.record("a handshake failure unexpectedly completed")
        } catch let failure as EngineFailure {
            #expect(failure.kind == .recoverable)
            #expect(failure.code == "stt-realtime-handshake-failed")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func commitSendFailureSurfacesError() async {
        let transport = ScriptedRealtimeTransport(
            frames: handshake(),
            onCommit: [ScriptedRealtimeTransport.emptyCommit])
        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let task = Task {
            try await collect(
                engine(transport: transport).transcribe(.stream(chunks, sampleRate: 24_000)))
        }

        feed.finish()
        while await transport.sendCount() < 2 { await Task.yield() }
        await transport.enqueueSendFailure(.operationFailed)
        await transport.enqueue(ScriptedRealtimeTransport.turnDetectionOff)

        do {
            _ = try await task.value
            Issue.record("a commit send failure was swallowed")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-realtime-failed")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func aTransportThatCancelsItselfFailsTheTake() async {
        let engine = OpenAIRealtimeSTTEngine(
            apiKey: "key", model: "gpt-4o-mini-transcribe", language: nil,
            transportFactory: { _ in SelfCancellingTransport() })

        do {
            _ = try await collect(engine.transcribe(.samples([0.1], sampleRate: 24_000)))
            Issue.record("a cancelled transport ended the take without a failure")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-realtime-failed")
            #expect(failure.kind == .recoverable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}

private actor SelfCancellingTransport: RealtimeTransport {
    private var handshakeSent = false
    private var handshakeAcknowledged = false

    func send(_ frame: RealtimeFrame) async throws {
        guard handshakeSent == false else { throw CancellationError() }
        handshakeSent = true
    }

    func receive() async throws -> RealtimeFrame {
        if handshakeAcknowledged { try await Task.sleep(for: .seconds(3_600)) }
        handshakeAcknowledged = true
        return .text(#"{"type":"session.updated"}"#)
    }

    func close() async {}
}
