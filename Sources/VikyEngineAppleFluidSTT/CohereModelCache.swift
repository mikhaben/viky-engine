import FluidAudio
import Foundation
import VikyEngineAppleSupport
import VikyEngineCore

/// Owns the resident Cohere Transcribe models and the pipeline that runs them (M1).
///
/// Same reasoning as ``ParakeetModelCache`` and ``WhisperKitModelCache``: this is the largest bundle
/// any adapter here loads (~2.2 GB on disk), its first-use CoreML compile is the longest, and a
/// per-take reload would put seconds into every turn. Single-entry and directory-keyed.
///
/// Nothing needs a box: `CoherePipeline` is an actor and `LoadedModels` is a `Sendable` struct, so
/// the resident value crosses isolation domains on its own and the adapter runs the transcription
/// itself — the ``ParakeetSTTEngine`` split rather than the WhisperKit one.
public actor CohereModelCache {

    /// The process-wide cache. Consumers that want their own residency (a test, a second engine)
    /// can construct one.
    public static let shared = CohereModelCache()

    /// A loaded model set and the pipeline that decodes with it.
    ///
    /// They travel together because they are evicted together: dropping the models while keeping a
    /// pipeline would keep a live actor pointing at nothing. The pipeline itself is stateless across
    /// calls — its only stored property is a mel extractor built from constants — so one per
    /// resident model set is exactly the right lifetime, and concurrent takes need no serialization
    /// (contrast ``WhisperKitModelCache/serialized(_:)``, where the model *is* the mutable state).
    struct Resident: Sendable {
        let pipeline: CoherePipeline
        let models: CoherePipeline.LoadedModels
    }

    private let entries = SingleEntryCache<Resident>()

    public init() {}

    // MARK: - Paths

    /// Whether the model set is present in `modelDirectory`.
    ///
    /// The file list is FluidAudio's own (`ModelNames.CohereTranscribe.requiredModels`), so a change
    /// to the required set upstream cannot leave this check asserting a stale one. That constant is
    /// the **v2** decoder's set, which is what `CoherePipeline.loadModels` loads by default and
    /// therefore what this cache asks for; the legacy v1 decoder has its own set
    /// (`requiredModelsLegacy`) and is not offered here.
    ///
    /// Unlike Parakeet there is nothing to derive. `AsrModels.load(from:)` drops the last path
    /// component and re-appends the repo's own folder name, so a Parakeet consumer's directory and
    /// the loader's directory can disagree (P2). Cohere's loader appends only the compiled
    /// filenames to the directories it is handed (`CoherePipeline.swift:397-399` at the pinned
    /// 0.15.5), so the directory passed *is* the directory read — this check and the load share the
    /// URL itself rather than a derivation of it.
    public nonisolated static func isInstalled(in modelDirectory: URL) -> Bool {
        ModelNames.CohereTranscribe.requiredModels.allSatisfy {
            FileManager.default.fileExists(atPath: modelDirectory.appending(path: $0).path)
        }
    }

    // MARK: - Residency

    /// Loads the model set, or joins the load already in flight. Idempotent; the consumer's
    /// record-start prewarm (M11) calls it.
    public func load(modelDirectory: URL) async throws(EngineFailure) {
        try await withModelLoadErrorMapping(
            cancelled: ModelLoadErrorMapping.cancelled(
                module: .stt, engineName: "cohere", directory: modelDirectory),
            failure: {
                ModelLoadErrorMapping.loadFailure(
                    module: .stt, engineName: "cohere", directory: modelDirectory, error: $0)
            },
            { _ = try await self.resident(modelDirectory: modelDirectory) }
        )
    }

    /// Evicts the resident models.
    public func unload() async {
        await entries.unload()
    }

    /// The resident pipeline and models, loading them if needed. Internal: the public seam is
    /// ``CohereSTTEngine``.
    func resident(modelDirectory: URL) async throws -> Resident {
        let directory = modelDirectory
        return try await withModelLoadErrorMapping(
            directory: directory, module: .stt, engineName: "cohere"
        ) {
            try await entries.value(for: directory.path, operationDirectory: directory) {
                // The existence pre-check M11 keeps: it turns a missing model into an answer with no
                // I/O, and — more usefully — into a message that names the engine's own contract
                // instead of FluidAudio's `modelNotFound(…decoder…)`, which reads like corruption
                // when the truth is that nothing was ever downloaded.
                //
                // No `ModelHub.offlineMode` pin here, unlike Parakeet's loader, and its absence is
                // deliberate rather than forgotten: `CoherePipeline.loadModels` never touches
                // `ModelHub`. It calls `MLModel.load(contentsOf:)` on paths it built itself and
                // reads `vocab.json` off disk (`CoherePipeline.swift:387-424`), so there is no
                // download surface for the pin to close — P1's purge-and-re-fetch hazard, which is
                // `ModelHub.loadModels`' recovery path, structurally does not exist here. Pinning a
                // *process-global* download kill switch around a load that cannot download would be
                // ceremony with a real cost (it would disable the consumer's own downloader for the
                // duration). Re-check this on a FluidAudio bump: if Cohere ever moves onto
                // `ModelHub.loadModels`, the pin becomes load-bearing overnight.
                guard Self.isInstalled(in: directory) else {
                    throw ModelLoadErrorMapping.missing(
                        module: .stt,
                        engineName: "cohere",
                        directory: directory,
                        detail: ModelNames.CohereTranscribe.requiredModels.sorted().joined(separator: ", "))
                }

                // Encoder, decoder and vocabulary all ship in the one quantized directory, so the
                // three parameters are the same URL — the split exists for mixed-precision setups.
                let models = try await CoherePipeline.loadModels(
                    encoderDir: directory, decoderDir: directory, vocabDir: directory)
                return Resident(pipeline: CoherePipeline(), models: models)
            }
        }
    }
}
