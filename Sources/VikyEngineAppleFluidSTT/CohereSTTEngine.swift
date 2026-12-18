import FluidAudio
import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// On-device transcription through Cohere Transcribe (CoreML, via FluidAudio).
///
/// A cheap per-take value (M1) over the shared ``CohereModelCache``, the same shape as
/// ``ParakeetSTTEngine``: samples in, no temp file, no resampling detour, and the model never
/// downloads.
///
/// The one thing that makes this adapter different from every other STT engine here is that it
/// cannot decline to pick a language — see ``run(_:)``.
public struct CohereSTTEngine: STTEngine {

    public let id = ModuleID(rawValue: "cohere")

    /// Batch. The language list is finite and worth publishing: it is not advice, it is the set of
    /// decoder start tokens this model has.
    public let capabilities = STTCapabilities(
        streaming: false, languages: STTLanguageSupport.cohere.capabilityList, wantsSampleRate: SampleClock.sampleRate)

    /// The language authority for this engine (L3). Derived from FluidAudio's own
    /// `CohereAsrConfig.Language`, so it cannot drift from what the decoder accepts.
    public static let languageSupport = STTLanguageSupport.cohere

    private let modelDirectory: URL
    private let hints: STTHintStore
    private let cache: CohereModelCache
    private let transcribeOverride: (@Sendable ([Float], CohereAsrConfig.Language) async throws -> String)?

    /// - Parameters:
    ///   - modelDirectory: the directory holding the compiled encoder, decoder and `vocab.json`.
    ///     Read verbatim — see ``CohereModelCache/isInstalled(in:)``.
    ///   - hints: **this take's** hint store, read at transcribe-time. Cohere takes no decoding
    ///     prompt, so only `language` is used.
    ///   - cache: where the models live. Defaults to the process-wide one.
    public init(
        modelDirectory: URL, hints: STTHintStore = STTHintStore(), cache: CohereModelCache = .shared
    ) {
        self.modelDirectory = modelDirectory
        self.hints = hints
        self.cache = cache
        self.transcribeOverride = nil
    }

    package init(
        modelDirectory: URL = URL(filePath: "/nonexistent/cohere"),
        hints: STTHintStore = STTHintStore(),
        transcribe: @escaping @Sendable ([Float], CohereAsrConfig.Language) async throws -> String
    ) {
        self.modelDirectory = modelDirectory
        self.hints = hints
        self.cache = CohereModelCache()
        self.transcribeOverride = transcribe
    }

    public func isAvailable() async -> Bool {
        CohereModelCache.isInstalled(in: modelDirectory)
    }

    public func loadModel() async throws(EngineFailure) {
        try await cache.load(modelDirectory: modelDirectory)
    }

    public func prepare() async throws(EngineFailure) {
        try await loadModel()
    }

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let hints = hints.hints
        return STTSingleShot.stream { try await self.run(audio, hints: hints) }
    }

    private func run(_ audio: STTAudioSource, hints: STTHints) async throws -> STTResult {
        let use = try STTModelAccess.beginOperation(in: modelDirectory)
        defer { use.finish() }
        let batch = try STTSingleShot.batchSamples(from: audio, engine: "CohereSTTEngine")
        let samples = batch.samples
        let terms = STTPromptComposer.cleanedTerms(hints.terms)
        let sampleRate = batch.sampleRate
        try STTSingleShot.checkSampleRate(
            sampleRate, required: Double(CohereAsrConfig.sampleRate),
            engine: "Cohere Transcribe", lead: "requires")

        // Cohere has **no auto-detect**. The language is a decoder start token, so some concrete
        // language is going to be decoded with whatever the caller says — which makes this the one
        // adapter where `STTLanguageSupport.resolve`'s `nil` cannot mean "let the model decide".
        //
        // English is the default because it is FluidAudio's default for this pipeline
        // (`CoherePipeline.transcribe(audio:models:language:…)` declares `language: … = .english`),
        // not because the model card recommends it or because English is a sensible neutral. An
        // unset hint and a hint this model cannot honour — Ukrainian and Russian are both outside
        // its 14 — land in the same place, and both produce a fluent, confident, wrong transcript
        // rather than an error. That is why `capabilities.languages` publishes the set: the
        // consumer is expected to warn *before* getting here, and cannot if it has to guess.
        let language =
            Self.languageSupport.resolve(hints.language)
            .flatMap(CohereAsrConfig.Language.init(rawValue:)) ?? .english

        let rawText: String
        do {
            if let transcribeOverride {
                rawText = try await transcribeOverride(samples, language)
            } else {
                let resident = try await cache.resident(modelDirectory: modelDirectory)
                try Task.checkCancellation()
                // `transcribeLong` hands audio under one 35 s decoder window straight to `transcribe`
                // and is byte-identical to it there, so it is always the right entry point for
                // dictation: most takes are seconds long, and the ones that are not still work.
                let result = try await resident.pipeline.transcribeLong(
                    audio: samples, models: resident.models, language: language)
                rawText = result.text
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // The one FluidAudio error worth its own code: too little audio to fill a single mel
            // frame. "Invalid input" reads like corruption when the take was simply too short, and a
            // consumer routes this to "hold the key a little longer", not to a bug report.
            if case CohereAsrError.invalidInput = error {
                let seconds = Double(samples.count) / Double(CohereAsrConfig.sampleRate)
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "stt-audio-too-short",
                    message: "Cohere Transcribe could not read any audio out of this take — it is "
                        + String(format: "%.2f", seconds) + " s.")
            }
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "cohere-transcribe-failed",
                message: "Cohere Transcribe failed on \(samples.count) samples",
                underlying: "\(error)")
        }

        // The echoed language is the one that was *decoded*, not one that was detected — this model
        // has no detection to report. It is still the honest answer to "what language is this
        // transcript in": the start token decided it.
        let transcript = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let corrected = terms.isEmpty ? transcript : VocabularyCorrector(terms: terms).correct(transcript)
        return STTResult(text: corrected, state: .final, language: language.rawValue)
    }
}
