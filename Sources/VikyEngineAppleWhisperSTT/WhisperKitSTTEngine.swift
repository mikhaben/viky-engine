import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore
import WhisperKit

/// On-device transcription through WhisperKit (CoreML), reading an already-downloaded model folder.
///
/// A cheap per-take value (M1): construct one per transcription with that take's ``STTHintStore``.
/// Model residency lives in ``WhisperKitModelCache`` — which is what lets a language change between
/// takes cost nothing (W2), and what makes `unload()` something a consumer asks the cache for
/// rather than something an adapter's lifetime accidentally decides.
///
/// This adapter only loads: `modelFolder` is whatever the consumer's provisioner installed, and a missing or
/// half-written folder surfaces as a recoverable turn failure rather than a background fetch.
public struct WhisperKitSTTEngine: STTEngine {

    public let id = ModuleID(rawValue: "whisperkit")

    /// WhisperKit decodes a complete take, so the session drives the batch flow. `languages: nil`
    /// is accurate: the multilingual models accept any Whisper language code and auto-detect
    /// otherwise (``STTLanguageSupport/any``).
    public let capabilities = STTCapabilities(
        streaming: false, languages: STTLanguageSupport.any.capabilityList, wantsSampleRate: SampleClock.sampleRate)

    /// The language authority for this engine, for a consumer that needs to reason about coverage
    /// without holding an adapter (L3).
    public static let languageSupport = STTLanguageSupport.any

    private let modelFolder: URL
    private let tokenizerFolder: URL?
    private let hints: STTHintStore
    private let cache: WhisperKitModelCache
    private let warmup: Bool

    /// - Parameters:
    ///   - modelFolder: the leaf folder holding the compiled `*.mlmodelc` bundles of one variant.
    ///   - hints: **this take's** hint store, read at transcribe-time.
    ///   - cache: where the model lives. Defaults to the process-wide one.
    ///   - warmup: when `true` (default), `prepare()` runs one bundled speech clip through the
    ///     serialized decoder so a broken resident model fails before the first take.
    public init(
        modelFolder: URL, tokenizerFolder: URL? = nil, hints: STTHintStore = STTHintStore(),
        cache: WhisperKitModelCache = .shared, warmup: Bool = true
    ) {
        self.modelFolder = modelFolder
        self.tokenizerFolder = tokenizerFolder
        self.hints = hints
        self.cache = cache
        self.warmup = warmup
    }

    /// Cheap and offline: all three compiled model bundles are present, or they are not (W3).
    public func isAvailable() async -> Bool {
        WhisperKitModelCache.isInstalled(in: modelFolder)
    }

    public func loadModel() async throws(EngineFailure) {
        try await cache.load(modelFolder: modelFolder, tokenizerFolder: tokenizerFolder)
    }

    public func prepare() async throws(EngineFailure) {
        try await loadModel()
        guard warmup else { return }
        try await warmupIfBundled()
    }

    private func warmupIfBundled() async throws(EngineFailure) {
        let samples = try WarmupClip.samples()
        do {
            // Warmup exercises load + CoreML compilation + the decode pipeline; it is not a
            // transcription-quality check. WhisperKit legitimately returns an empty transcript
            // for a 1-second clip on some models (verified: whisper-small decodes the bundled clip
            // to "" while real speech transcribes fine), so only a thrown error fails warmup.
            //
            // Deliberately unprompted. The take's own hints would make the warm-up a *prompted*
            // decode of a 1 s clip, which reliably comes back control-only — so every prewarm would
            // fire the W6 prompt-free retry, pay a second decode, and log a `whisperkit.prompt-retry`
            // notice that exists precisely to mark the rare real case. It would also put the clip in
            // reach of `PromptEchoFilter`, which has no business failing a load check.
            _ = try await cache.warmup(
                modelFolder: modelFolder, tokenizerFolder: tokenizerFolder,
                samples: samples, hints: STTHints())
        } catch {
            throw WarmupClip.failure(
                "WhisperKit warmup decode of \(modelFolder.lastPathComponent) failed",
                underlying: "\(error)")
        }
    }

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        STTSingleShot.stream { try await self.run(audio) }
    }

    private func run(_ audio: STTAudioSource) async throws -> STTResult {
        let batch = try STTSingleShot.batchSamples(from: audio, engine: "WhisperKitSTTEngine")
        let samples = batch.samples
        let sampleRate = batch.sampleRate
        try STTSingleShot.checkSampleRate(
            sampleRate, required: Double(WhisperKit.sampleRate), engine: "WhisperKit", lead: "requires")

        // Late binding: read the store here, not at construction.
        return try await cache.transcribe(
            modelFolder: modelFolder, tokenizerFolder: tokenizerFolder, samples: samples,
            hints: hints.hints)
    }
}
