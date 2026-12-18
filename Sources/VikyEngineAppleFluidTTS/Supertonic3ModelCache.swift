import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Owns the resident Supertonic-3 `Supertonic3Manager` (T4, M1).
///
/// The smallest of the three TTS bundles (~238 MB) and still worth a shared cache for the same
/// reason as the others: four CoreML stages compile on first use, and a per-request reload would put
/// seconds into every reply. `Supertonic3Manager` is an `actor` — `Sendable` — so the adapter drives
/// synthesis itself.
public actor Supertonic3ModelCache {

    /// The process-wide cache. Consumers that want their own residency (a test, a second engine)
    /// can construct one.
    public static let shared = Supertonic3ModelCache()

    private let entries = SingleEntryCache<Supertonic3Manager>()

    public init() {}

    // MARK: - Paths and build

    /// The VectorEstimator build this cache loads, stated explicitly rather than left to
    /// `Supertonic3VectorEstimator.default`.
    ///
    /// It *is* that default at the pinned 0.15.5 — ANE-bucketed int4, "~94% on the ANE, ~2.7× faster
    /// end-to-end" in FluidAudio's own words — and naming it here is what lets ``requiredFiles``
    /// below describe the same build. `Supertonic3VectorEstimator.downloadVariant` is `internal`, so
    /// there is no way to derive the file set from the value; two halves that could silently
    /// disagree is exactly the bug a consumer hits as "downloaded, then downloads again on first
    /// use".
    public static let vectorEstimator = Supertonic3VectorEstimator.aneBucketed(.int4)

    /// The `variant` token a consumer passes to `Supertonic3ResourceDownloader.ensureModels` to
    /// fetch the build above.
    ///
    /// The `"ane-"` prefix is FluidAudio's own wire token, mirrored from
    /// `Supertonic3VectorEstimator.downloadVariant` (`Supertonic3Types.swift:114-121` at 0.15.5),
    /// which is `internal` and therefore not readable from here. The quantization half comes from
    /// the public `rawValue` so only the prefix is spelled out.
    public nonisolated static let downloadVariant = "ane-\(Supertonic3Quantization.int4.rawValue)"

    /// Where FluidAudio will **actually** read the models from, given the directory a consumer
    /// passes: `<directory>/supertonic-3` (`Repo.supertonic3.folderName`).
    ///
    /// Additive, like Kokoro's — but passed ≠ read either way, so one function derives it
    /// (`Supertonic3ResourceDownloader.ensureModels`, `:22-23` at the pinned 0.15.5).
    public nonisolated static func resolvedModelDirectory(for modelsDirectory: URL) -> URL {
        modelsDirectory.appending(path: Repo.supertonic3.folderName)
    }

    /// The files a consumer's downloader has to leave in ``resolvedModelDirectory(for:)`` — the set
    /// for ``vectorEstimator``, from FluidAudio's own table, so the two cannot describe different
    /// builds.
    public nonisolated static let requiredFiles: Set<String> = ModelNames.Supertonic3.requiredFiles(
        veVariant: downloadVariant)

    /// Whether the model set is present where the loader will look. Says nothing about voice styles
    /// — those are a per-voice file and ``Supertonic3TTSEngine`` names a missing one itself.
    public nonisolated static func isInstalled(in modelsDirectory: URL) -> Bool {
        let directory = resolvedModelDirectory(for: modelsDirectory)
        return requiredFiles.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
    }

    // MARK: - Residency

    /// Loads the four stages, or joins the load already in flight. Idempotent.
    public func load(modelsDirectory: URL) async throws(EngineFailure) {
        try await withModelLoadErrorMapping(
            cancelled: ModelLoadErrorMapping.cancelled(
                module: .tts, engineName: "supertonic", directory: modelsDirectory),
            failure: {
                ModelLoadErrorMapping.loadFailure(
                    module: .tts, engineName: "supertonic", directory: modelsDirectory, error: $0)
            },
            { _ = try await self.manager(modelsDirectory: modelsDirectory) }
        )
    }

    /// Evicts the resident manager.
    public func unload() async {
        await entries.unload()
    }

    /// The resident manager, loading it if needed. Internal: the public seam is
    /// ``Supertonic3TTSEngine``.
    func manager(modelsDirectory: URL) async throws -> Supertonic3Manager {
        return try await withModelLoadErrorMapping(
            directory: Self.resolvedModelDirectory(for: modelsDirectory),
            module: .tts, engineName: "supertonic"
        ) {
            try await entries.value(for: Self.resolvedModelDirectory(for: modelsDirectory).path) {
                guard Self.isInstalled(in: modelsDirectory) else {
                    throw ModelLoadErrorMapping.missing(
                        module: .tts,
                        engineName: "supertonic",
                        directory: Self.resolvedModelDirectory(for: modelsDirectory),
                        detail: Self.requiredFiles.sorted().joined(separator: ", "))
                }

                // L7/P1 — the same load-bearing pin as the other two on-device caches:
                // `Supertonic3ModelStore.loadIfNeeded` reaches `ModelHub.download` for anything
                // missing (`Supertonic3ResourceDownloader.swift:22-40` at 0.15.5). No purge hazard
                // to close — no TTS backend routes through `ModelHub.loadModels`. Re-check on a
                // FluidAudio bump.
                return try await OfflinePin.withPinned {
                    let manager = Supertonic3Manager(
                        directory: modelsDirectory, vectorEstimator: Self.vectorEstimator)
                    try await manager.initialize()
                    return manager
                }
            }
        }
    }

}
