import Foundation
import VikyEngineAppleCohereMetalSTT
import VikyEngineAppleFluidSTT
import VikyEngineAppleSTTSupport
import VikyEngineAppleWhisperSTT
import VikyEngineCore

public struct NativeRecognition: Sendable {
    public enum Model: Sendable, Equatable {
        case parakeet(modelsDirectory: URL)
        case whisperKit(modelFolder: URL, tokenizerFolder: URL?)
        case cohere(modelDirectory: URL)
        case cohereNano(modelDirectory: URL)
    }

    public let model: Model

    public init(model: Model) {
        self.model = model
    }

    public var recognizer: NativeRecognizer {
        switch model {
        case .parakeet(let modelsDirectory): .parakeet(modelsDirectory: modelsDirectory)
        case .whisperKit(let modelFolder, let tokenizerFolder):
            .whisperKit(modelFolder: modelFolder, tokenizerFolder: tokenizerFolder)
        case .cohere(let modelDirectory): .cohere(modelDirectory: modelDirectory)
        case .cohereNano(let modelDirectory): .cohereNano(modelDirectory: modelDirectory)
        }
    }

    public func isAvailable() -> Bool {
        recognizer.isAvailable()
    }

    public func prepare(warmup: Bool = true) async throws(EngineFailure) {
        try await recognizer.prepare(warmup: warmup)
    }

    public func decode(
        samples: [Float], sampleRate: Double, language: String?, prompt: String? = nil
    ) async throws -> NativeDecodeResult {
        try await recognizer.decode(samples: samples, sampleRate: sampleRate, language: language, prompt: prompt)
    }
}
