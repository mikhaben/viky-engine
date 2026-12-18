import FluidAudio
import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

extension NativeRecognizer {
    public static func parakeet(modelsDirectory: URL) -> NativeRecognizer {
        let recognition = ParakeetRecognition(modelsDirectory: modelsDirectory)
        return NativeRecognizer(
            family: .parakeet, languages: .parakeet,
            isAvailable: { ParakeetModelCache.isInstalled(in: modelsDirectory) },
            prepare: { warmup async throws(EngineFailure) in try await recognition.prepare(warmup: warmup) },
            decode: { try await recognition.decode($0, sampleRate: $1, language: $2, prompt: $3) })
    }
}

struct ParakeetRecognition: Sendable {
    private static let engine = "Parakeet"

    let modelsDirectory: URL

    func prepare(warmup: Bool) async throws(EngineFailure) {
        try await ParakeetModelCache.shared.load(modelsDirectory: modelsDirectory)
        guard warmup else { return }
        let decoded = try await NativeRecognizer.decodeWarmupClip(
            named: Self.engine, in: modelsDirectory,
            trailingSilence: Int(ParakeetSTTEngine.trailingSilenceSeconds * SampleClock.sampleRate)
        ) { try await decode($0, sampleRate: SampleClock.sampleRate, language: nil, prompt: nil) }
        guard decoded.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw WarmupClip.failure(
                "Parakeet warmup decode of \(modelsDirectory.lastPathComponent) produced no "
                    + "output; the model install is broken")
        }
    }

    func decode(
        _ samples: [Float], sampleRate: Double, language: String?, prompt: String?
    ) async throws -> NativeDecodeResult {
        try NativeRecognizer.checkSampleRate(sampleRate, engine: Self.engine)
        try NativeRecognizer.refusePrompt(prompt, engine: Self.engine)
        let language = try language.map { (code: String) throws(EngineFailure) -> Language in
            guard let known = Language(rawValue: code) else {
                throw NativeRecognizer.unsupportedLanguage(code, engine: Self.engine)
            }
            return known
        }
        let use = try STTModelAccess.beginOperation(
            in: ParakeetModelCache.resolvedModelDirectory(for: modelsDirectory))
        defer { use.finish() }
        let manager = try await ParakeetModelCache.shared.manager(modelsDirectory: modelsDirectory)
        try Task.checkCancellation()
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        do {
            let decoded = try await manager.transcribe(
                samples, decoderState: &decoderState, language: language)
            return NativeDecodeResult(
                text: decoded.text, language: language?.rawValue, confidence: decoded.confidence,
                words: Self.words(from: decoded.tokenTimings))
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if case ASRError.invalidAudioData = error {
                throw NativeRecognizer.failure(
                    code: "stt-audio-too-short",
                    message: "Parakeet needs at least \(ASRConstants.minimumAudioDurationSeconds) s of audio.")
            }
            throw NativeRecognizer.failure(
                code: "parakeet-transcribe-failed",
                message: "Parakeet failed to transcribe \(samples.count) samples", underlying: "\(error)")
        }
    }

    static func words(from timings: [TokenTiming]?) -> [NativeWord]? {
        guard let timings else { return nil }
        return ParakeetSTTEngine.wordTokens(in: timings).map { tokens in
            let word = ParakeetSTTEngine.makeWord(from: tokens)
            return NativeWord(
                text: word.text, startSeconds: word.startSeconds, endSeconds: tokens.last?.endTime,
                confidence: word.confidence)
        }
    }
}
