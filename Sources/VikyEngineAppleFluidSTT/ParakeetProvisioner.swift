import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Installs Parakeet STT models by wrapping FluidAudio's ``AsrModels`` downloader.
///
/// `install` calls ``AsrModels/download(to:force:version:encoderPrecision:progressHandler:)``
/// targeting the resolved model directory (the loader's actual read path).
/// The receipt records every required file across a single root (`modelsDirectory`).
public struct ParakeetProvisioner: ModelProvisioner {
    private static let acceptedModel = "v3"
    private static let requiredModelBytes: Int64 = 483_256_769

    public let family = ModuleID(rawValue: "parakeet")
    private let modelsDirectory: URL
    private let recorders: ParakeetRecorders

    /// Package-internal recorder closure that calls the real vendor (production).
    package struct ParakeetRecorders: Sendable {
        let download:
            @Sendable (
                URL, ParakeetEncoderPrecision, @escaping @Sendable (Double) -> Void
            ) async throws -> URL

        package init(
            download:
                @escaping @Sendable (
                    URL, ParakeetEncoderPrecision, @escaping @Sendable (Double) -> Void
                ) async throws -> URL
        ) {
            self.download = download
        }
    }

    /// Constructs a provisioner that installs Parakeet models into the
    /// consumer's models root.
    public init(modelsDirectory: URL) {
        self.modelsDirectory = modelsDirectory
        self.recorders = ParakeetRecorders(
            download: { to, precision, emit in
                let cb: ProgressHandler? = { progress in
                    emit(progress.fractionCompleted)
                }
                return try await AsrModels.download(
                    to: to, force: false, version: .v3,
                    encoderPrecision: precision, progressHandler: cb)
            }
        )
    }

    /// Package-internal test constructor that injects recorder closures.
    package init(
        modelsDirectory: URL,
        recorders: ParakeetRecorders
    ) {
        self.modelsDirectory = modelsDirectory
        self.recorders = recorders
    }

    // MARK: - ModelProvisioner

    public func isInstalled(model: String) async -> Bool {
        guard model == Self.acceptedModel else { return false }
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: modelsDirectory,
            loaderSaysInstalled: ParakeetModelCache.isInstalled(in: modelsDirectory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Parakeet accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        return Self.requiredModelBytes
    }

    public func install(model: String) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        ModelInstallCoordinator.installStream { continuation in
            try await self.performInstall(model: model, continuation: continuation)
        }
    }

    public func remove(model: String) async throws(EngineFailure) {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Parakeet accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        let target = ParakeetModelCache.resolvedModelDirectory(for: modelsDirectory)
        let removal = try STTModelAccess.beginRemoval(in: target)
        defer { removal.finish() }
        await ParakeetModelCache.shared.unload()
        try ModelProvisionerRemoval.remove(target, module: .stt)
        ModelInstallCoordinator.removeReceipt(
            family: family, model: model, primaryRoot: modelsDirectory)
    }

    // MARK: - Private helpers

    private func performInstall(
        model: String,
        continuation: AsyncThrowingStream<ModelInstallProgress, Error>.Continuation
    ) async throws {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Parakeet accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        let install = try STTModelAccess.beginOperation(
            in: ParakeetModelCache.resolvedModelDirectory(for: modelsDirectory))
        defer { install.finish() }
        try ModelInstallCoordinator.guardInFlight(family: family, model: model, module: .stt)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: model) }

        let required = Self.requiredModelBytes
        try ModelInstallCoordinator.preflight(requiredBytes: required, at: modelsDirectory, module: .stt)

        let target = ParakeetModelCache.resolvedModelDirectory(for: modelsDirectory)
        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0.0, 1.0]) {
            continuation.yield($0)
        }

        do {
            let returned = try await OfflinePin.retryAfterLoad {
                try await self.recorders.download(target, .int8) { fraction in
                    bar.emit(fraction, inSegment: 0)
                }
            }
            try ModelInstallCoordinator.checkCancellation(module: .stt)
            guard returned.standardizedFileURL == target.standardizedFileURL else {
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "model-download-failed",
                    message: "Parakeet returned \(returned.path), expected \(target.path)")
            }
        } catch OfflinePin.RetryError.modelLoadBlocked {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-download-blocked-by-load",
                message: "a model load held FluidAudio offline mode; retry the Parakeet download")
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .stt)
        }

        // Parakeet's loader drops the last path component of `modelsDirectory`
        // and re-appends the repo folder, so files land at the *resolved*
        // directory (ParakeetModelCache.resolvedModelDirectory(for:)) — not at
        // `modelsDirectory/<folderName>`. Root the receipt there so it matches
        // both the download target and `isInstalled(in:)`.
        let resolved = ParakeetModelCache.resolvedModelDirectory(for: modelsDirectory)
        let root = ModelInstallCoordinator.makeRoot(label: "model", url: resolved)
        let requiredFiles = ModelNames.ASR.requiredModelsV3(precision: .int8)
            .union([ModelNames.ASR.vocabulary(for: .parakeetV3)])
        let files = requiredFiles.map { name in
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model",
                relativePath: name,
                kind: ModelInstallCoordinator.receiptKind(for: name))
        }

        try ModelInstallCoordinator.checkCancellation(module: .stt)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: model, vendorIdentifier: Repo.parakeetV3.rawValue,
            primaryRoot: modelsDirectory, roots: [root], files: files, module: .stt)

        bar.finish()
    }
}
