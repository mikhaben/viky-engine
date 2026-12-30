import Foundation
import VikyEngineCore

public struct NativeRecognizer: Sendable {
    public enum Family: String, Sendable {
        case parakeet
        case whisperKit = "whisperkit"
        case cohere
        case cohereNano = "cohere-nano"
    }

    public typealias Decode =
        @Sendable (_ samples: [Float], _ sampleRate: Double, _ language: String?, _ prompt: String?) async throws ->
        NativeDecodeResult

    public let family: Family
    public let languages: STTLanguageSupport
    private let checkAvailability: @Sendable () -> Bool
    private let load: @Sendable (_ warmup: Bool) async throws(EngineFailure) -> Void
    private let decode: Decode

    public init(
        family: Family, languages: STTLanguageSupport,
        isAvailable: @escaping @Sendable () -> Bool = { true },
        prepare: @escaping @Sendable (_ warmup: Bool) async throws(EngineFailure) -> Void = { _ in },
        decode: @escaping Decode
    ) {
        self.family = family
        self.languages = languages
        self.checkAvailability = isAvailable
        self.load = prepare
        self.decode = decode
    }

    public func isAvailable() -> Bool {
        checkAvailability()
    }

    public func prepare(warmup: Bool = true) async throws(EngineFailure) {
        try await load(warmup)
    }

    public func decode(
        samples: [Float], sampleRate: Double, language: String?, prompt: String? = nil
    ) async throws -> NativeDecodeResult {
        try await decode(samples, sampleRate, language, prompt)
    }
}

extension NativeRecognizer {
    package static func checkSampleRate(_ sampleRate: Double, engine: String) throws(EngineFailure) {
        try STTSingleShot.checkSampleRate(
            sampleRate, required: SampleClock.sampleRate, engine: engine, lead: "requires")
    }

    package static func refusePrompt(_ prompt: String?, engine: String) throws(EngineFailure) {
        guard prompt != nil else { return }
        throw failure(code: "stt-prompt-unsupported", message: "\(engine) does not accept a decoding prompt")
    }

    package static func unsupportedLanguage(_ language: String, engine: String) -> EngineFailure {
        failure(code: "stt-language-unsupported", message: "\(engine) cannot decode with language=\(language)")
    }

    package static func failure(code: String, message: String, underlying: String? = nil) -> EngineFailure {
        EngineFailure(
            module: .stt, kind: .recoverable, code: code, message: message, underlying: underlying)
    }

    package static func decodeWarmupClip(
        named name: String, in directory: URL, trailingSilence: Int = 0,
        using decode: (_ samples: [Float]) async throws -> NativeDecodeResult
    ) async throws(EngineFailure) -> NativeDecodeResult {
        let clip = try WarmupClip.samples()
        do {
            return try await decode(clip + [Float](repeating: 0, count: trailingSilence))
        } catch {
            throw WarmupClip.failure(
                "\(name) warmup decode of \(directory.lastPathComponent) failed", underlying: "\(error)")
        }
    }
}
