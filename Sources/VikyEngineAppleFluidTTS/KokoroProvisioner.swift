import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Installs Kokoro TTS models by wrapping FluidAudio's ``KokoroAneResourceDownloader``.
///
/// Three sequential vendor operations:
/// 1. `ensureModels` — the ANE bundle (hard).
/// 2. `ensureG2PAssets` — the English grapheme-to-phoneme cache in FluidAudio's
///    *shared* TTS cache (`directory: nil`, where ``KokoroModelCache/g2pDirectory`` reads).
/// 3. `ensureEnglishLexicon` — the (soft) Misaki lexicon, best-effort and
///    excluded from the receipt.
///
/// G2P is hard (English cannot be spoken without it); the lexicon is soft
/// (a quality booster only).
public struct KokoroProvisioner: ModelProvisioner {
    private static let acceptedModel = KokoroAneVariant.english.rawValue
    private static let requiredModelBytes: Int64 = 330_000_000

    public let family = ModuleID(rawValue: "kokoro")
    private let modelsDirectory: URL
    package let g2pDirectory: URL?
    private let recorders: KokoroRecorders

    /// Package-internal test seams injected via the package constructor.
    package struct KokoroRecorders: Sendable {
        package let ensureModels:
            @Sendable (
                KokoroAneVariant, URL, @escaping @Sendable (Double) -> Void
            ) async throws -> Void
        package let ensureG2P: @Sendable (URL?) async throws -> Void
        package let ensureLexicon: @Sendable (URL?) async -> Void

        package init(
            ensureModels:
                @escaping @Sendable (
                    KokoroAneVariant, URL, @escaping @Sendable (Double) -> Void
                ) async throws -> Void,
            ensureG2P: @escaping @Sendable (URL?) async throws -> Void,
            ensureLexicon: @escaping @Sendable (URL?) async -> Void
        ) {
            self.ensureModels = ensureModels
            self.ensureG2P = ensureG2P
            self.ensureLexicon = ensureLexicon
        }
    }

    /// Constructs a provisioner that installs Kokoro into the consumer's models root.
    public init(modelsDirectory: URL) {
        self.modelsDirectory = modelsDirectory
        self.g2pDirectory = KokoroModelCache.g2pDirectory
        self.recorders = KokoroRecorders(
            ensureModels: { variant, dir, emit in
                let cb: ProgressHandler? = { progress in emit(progress.fractionCompleted) }
                _ = try await KokoroAneResourceDownloader.ensureModels(
                    variant: variant, directory: dir, progressHandler: cb)
            },
            ensureG2P: { dir in
                try await KokoroAneResourceDownloader.ensureG2PAssets(
                    directory: dir, progressHandler: nil)
            },
            ensureLexicon: { dir in
                _ = await KokoroAneResourceDownloader.ensureEnglishLexicon(directory: dir)
            }
        )
    }

    /// Package-internal test constructor that injects recorder closures.
    package init(modelsDirectory: URL, g2pDirectory: URL, recorders: KokoroRecorders) {
        self.modelsDirectory = modelsDirectory
        self.g2pDirectory = g2pDirectory
        self.recorders = recorders
    }

    // MARK: - ModelProvisioner

    public func isInstalled(model: String) async -> Bool {
        guard model == Self.acceptedModel else { return false }
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: modelsDirectory,
            loaderSaysInstalled: KokoroModelCache.isInstalled(in: modelsDirectory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "model-unknown",
                message: "Kokoro accepts only '\(Self.acceptedModel)'; got \(model)")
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
                message: "Kokoro accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        await KokoroModelCache.shared.unload()
        let resolved = KokoroModelCache.resolvedModelDirectory(for: modelsDirectory)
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
                message: "Kokoro accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        try ModelInstallCoordinator.guardInFlight(family: family, model: model, module: .tts)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: model) }

        let required = Self.requiredModelBytes
        try ModelInstallCoordinator.preflight(requiredBytes: required, at: modelsDirectory, module: .tts)

        // Segment map: model 0→0.5, G2P 0.5→0.8, lexicon 0.8→1.0.
        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0.0, 0.5, 0.8, 1.0]) {
            continuation.yield($0)
        }

        do {
            try await OfflinePin.retryAfterLoad {
                try await self.recorders.ensureModels(
                    KokoroAneVariant.english, self.modelsDirectory
                ) { fraction in bar.emit(fraction, inSegment: 0) }
            }
            try ModelInstallCoordinator.checkCancellation(module: .tts)

            // G2P is in FluidAudio's shared cache (directory: nil).
            try await OfflinePin.retryAfterLoad {
                try await self.recorders.ensureG2P(nil)
            }
            try ModelInstallCoordinator.checkCancellation(module: .tts)

            // Lexicon is best-effort (soft); do not surface its failure.
            await recorders.ensureLexicon(nil)
            try ModelInstallCoordinator.checkCancellation(module: .tts)
        } catch OfflinePin.RetryError.modelLoadBlocked {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "model-download-blocked-by-load",
                message: "a model load held FluidAudio offline mode; retry the Kokoro download")
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .tts)
        }

        // Build the two-root receipt (model + G2P). Lexicon is never recorded.
        let modelRoot = ModelInstallCoordinator.makeRoot(label: "model", url: modelsDirectory)
        var roots = [modelRoot]
        let modelFolder = Repo.kokoroAne.folderName
        var files: [ModelInstallCoordinator.PreparedReceiptFile] =
            KokoroModelCache.requiredFiles.map { name in
                ModelInstallCoordinator.PreparedReceiptFile(
                    rootLabel: "model",
                    relativePath: "\(modelFolder)/\(name)",
                    kind: ModelInstallCoordinator.receiptKind(for: name))
            }

        if let g2pDir = g2pDirectory {
            let g2pRoot = ModelInstallCoordinator.makeRoot(label: "g2p", url: g2pDir)
            roots.append(g2pRoot)
            files.append(
                contentsOf: KokoroModelCache.requiredG2PFiles.map { name in
                    ModelInstallCoordinator.PreparedReceiptFile(
                        rootLabel: "g2p",
                        relativePath: name,
                        kind: ModelInstallCoordinator.receiptKind(for: name))
                })
        }

        try ModelInstallCoordinator.checkCancellation(module: .tts)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: model, vendorIdentifier: Repo.kokoroAne.rawValue,
            primaryRoot: modelsDirectory, roots: roots, files: files, module: .tts)

        bar.finish()
    }
}
