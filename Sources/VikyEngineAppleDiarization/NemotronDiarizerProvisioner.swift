import CoreML
import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Installs NVIDIA Nemotron 3 Diarization (preset `fast128`) in the layout FluidAudio's
/// `Nemotron3Models.loadFromHuggingFace(config:cacheDirectory:computeUnits:progressHandler:)` reads:
/// `<root>/nemotron-3-diarization/{.fluidaudio-nemotron3-weights, learnable_sil_emb.bin,
/// monolithic/Nemotron3Diarizer_fast128.mlmodelc/…}`.
///
/// `rootDirectory` is the FluidAudio models root (the loader's `cacheDirectory`), not the repo
/// folder. The loader deletes the repo folder when its weights marker differs from
/// `ModelNames.Nemotron3.weightsVersion`, so a folder with any other marker is not installed.
public struct NemotronDiarizerProvisioner: ModelProvisioner {
    public static let preset = "fast128"

    /// Sum of the Hugging Face tree listing for the files `install` fetches, listed 2026-09-24
    /// (`/api/models/FluidInference/nemotron-3-diarization-coreml/tree/main/…`):
    /// `monolithic/Nemotron3Diarizer_fast128.mlmodelc` — analytics/coremldata.bin 243
    /// + coremldata.bin 755 + model.mil 505,238 + weights/weight.bin 198,590,592 = 199,096,828;
    /// plus root `learnable_sil_emb.bin` 2,048 → 199,098,876 bytes.
    public static var requiredModelBytes: Int64 { 199_098_876 }

    /// Files inside the compiled bundle that the model needs, per the same tree listing.
    static let bundleFiles = ["coremldata.bin", "model.mil", "weights/weight.bin"]

    private static let familyID = ModuleID(rawValue: "nemotron-diarizer")
    public let family = familyID
    private let rootDirectory: URL
    private let recorders: NemotronRecorders

    /// Package-internal recorder closures that call the real vendor in production. Each receives
    /// the repo folder (`<root>/nemotron-3-diarization`, `Repo.nemotron3Diarization.folderName`).
    package struct NemotronRecorders: Sendable {
        let downloadBundle:
            @Sendable (
                URL, @escaping @Sendable (Double) -> Void
            ) async throws -> Void
        let downloadSilenceEmbedding: @Sendable (URL) async throws -> Void

        package init(
            downloadBundle:
                @escaping @Sendable (
                    URL, @escaping @Sendable (Double) -> Void
                ) async throws -> Void,
            downloadSilenceEmbedding: @escaping @Sendable (URL) async throws -> Void
        ) {
            self.downloadBundle = downloadBundle
            self.downloadSilenceEmbedding = downloadSilenceEmbedding
        }
    }

