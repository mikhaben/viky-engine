import FluidAudio
import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

extension NativeRecognizer {
    public static func cohere(modelDirectory: URL) -> NativeRecognizer {
        NativeRecognizer(
            family: .cohere, languages: .cohere,
            isAvailable: { CohereModelCache.isInstalled(in: modelDirectory) },
            prepare: { _ async throws(EngineFailure) in
                try await CohereModelCache.shared.load(modelDirectory: modelDirectory)
            },
            decode: {
                try await decodeCohere(
                    $0, sampleRate: $1, language: $2, prompt: $3, modelDirectory: modelDirectory)
            })
    }

    private static func decodeCohere(
        _ samples: [Float], sampleRate: Double, language: String?, prompt: String?, modelDirectory: URL
    ) async throws -> NativeDecodeResult {
        let engine = "Cohere Transcribe"
        try checkSampleRate(sampleRate, engine: engine)
        try refusePrompt(prompt, engine: engine)
        guard let language, let code = CohereAsrConfig.Language(rawValue: language) else {
            throw unsupportedLanguage(language ?? "automatic detection", engine: engine)
        }
        let use = try STTModelAccess.beginOperation(in: modelDirectory)
        defer { use.finish() }
        let resident = try await CohereModelCache.shared.resident(modelDirectory: modelDirectory)
        try Task.checkCancellation()
        do {
            let decoded = try await resident.pipeline.transcribeLong(
                audio: samples, models: resident.models, language: code)
            return NativeDecodeResult(text: decoded.text, language: code.rawValue)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if case CohereAsrError.invalidInput = error {
                throw failure(
                    code: "stt-audio-too-short",
                    message: "Cohere Transcribe could not read any audio out of \(samples.count) samples")
            }
            throw failure(
                code: "cohere-transcribe-failed",
                message: "Cohere Transcribe failed on \(samples.count) samples", underlying: "\(error)")
        }
    }
}
