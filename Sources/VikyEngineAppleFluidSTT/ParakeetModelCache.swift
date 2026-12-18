import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Owns the resident Parakeet v3 `AsrManager` (M1).
///
/// Same reasoning as ``WhisperKitModelCache``: the ~600 MB CoreML bundle plus its ANE compile costs
/// seconds, so residency belongs to a shared cache and the adapter stays a per-take value. Unlike
/// WhisperKit, `AsrManager` is itself an actor — it is `Sendable`, so the cache can hand it out and
/// let the adapter run the transcription where P3/P4 live.
public actor ParakeetModelCache {

    public static let shared = ParakeetModelCache()

    private let entries = SingleEntryCache<AsrManager>()

    public init() {}

    // MARK: - Paths

    /// Where FluidAudio will **actually** read the model from, given the directory a consumer
    /// passes (P2).
    ///
    /// `AsrModels.load(from:)` does not read the directory it is handed: it drops the last path
    /// component and re-appends the repo's own folder name
    /// (`AsrModels.swift:241` → `ModelHub.loadModels(directory:)`, and the same derivation in
    /// `AsrModels.repoPath(from:version:)` at the pinned 0.15.5). A consumer who points at
    /// `…/Models/whatever` therefore gets `…/Models/parakeet-tdt-0.6b-v3` loaded instead, and an
    /// availability check that looked at the passed directory would cheerfully disagree with the
    /// loader. One function derives it; both the check below and the failure messages use it.
    public nonisolated static func resolvedModelDirectory(for modelsDirectory: URL) -> URL {
        modelsDirectory.deletingLastPathComponent().appending(path: Repo.parakeetV3.folderName)
    }

    /// Whether the v3 model set is present where the loader will look.
    ///
    /// The file list is FluidAudio's own (`ModelNames.ASR`), so a change to the required set
    /// upstream cannot leave this check asserting a stale one. This is the *existence pre-check*
    /// M11 keeps alongside the offline pin — offline mode turns a missing model into a typed error
    /// instead of a 600 MB re-download, and this turns it into an answer with no I/O at all.
    public nonisolated static func isInstalled(in modelsDirectory: URL) -> Bool {
        let directory = resolvedModelDirectory(for: modelsDirectory)
        let required =
            ModelNames.ASR.requiredModelsV3(precision: .int8)
            .union([ModelNames.ASR.vocabulary(for: .parakeetV3)])
        return required.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
    }

    // MARK: - Residency

    /// Loads the v3 model set, or joins the load already in flight. Idempotent; the consumer's
    /// record-start prewarm (M11) calls it.
    public func load(modelsDirectory: URL) async throws(EngineFailure) {
        try await withModelLoadErrorMapping(
            cancelled: ModelLoadErrorMapping.cancelled(
                module: .stt, engineName: "parakeet", directory: modelsDirectory),
            failure: {
                ModelLoadErrorMapping.loadFailure(
                    module: .stt, engineName: "parakeet", directory: modelsDirectory, error: $0)
            },
            { _ = try await self.manager(modelsDirectory: modelsDirectory) }
        )
    }

    /// Evicts the resident manager.
    public func unload() async {
        await entries.unload()
    }

    /// The resident `AsrManager`, loading it if needed. Internal: the public seam is
    /// ``ParakeetSTTEngine``.
    func manager(modelsDirectory: URL) async throws -> AsrManager {
        let directory = modelsDirectory
        return try await withModelLoadErrorMapping(
            directory: Self.resolvedModelDirectory(for: directory),
            module: .stt, engineName: "parakeet"
        ) {
            let resolved = Self.resolvedModelDirectory(for: directory)
            guard Self.isInstalled(in: directory) else {
                throw ModelLoadErrorMapping.missing(
                    module: .stt, engineName: "parakeet", directory: resolved)
            }
            return try await entries.value(for: resolved.path, operationDirectory: resolved) {
                // L7/P1 — pin offline *around* the load. On any load failure FluidAudio's default
                // recovery purges the cache and re-downloads ~600 MB; offline mode converts both a
                // missing model and a corrupt one into a plain error the consumer can act on
                // (`ModelHub.loadModels` at 0.15.5 explicitly skips the purge when `offlineMode`).
                //
                // The pin is restored afterwards, and that is not fussiness: `ModelHub.offlineMode`
                // is a *process-global* kill switch over every FluidAudio download surface, and L7
                // keeps downloading as the consumer's job. Leaving it pinned would mean one
                // `prepare()` against a missing model — exactly when the user then presses
                // Download — silently disables the consumer's own downloader for the rest of the
                // process. ``OfflinePin`` is what makes holding and restoring it safe while a TTS
                // voice is warming on another task.
                return try await OfflinePin.withPinned {
                    let models = try await AsrModels.load(from: directory, version: .v3)
                    let manager = AsrManager(config: .default)
                    try await manager.loadModels(models)
                    return manager
                }
            }
        }
    }

}
