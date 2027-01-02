import Synchronization
import VikyEngineCore

public struct ManagedSTT: STTEngine {
    public let engine: any STTEngine
    private let use: ModelUse

    public init(engine: any STTEngine, use: ModelUse) {
        self.engine = engine
        self.use = use
    }

    public init(engine: any STTEngine, model: ManagedModel, coordinator: RustModelCoordinator) {
        self.init(engine: engine, use: ModelUse([model], coordinator: coordinator))
    }

    public var id: ModuleID { engine.id }
    public var capabilities: STTCapabilities { engine.capabilities }

    public func isAvailable() async -> Bool { await engine.isAvailable() }

    public func prepare() async throws(EngineFailure) {
        try await use.prepare { () async throws(EngineFailure) in try await engine.prepare() }
    }

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { output in
            let work = Task { await use.relay({ engine.transcribe(audio) }, into: output) }
            output.onTermination = { _ in work.cancel() }
        }
    }
}

public struct ManagedTTS: TTSEngine {
    private final class Requests: Sendable {
        let running = Mutex<[TTSRequestID: Task<Void, Never>]>([:])
    }

    public let engine: any TTSEngine
    private let use: ModelUse
    private let requests = Requests()

    public init(engine: any TTSEngine, use: ModelUse) {
        self.engine = engine
        self.use = use
    }

    public init(engine: any TTSEngine, model: ManagedModel, coordinator: RustModelCoordinator) {
        self.init(engine: engine, use: ModelUse([model], coordinator: coordinator))
    }

    public var id: ModuleID { engine.id }
    public var capabilities: TTSCapabilities { engine.capabilities }

    public func isAvailable() async -> Bool { await engine.isAvailable() }

    public func prepare() async throws(EngineFailure) {
        try await use.prepare { () async throws(EngineFailure) in try await engine.prepare() }
    }

    public func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { output in
            let work = requests.running.withLock { running in
                let work = Task {
                    await use.relay({ engine.synthesize(request) }, into: output)
                    requests.running.withLock { $0[request.id] = nil }
                }
                running[request.id] = work
                return work
            }
            output.onTermination = { _ in work.cancel() }
        }
    }

    public func cancel(_ id: TTSRequestID) async {
        requests.running.withLock { $0.removeValue(forKey: id) }?.cancel()
        await engine.cancel(id)
    }
}
