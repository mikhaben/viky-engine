import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Owns the resident Kokoro `KokoroAneManager` and the precondition it cannot speak English without
/// (T4, M1).
///
/// Same reasoning as ``ParakeetModelCache``: the seven-stage ANE chain is ~330 MB and its first-use
/// compile costs seconds, so residency belongs to a shared cache and the adapter stays a per-request
/// value. `KokoroAneManager` is an `actor` — `Sendable` — so it crosses isolation domains on its own.
///
/// **English only in v1**, for the same reason as ``PocketTTSModelCache``: the variant is baked in
/// at `init`, English is the only variant this package's consumer downloads, and Kokoro's Japanese
/// variant refuses text input outright (`KokoroAneManager` throws `inputProcessingFailed` for any
/// text-based call at the pinned 0.15.7).
public actor KokoroModelCache {

    /// The process-wide cache. Consumers that want their own residency (a test, a second engine)
    /// can construct one.
    public static let shared = KokoroModelCache()

    private let entries = SingleEntryCache<KokoroAneManager>()

    public init() {}

    // MARK: - Paths

    static let variant = KokoroAneVariant.english

    /// Where FluidAudio will **actually** read the ANE chain from, given the directory a consumer
    /// passes: `<directory>/kokoro-82m-coreml/ANE` (`Repo.kokoroAne.folderName`).
    ///
    /// Additive rather than the drop-and-re-append `AsrModels` does, but the consequence for a
    /// caller is identical — passed ≠ read — so, as with Parakeet, one function derives it and both
    /// the check and the failure messages use it
    /// (`KokoroAneResourceDownloader.ensureModels`, `:22-24` at the pinned 0.15.7).
    public nonisolated static func resolvedModelDirectory(for modelsDirectory: URL) -> URL {
        modelsDirectory.appending(path: variant.repo.folderName)
    }

    /// Where the shared English grapheme-to-phoneme assets are read from — **not** derived from the
    /// consumer's directory, and that is the trap this constant exists to name.
    ///
    /// `G2PModel.shared` is a process-wide singleton that hardcodes
    /// `TtsCacheDirectory.ensure()/Models/<Repo.kokoro.folderName>` and reads nothing else
    /// (`G2PModel.swift:168-170` at the pinned 0.15.7); `KokoroAneManager.initialize()` even passes
    /// `nil` to `ensureG2PAssets` deliberately, with a comment saying why. So a consumer that
    /// downloads the G2P bundle into *its own* models directory has written bytes nothing will ever
    /// read, and its "downloaded" badge will be wrong while first use reaches for the network.
    ///
    /// Derived from FluidAudio's own two constants so it cannot drift from where the singleton
    /// looks. `nil` only if the cache root cannot be created, which is also the only condition under
    /// which the loader would fail for the same reason.
    public nonisolated static var g2pDirectory: URL? {
        guard let root = try? TtsCacheDirectory.ensure() else { return nil }
        return
            root
            .appending(path: KokoroAneResourceDownloader.modelsSubdirectory)
            .appending(path: Repo.kokoro.folderName)
    }

    /// The files a consumer's downloader has to leave in ``resolvedModelDirectory(for:)``.
    public nonisolated static let requiredFiles: Set<String> = ModelNames.KokoroAne.requiredModels

    /// The files a consumer's downloader has to leave in ``g2pDirectory``.
    public nonisolated static let requiredG2PFiles: Set<String> = ModelNames.G2P.requiredModels

    /// Whether the ANE chain is present where the loader will look. Says nothing about G2P — see
    /// ``isG2PInstalled()``, which is a separate answer because it is a separate download in a
    /// separate place.
    public nonisolated static func isInstalled(in modelsDirectory: URL) -> Bool {
        let directory = resolvedModelDirectory(for: modelsDirectory)
        return requiredFiles.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
    }

    /// Whether the English G2P assets are present where `G2PModel.shared` will look.
    ///
    /// Kokoro cannot speak a word of English without them: every text call runs through the
    /// phonemizer, and `G2PModel.loadIfNeeded` only ever *reads* — it never downloads. So this is a
    /// hard precondition, not a quality knob, and it is checked before the load rather than
    /// discovered as `vocabLoadFailed` several hundred megabytes in.
    public nonisolated static func isG2PInstalled() -> Bool {
        guard let directory = g2pDirectory else { return false }
        return requiredG2PFiles.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
    }

    // MARK: - Residency

    /// Loads the ANE chain, or joins the load already in flight. Idempotent.
    public func load(modelsDirectory: URL) async throws(EngineFailure) {
        try await withModelLoadErrorMapping(
            cancelled: ModelLoadErrorMapping.cancelled(
                module: .tts, engineName: "kokoro", directory: modelsDirectory),
            failure: {
                ModelLoadErrorMapping.loadFailure(
                    module: .tts, engineName: "kokoro", directory: modelsDirectory, error: $0)
            },
            { _ = try await self.manager(modelsDirectory: modelsDirectory) }
        )
    }

    /// Evicts the resident manager.
    public func unload() async {
        await entries.unload()
    }

    /// The resident manager, loading it if needed. Internal: the public seam is ``KokoroTTSEngine``.
    func manager(modelsDirectory: URL) async throws -> KokoroAneManager {
        return try await withModelLoadErrorMapping(
            directory: Self.resolvedModelDirectory(for: modelsDirectory),
            module: .tts, engineName: "kokoro"
        ) {
            try await entries.value(for: Self.resolvedModelDirectory(for: modelsDirectory).path) {
                guard Self.isInstalled(in: modelsDirectory) else {
                    throw ModelLoadErrorMapping.missing(
                        module: .tts,
                        engineName: "kokoro",
                        directory: Self.resolvedModelDirectory(for: modelsDirectory),
                        detail: Self.requiredFiles.sorted().joined(separator: ", "))
                }
                // Checked *before* the pin, and before the 330 MB load, because the failure it
                // produces is the one a consumer can act on: the chain can be perfectly installed
                // and English still cannot be spoken.
                guard Self.isG2PInstalled() else { throw Self.g2pMissing() }

                // L7/P1 — the same load-bearing pin as ``PocketTTSModelCache``, and here it closes a
                // second door as well: `KokoroAneManager.initialize()` calls
                // `KokoroAneResourceDownloader.ensureG2PAssets(directory: nil)` unconditionally for
                // English, which downloads into the cache root above. With the assets present that
                // call returns early and the pin never trips; without them the guard above has
                // already said so in this package's own words.
                //
                // No purge hazard to close, unlike Parakeet: no TTS backend routes through
                // `ModelHub.loadModels`. Re-check on a FluidAudio bump.
                return try await OfflinePin.withPinned {
                    let manager = KokoroAneManager(variant: Self.variant, directory: modelsDirectory)
                    try await manager.initialize()
                    return manager
                }
            }
        }
    }

    // MARK: - Failures

    /// The precondition with its own code, because the fix is its own thing: the model is installed,
    /// the assets that turn letters into sounds are not, and no amount of retrying the model
    /// download reaches them — they live in FluidAudio's shared cache, not in the consumer's folder.
    private static func g2pMissing() -> EngineFailure {
        EngineFailure(
            module: .tts, kind: .recoverable, code: "kokoro-g2p-missing",
            message: "Kokoro cannot speak English without its grapheme-to-phoneme assets, and the engine "
                + "never downloads: \(Self.requiredG2PFiles.sorted().joined(separator: ", ")) must already be in "
                + (Self.g2pDirectory?.path ?? "FluidAudio's shared TTS cache")
                + ". Download Kokoro again to fetch them.")
    }

}