    /// Constructs a provisioner for the FluidAudio models root.
    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
        self.recorders = NemotronRecorders(
            downloadBundle: { repoDirectory, emit in
                let cb: ProgressHandler? = { progress in
                    emit(progress.fractionCompleted)
                }
                _ = try await OfflinePin.retryAfterLoad {
                    try await ModelHub.download(
                        .nemotron3Diarization, subdirectory: Self.bundleSubdirectory,
                        to: repoDirectory, progressHandler: cb)
                }
            },
            downloadSilenceEmbedding: { repoDirectory in
                _ = try await OfflinePin.retryAfterLoad {
                    try await ModelHub.download(
                        .nemotron3Diarization, subdirectory: "", to: repoDirectory,
                        progressHandler: nil,
                        shouldSkip: { $0 != ModelNames.Nemotron3.silenceEmbeddingFile })
                }
            }
        )
    }

    /// Package-internal test constructor that injects recorder closures.
    package init(rootDirectory: URL, recorders: NemotronRecorders) {
        self.rootDirectory = rootDirectory
        self.recorders = recorders
    }

    // MARK: - ModelProvisioner

    public func isInstalled(model: String) async -> Bool {
        guard model == Self.preset else { return false }
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: rootDirectory,
            loaderSaysInstalled: Self.loaderSaysInstalled(root: rootDirectory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        try Self.requireAccepted(model)
        return Self.requiredModelBytes
    }

    public func install(model: String) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        ModelInstallCoordinator.installStream { continuation in
            try await self.performInstall(model: model, continuation: continuation)
        }
    }

    public func remove(model: String) async throws(EngineFailure) {
        try Self.requireAccepted(model)
        try ModelProvisionerRemoval.remove(Self.repoDirectory(root: rootDirectory), module: .stt)
        ModelInstallCoordinator.removeReceipt(
            family: family, model: model, primaryRoot: rootDirectory)
    }

    // MARK: - Private helpers

    package static var config: Nemotron3Config { .fast128 }

    private static var bundleSubdirectory: String {
        "\(config.hubSubdirectory)/\(config.modelFileName)"
    }

    static func repoDirectory(root: URL) -> URL {
        root.appending(path: Repo.nemotron3Diarization.folderName)
    }

    private static func requireAccepted(_ model: String) throws(EngineFailure) {
        guard model == preset else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Nemotron diarizer accepts only '\(preset)'; got \(model)")
        }
    }

    private static func weightsMarkerMatches(in repoDirectory: URL) -> Bool {
        let marker = repoDirectory.appending(path: ModelNames.Nemotron3.weightsVersionFile)
        guard let data = try? Data(contentsOf: marker),
            let stored = String(data: data, encoding: .utf8)
        else { return false }
        return stored.trimmingCharacters(in: .whitespacesAndNewlines)
            == ModelNames.Nemotron3.weightsVersion
    }

    static func loaderSaysInstalled(root: URL) -> Bool {
        let repo = repoDirectory(root: root)
        let bundle = repo.appending(path: bundleSubdirectory)
        let paths =
            bundleFiles.map { bundle.appending(path: $0) }
            + [repo.appending(path: ModelNames.Nemotron3.silenceEmbeddingFile)]
        let filesExist = paths.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        return filesExist && weightsMarkerMatches(in: repo)
    }

    private func performInstall(
        model: String,
        continuation: AsyncThrowingStream<ModelInstallProgress, Error>.Continuation
    ) async throws {
        try Self.requireAccepted(model)
        try ModelInstallCoordinator.guardInFlight(family: family, model: model, module: .stt)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: model) }

        try ModelInstallCoordinator.preflight(
            requiredBytes: Self.requiredModelBytes, at: rootDirectory, module: .stt)

        let repo = Self.repoDirectory(root: rootDirectory)
        // Same rule as the loader's stale-cache discard: bundles are keyed by preset name, not by
        // weights, so files under another weights marker must not survive into this install.
        if FileManager.default.fileExists(atPath: repo.path), !Self.weightsMarkerMatches(in: repo) {
            try ModelProvisionerRemoval.remove(repo, module: .stt)
        }

        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0.0, 1.0]) {
            continuation.yield($0)
        }

        do {
            try await recorders.downloadBundle(repo) { fraction in
                bar.emit(fraction, inSegment: 0)
            }
            try ModelInstallCoordinator.checkCancellation(module: .stt)
            try await recorders.downloadSilenceEmbedding(repo)
            try ModelInstallCoordinator.checkCancellation(module: .stt)
        } catch OfflinePin.RetryError.modelLoadBlocked {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-download-blocked-by-load",
                message: "a model load held FluidAudio offline mode; retry the Nemotron diarizer download")
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .stt)
        }

        let bundlePath = Self.bundleSubdirectory
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model", relativePath: bundlePath, kind: "mlmodelc"),
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model", relativePath: bundlePath + "/weights/weight.bin", kind: "bin"),
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model", relativePath: ModelNames.Nemotron3.silenceEmbeddingFile,
                kind: "bin"),
        ]
        try ModelInstallCoordinator.checkCancellation(module: .stt)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: model,
            vendorIdentifier: "\(Repo.nemotron3Diarization.rawValue)@\(ModelNames.Nemotron3.weightsVersion)",
            primaryRoot: rootDirectory,
            roots: [ModelInstallCoordinator.makeRoot(label: "model", url: repo)],
            files: files, module: .stt)

        // Written last, as the loader does: only a complete, receipted copy carries the marker, so
        // an interrupted install reads as not installed.
        do {
            try Data((ModelNames.Nemotron3.weightsVersion + "\n").utf8).write(
                to: repo.appending(path: ModelNames.Nemotron3.weightsVersionFile), options: .atomic)
        } catch {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-corrupt",
                message: "nemotron-diarizer: cannot write the weights marker",
                underlying: "\(error)")
        }

        bar.finish()
    }
}

extension NemotronDiarizerProvisioner {
    /// Loads the installed `fast128` model with FluidAudio's offline switch held, so a complete
    /// install makes no network call. Throws `EngineFailure(code: "meeting-diarizer-missing")`
    /// when the model is not installed.
    ///
    /// `Nemotron3Models` holds per-call input buffers and output backings, so two predictions must
    /// never run on one value at once: every `Nemotron3Diarizer` it backs is owned by one actor
    /// that serializes their calls.
    public static func loadModels(rootDirectory: URL) async throws -> Nemotron3Models {
        let installed = ModelInstallCoordinator.installedWithReceipt(
            family: familyID, model: preset, primaryRoot: rootDirectory,
            loaderSaysInstalled: loaderSaysInstalled(root: rootDirectory))
        guard installed else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "meeting-diarizer-missing",
                message: "the Nemotron diarizer (\(preset)) is not installed in \(rootDirectory.path)")
        }
        do {
            return try await OfflinePin.withPinned {
                try await Nemotron3Models.loadFromHuggingFace(
                    config: config, cacheDirectory: rootDirectory, computeUnits: .all)
            }
        } catch is CancellationError {
            throw ModelLoadErrorMapping.cancelled(
                module: .stt, engineName: "nemotron-diarizer", directory: rootDirectory)
        } catch {
            throw ModelLoadErrorMapping.loadFailure(
                module: .stt, engineName: "nemotron-diarizer", directory: rootDirectory, error: error)
        }
    }
}
