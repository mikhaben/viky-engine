import Foundation
import Synchronization
import Testing
import VikyEngineCore
import VikyRustCore

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ManagedEnginesTests {
    private static let request = TTSRequest(id: TTSRequestID(rawValue: "reply"), text: "reply", voice: "")
    private static let take = STTAudioSource.samples([0], sampleRate: 16_000)

    @Test func aRecognizerKeepsItsModelUntilCancelledWorkStops() async throws {
        let fixture = try await StagedFixture.installed()
        defer { fixture.delete() }
        let coordinator = try RustModelCoordinator()
        let work = LingeringWork()
        let engine = ManagedSTT(
            engine: LingeringRecognizer(work: work), model: fixture.model, coordinator: coordinator)
        let take = Task { for try await _ in engine.transcribe(Self.take) {} }
        await work.waitForStarts(1)

        take.cancel()
        _ = await take.result
        try await expectInUse(fixture.model, coordinator)
        work.finish.settle()
        try await removeOnceFree(fixture.model, coordinator)
    }

    @Test func aVoiceKeepsItsModelUntilCancelledWorkStops() async throws {
        let fixture = try await StagedFixture.installed()
        defer { fixture.delete() }
        let coordinator = try RustModelCoordinator()
        let work = LingeringWork()
        let engine = ManagedTTS(engine: LingeringVoice(work: work), model: fixture.model, coordinator: coordinator)
        let reply = Task { for try await _ in engine.synthesize(Self.request) {} }
        await work.waitForStarts(1)

        await engine.cancel(Self.request.id)
        _ = await reply.result
        try await expectInUse(fixture.model, coordinator)
        work.finish.settle()
        try await removeOnceFree(fixture.model, coordinator)
    }

    @Test func aRefusedLeaseNeverReachesTheEngine() async throws {
        let work = LingeringWork()
        let refused = ModelUse(acquire: [refuseLease])
        let recognizer = ManagedSTT(engine: LingeringRecognizer(work: work), use: refused)
        let voice = ManagedTTS(engine: LingeringVoice(work: work), use: refused)

        await #expect(throws: refusal) { try await recognizer.prepare() }
        await #expect(throws: refusal) { try await voice.prepare() }
        await #expect(throws: refusal) { for try await _ in recognizer.transcribe(Self.take) {} }
        await #expect(throws: refusal) { for try await _ in voice.synthesize(Self.request) {} }
        #expect(work.starts == 0)
    }

    @Test func workStartedInANestedScopeKeepsTheOuterModel() async throws {
        let fixture = try await StagedFixture.installed()
        defer { fixture.delete() }
        let coordinator = try RustModelCoordinator()
        let inner = ModelUse(acquire: [])
        let work = LingeringWork()
        let lingering = try await ModelUse([fixture.model], coordinator: coordinator).holding {
            try await inner.holding { Task { await work.finish.wait() } }
        }

        try await expectInUse(fixture.model, coordinator)
        work.finish.settle()
        await lingering.value
        try await removeOnceFree(fixture.model, coordinator)
    }

    private func expectInUse(_ model: ManagedModel, _ coordinator: RustModelCoordinator) async throws {
        let failure = await #expect(throws: EngineFailure.self) { try await coordinator.remove(model) }
        #expect(failure?.code == "model-operation-in-use")
    }

    private func removeOnceFree(_ model: ManagedModel, _ coordinator: RustModelCoordinator) async throws {
        while true {
            do throws(EngineFailure) {
                return try await coordinator.remove(model)
            } catch {
                guard error.code == "model-operation-in-use" else { throw error }
                await Task.yield()
            }
        }
    }
}

private let refusal = EngineFailure(
    module: .session, kind: .fatal, code: "fixture-unavailable", message: "Models are unavailable")

private func refuseLease() async throws(EngineFailure) -> ModelLease? { throw refusal }

private final class LingeringWork: Sendable {
    let finish: CompletionLatch
    private let startCount = Mutex(0)

    @MainActor
    init() {
        finish = CompletionLatch()
    }

    var starts: Int { startCount.withLock { $0 } }
    func recordStart() { startCount.withLock { $0 += 1 } }
    func waitForStarts(_ count: Int) async { while starts < count { await Task.yield() } }

    func stream<Element: Sendable>() -> AsyncThrowingStream<Element, Error> {
        recordStart()
        return AsyncThrowingStream { output in
            let work = Task {
                await finish.wait()
                output.finish()
            }
            output.onTermination = { _ in work.cancel() }
        }
    }
}

private struct LingeringRecognizer: STTEngine {
    let id = ModuleID(rawValue: "lingering-recognizer")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    let work: LingeringWork

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) { work.recordStart() }
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> { work.stream() }
}

private struct LingeringVoice: TTSEngine {
    let id = ModuleID(rawValue: "lingering-voice")
    let capabilities = TTSCapabilities(voices: [], streamingAudioOut: false, outputSampleRate: 24_000)
    let work: LingeringWork

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) { work.recordStart() }
    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> { work.stream() }
    func cancel(_ id: TTSRequestID) async {}
}
