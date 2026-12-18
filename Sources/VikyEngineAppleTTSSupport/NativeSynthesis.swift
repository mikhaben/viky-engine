import Foundation
import VikyEngineCore

public struct NativeSynthesis: Sendable {
    private let engine: any TTSEngine

    package init(engine: any TTSEngine) {
        self.engine = engine
    }

    public func frames(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        engine.synthesize(request)
    }

    public func cancel(_ id: TTSRequestID) async {
        await engine.cancel(id)
    }

    public static func decode(
        container bytes: Data, fileExtension: String, source: String
    ) async throws -> TTSChunk {
        let decoded = try await AudioBytesDecoder.decode(bytes, fileExtension: fileExtension, source: source)
        return TTSChunk(samples: decoded.samples, sampleRate: decoded.sampleRate)
    }
}
