import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Owns the resident PocketTTS `PocketTtsManager` (T4, M1).
///
/// Same reasoning as ``ParakeetModelCache``: the language pack is the largest of the three TTS
/// bundles (~549 MB) and its CoreML compile costs seconds, so residency belongs to a shared cache
/// and the adapter stays a per-request value. `PocketTtsManager` is an `actor` — `Sendable` — so the
/// cache hands it out and the adapter drives synthesis itself, the ``ParakeetModelCache`` split
/// rather than the WhisperKit one.
///
/// **English only in v1.** `PocketTtsManager` bakes its language in at `init` (`PocketTtsManager`
/// documents "to switch languages, create a new manager"), and English is the only pack this
/// package's consumer downloads. A second language is one construction parameter and a second cache
/// key away; guessing at it now would be surface nobody calls.
public actor PocketTTSModelCache {

    /// The process-wide cache. Consumers that want their own residency (a test, a second engine)
    /// can construct one.
    public static let shared = PocketTTSModelCache()

    private let entries = SingleEntryCache<PocketTtsManager>()
    private let lease = SerialLease()

    public init() {}

    // MARK: - Paths

    /// The language pack this adapter runs: the only one whose bytes the consumer downloads.
    static let language = PocketTtsLanguage.english

    /// Where FluidAudio will **actually** read the models from, given the directory a consumer
    /// passes.
    ///
    /// PocketTTS does not read the directory it is handed. `PocketTtsResourceDownloader.ensureModels`
    /// appends three components of its own — `Models/` (`PocketTtsConstants.defaultModelsSubdirectory`),
    /// the repo folder, then the language's own subdirectory
    /// (`PocketTtsResourceDownloader.swift:44-50` at the pinned 0.15.5) — and `PocketTtsModelStore`
    /// loads from that same derivation. So a consumer who points at `…/fluidaudio` gets
    /// `…/fluidaudio/Models/pocket-tts/<pack>` loaded, and an availability check that looked at the
    /// passed directory would cheerfully disagree with the loader. One function derives it; the
    /// check below and every failure message use it.
    ///
    /// Note this is an *additive* derivation, unlike ``ParakeetModelCache/resolvedModelDirectory(for:)``
    /// — nothing is dropped — but the effect on a caller is the same: passed ≠ read.
    public nonisolated static func resolvedModelDirectory(for directory: URL) -> URL {
        directory
            .appending(path: PocketTtsConstants.defaultModelsSubdirectory)
            .appending(path: Repo.pocketTts.folderName)
            .appending(path: language.repoSubdirectory)
    }

    /// Whether the language pack is present where the loader will look.
    ///
    /// The file list is FluidAudio's own (`ModelNames.PocketTTS.requiredModels(precision:placement:)`
    /// for the placement this cache loads), so a change to the required set upstream cannot leave
    /// this check asserting a stale one. This is the *existence pre-check* M11 keeps: it turns a
    /// missing model into an answer with no I/O, and — more usefully — into a message that names
    /// this package's own contract instead of a FluidAudio download starting behind the user's back.
    public nonisolated static func isInstalled(in directory: URL) -> Bool {
        let root = resolvedModelDirectory(for: directory)
        return Self.requiredFiles.allSatisfy {
            FileManager.default.fileExists(atPath: root.appending(path: $0).path)
        }
    }

    /// The files a consumer's downloader has to leave in ``resolvedModelDirectory(for:)``.
    ///
    /// Published because the consumer owns downloading (L7) and must be able to check for exactly
    /// what this cache will load — an app whose "Downloaded" badge and this cache's pre-check
    /// disagree is the bug this constant exists to prevent.
    public nonisolated static let requiredFiles: Set<String> = ModelNames.PocketTTS.requiredModels(
        precision: precision, placement: placement)

    /// The build this cache loads. Both are `PocketTtsManager`'s own defaults at the pinned 0.15.5,
    /// stated here rather than inherited so the required-file set above cannot drift away from what
    /// the manager below actually asks for.
    static let precision = PocketTtsPrecision.fp16
    static let placement = PocketTtsModelPlacement.gpu

    // MARK: - Residency

    /// Loads the language pack, or joins the load already in flight. Idempotent.
    public func load(directory: URL) async throws(EngineFailure) {
        try await withModelLoadErrorMapping(
            cancelled: ModelLoadErrorMapping.cancelled(
                module: .tts, engineName: "pockettts", directory: directory),
            failure: {
                ModelLoadErrorMapping.loadFailure(
                    module: .tts, engineName: "pockettts", directory: directory, error: $0)
            },
            { _ = try await self.manager(directory: directory) }
        )
    }

    public func clone(directory: URL, source: URL, destination: URL) async throws {
        try await withManager(directory: directory) { manager in
            do {
                _ = try await OfflinePin.retryAfterLoad {
                    try await manager.cloneVoiceToFile(from: source, to: destination)
                }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "pockettts-clone-failed",
                    message: "PocketTTS could not clone a voice from \(source.lastPathComponent)",
                    underlying: "\(error)")
            }
        }
    }

    public func unload() async {
        await lease.afterCurrentWork { await self.entries.unload() }
    }

    func withManager<Value: Sendable>(
        directory: URL, _ operation: @escaping @Sendable (PocketTtsManager) async throws -> Value
    ) async throws -> Value {
        try await lease.exclusively {
            let manager = try await self.manager(directory: directory)
            try Task.checkCancellation()
            return try await operation(manager)
        }
    }

    /// The resident manager, loading it if needed. Internal: the public seam is ``PocketTTSEngine``.
    func manager(directory: URL) async throws -> PocketTtsManager {
        return try await withModelLoadErrorMapping(
            directory: Self.resolvedModelDirectory(for: directory),
            module: .tts, engineName: "pockettts"
        ) {
            try await entries.value(for: Self.resolvedModelDirectory(for: directory).path) {
                guard Self.isInstalled(in: directory) else {
                    throw ModelLoadErrorMapping.missing(
                        module: .tts,
                        engineName: "pockettts",
                        directory: Self.resolvedModelDirectory(for: directory),
                        detail: Self.requiredFiles.sorted().joined(separator: ", "))
                }

                // L7/P1 — pin offline *around* the load, and here the pin is load-bearing rather
                // than ceremony. Unlike ``CohereModelCache``, whose loader only opens files it built
                // paths to, `PocketTtsManager.initialize()` runs `PocketTtsModelStore.loadIfNeeded`,
                // which calls `ModelHub.download` for anything missing
                // (`PocketTtsResourceDownloader.swift:44-50` at 0.15.5). The pre-check above already
                // covers the model set, so the pin closes the gap between "what this package knows
                // to check for" and "what that loader would fetch" — half a gigabyte, silently, from
                // inside a menu-bar app the user asked to speak one sentence.
                //
                // Unlike ``ParakeetModelCache`` there is no purge hazard to close: no TTS backend
                // routes through `ModelHub.loadModels`, so none of them purge-and-re-fetch on a
                // failed load. Re-check that on a FluidAudio bump.
                //
                // The pin is restored afterwards, and that is not fussiness: `ModelHub.offlineMode`
                // is a *process-global* kill switch over every FluidAudio download surface, and L7
                // keeps downloading as the consumer's job. ``OfflinePin`` is what makes holding and
                // restoring it safe while an STT model is warming on another task.
                return try await OfflinePin.withPinned {
                    let manager = PocketTtsManager(
                        language: Self.language, directory: directory, precision: Self.precision,
                        placement: Self.placement)
                    try await manager.initialize()
                    return manager
                }
            }
        }
    }

}
