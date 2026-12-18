import VikyEngineCore

public struct RecognitionSpeechDetector: Sendable {
    public typealias Detect = @Sendable (_ samples: [Float], _ sampleRate: Double) async -> Bool?

    public let id: String
    public let qualified: Bool
    private let detect: Detect

    public init(id: String, qualified: Bool = false, detect: @escaping Detect) {
        self.id = id
        self.qualified = qualified
        self.detect = detect
    }

    func evidence(in samples: [Float], sampleRate: Double) async -> RecognitionEvidence {
        switch await detect(samples, sampleRate) {
        case nil: .unavailable
        case false?: .noSpeech
        case true?: .speech
        }
    }
}

enum RecognitionEvidence: Sendable {
    case unavailable
    case noSpeech
    case speech
}

func recognitionStream(
    _ run: @escaping @Sendable (_ emit: @escaping @Sendable (STTResult) -> Void) async throws -> STTResult
) -> AsyncThrowingStream<STTResult, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                continuation.yield(try await run { continuation.yield($0) })
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

func recognitionFailure(code: String, message: String, underlying: String? = nil) -> EngineFailure {
    EngineFailure(module: .stt, kind: .recoverable, code: code, message: message, underlying: underlying)
}

extension STTAudioSource {
    func completeTake(for engine: String) throws(EngineFailure) -> (samples: [Float], sampleRate: Double) {
        guard case .samples(let samples, let sampleRate) = self else {
            throw recognitionFailure(
                code: "stt-batch-only",
                message: "\(engine) transcribes a complete take (capabilities.streaming == false); "
                    + "pass STTAudioSource.samples")
        }
        return (samples, sampleRate)
    }
}
