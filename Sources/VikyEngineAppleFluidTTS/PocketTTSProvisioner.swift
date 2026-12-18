import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Installs PocketTTS models by wrapping FluidAudio's
/// ``PocketTtsResourceDownloader``.
///
/// `ensureModels(language: .english, directory: <parent of Models>)` takes the
/// root *above* `Models` and appends `Models/pocket-tts/<language>` itself —
/// matching ``PocketTTSModelCache/resolvedModelDirectory(for:)`` exactly.
public struct PocketTTSProvisioner: ModelProvisioner {
    private static let acceptedModel = PocketTtsLanguage.english.rawValue
    private static let requiredModelBytes: Int64 = 983_974_733

    public let family = ModuleID(rawValue: "pockettts")
    private let modelsDirectory: URL
    private let recorders: PocketTTSRecorders

    /// Package-internal test seams injected via the package constructor.
    package struct PocketTTSRecorders: Sendable {
        package let ensureModels:
            @Sendable (
                PocketTtsLanguage, URL, @escaping @Sendable (Double) -> Void
            ) async throws -> URL

        package init(
            ensureModels:
                @escaping @Sendable (
                    PocketTtsLanguage, URL, @escaping @Sendable (Double) -> Void
                ) async throws -> URL
        ) {
            self.ensureModels = ensureModels
        }
    }

    /// Constructs a provisioner that installs PocketTTS into the consumer's models root.
    public init(modelsDirectory: URL) {
        self.modelsDirectory = modelsDirectory
        self.recorders = PocketTTSRecorders(
            ensureModels: { language, dir, emit in
                let cb: ProgressHandler? = { progress in emit(progress.fractionCompleted) }
                return try await PocketTtsResourceDownloader.ensureModels(
                    language: language, directory: dir, progressHandler: cb)
            }
        )
    }

    /// Package-internal test constructor that injects recorder closures.
    package init(modelsDirectory: URL, recorders: PocketTTSRecorders) {
        self.modelsDirectory = modelsDirectory
        self.recorders = recorders
    }

    // MARK: - ModelProvisioner

    public func isInstalled(model: String) async -> Bool {
        guard model == Self.acceptedModel else { return false }
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: modelsDirectory,
            loaderSaysInstalled: PocketTTSModelCache.isInstalled(in: modelsDirectory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "model-unknown",
                message: "PocketTTS accepts only '\(Self.acceptedModel)'; got \(model)")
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
                module: .tts, kind: .recoverable, code: "model-unknown",
                message: "PocketTTS accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        await PocketTTSModelCache.shared.unload()
        let resolved = PocketTTSModelCache.resolvedModelDirectory(for: modelsDirectory)
        try ModelProvisionerRemoval.remove(resolved, module: .tts)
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
                module: .tts, kind: .recoverable, code: "model-unknown",
                message: "PocketTTS accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        try ModelInstallCoordinator.guardInFlight(family: family, model: model, module: .tts)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: model) }

        let required = Self.requiredModelBytes
        try ModelInstallCoordinator.preflight(requiredBytes: required, at: modelsDirectory, module: .tts)

        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0.0, 1.0]) {
            continuation.yield($0)
        }

        let expected = PocketTTSModelCache.resolvedModelDirectory(for: modelsDirectory)
        let returned: URL
        do {
            returned = try await OfflinePin.retryAfterLoad {
                try await self.recorders.ensureModels(
                    PocketTtsLanguage.english, self.modelsDirectory
                ) { fraction in bar.emit(fraction, inSegment: 0) }
            }
            try ModelInstallCoordinator.checkCancellation(module: .tts)
            guard returned.standardizedFileURL == expected.standardizedFileURL else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "model-download-failed",
                    message: "PocketTTS returned \(returned.path), expected \(expected.path)")
            }
        } catch OfflinePin.RetryError.modelLoadBlocked {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "model-download-blocked-by-load",
                message: "a model load held FluidAudio offline mode; retry the PocketTTS download")
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .tts)
        }

        let root = ModelInstallCoordinator.makeRoot(label: "model", url: modelsDirectory)
        let langDir = PocketTtsLanguage.english.repoSubdirectory
        let modelFolder =
            PocketTtsConstants.defaultModelsSubdirectory
            + "/" + Repo.pocketTts.folderName + "/" + langDir
        let files = PocketTTSModelCache.requiredFiles.map { name in
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model",
                relativePath: "\(modelFolder)/\(name)",
                kind: ModelInstallCoordinator.receiptKind(for: name))
        }

        try ModelInstallCoordinator.checkCancellation(module: .tts)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: model, vendorIdentifier: Repo.pocketTts.rawValue,
            primaryRoot: modelsDirectory, roots: [root], files: files, module: .tts)

        bar.finish()
    }
}
