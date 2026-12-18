import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Installs Supertonic-3 TTS models by wrapping FluidAudio's
/// ``Supertonic3ResourceDownloader``.
///
/// Two phases: `ensureModels` with the ANE int4 build (hard — the default
/// `veVariant` fetches the wrong dynamic FP16 estimator), then all ten built-in
/// voice styles (hard — the engine throws `supertonic-voice-style-missing`
/// rather than fetching lazily).
public struct Supertonic3Provisioner: ModelProvisioner {
    private static let acceptedModel = "ane-\(Supertonic3Quantization.int4.rawValue)"
    private static let requiredModelBytes: Int64 = 238_000_000

    public let family = ModuleID(rawValue: "supertonic3")
    private let modelsDirectory: URL
    private let recorders: Supertonic3Recorders

    /// Package-internal test seams injected via the package constructor.
    package struct Supertonic3Recorders: Sendable {
        package let ensureModels:
            @Sendable (
                URL, String, @escaping @Sendable (Double) -> Void
            ) async throws -> Void
        package let downloadStyle: @Sendable (Supertonic3Voice, URL) async throws -> Void

        package init(
            ensureModels:
                @escaping @Sendable (
                    URL, String, @escaping @Sendable (Double) -> Void
                ) async throws -> Void,
            downloadStyle: @escaping @Sendable (Supertonic3Voice, URL) async throws -> Void
        ) {
            self.ensureModels = ensureModels
            self.downloadStyle = downloadStyle
        }
    }

    /// Constructs a provisioner that installs Supertonic-3 into the
    /// consumer's models root.
    public init(modelsDirectory: URL) {
        self.modelsDirectory = modelsDirectory
        self.recorders = Supertonic3Recorders(
            ensureModels: { dir, veVariant, emit in
                let cb: ProgressHandler? = { progress in emit(progress.fractionCompleted) }
                _ = try await Supertonic3ResourceDownloader.ensureModels(
                    directory: dir, veVariant: veVariant, progressHandler: cb)
            },
            downloadStyle: { voice, dir in
                _ = try await Supertonic3ResourceDownloader.downloadVoiceStyle(
                    voice, directory: dir)
            }
        )
    }

    /// Package-internal test constructor that injects recorder closures.
    package init(modelsDirectory: URL, recorders: Supertonic3Recorders) {
        self.modelsDirectory = modelsDirectory
        self.recorders = recorders
    }

    // MARK: - ModelProvisioner

    public func isInstalled(model: String) async -> Bool {
        guard model == Self.acceptedModel else { return false }
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: modelsDirectory,
            loaderSaysInstalled: Supertonic3ModelCache.isInstalled(in: modelsDirectory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "model-unknown",
                message: "Supertonic-3 accepts only '\(Self.acceptedModel)'; got \(model)")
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
                message: "Supertonic-3 accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        await Supertonic3ModelCache.shared.unload()
        let resolved = Supertonic3ModelCache.resolvedModelDirectory(for: modelsDirectory)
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
                message: "Supertonic-3 accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        try ModelInstallCoordinator.guardInFlight(family: family, model: model, module: .tts)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: model) }

        let required = Self.requiredModelBytes
        try ModelInstallCoordinator.preflight(requiredBytes: required, at: modelsDirectory, module: .tts)

        // Segment map: model 0→0.9, ten styles 0.9→1.0.
        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0.0, 0.9, 1.0]) {
            continuation.yield($0)
        }

        let voices: [Supertonic3Voice] = Supertonic3Voice.allCases
        do {
            try await OfflinePin.retryAfterLoad {
                try await self.recorders.ensureModels(
                    self.modelsDirectory, Self.acceptedModel
                ) { fraction in bar.emit(fraction, inSegment: 0) }
            }
            try ModelInstallCoordinator.checkCancellation(module: .tts)

            for (index, voice) in voices.enumerated() {
                try await OfflinePin.retryAfterLoad {
                    try await self.recorders.downloadStyle(voice, self.modelsDirectory)
                }
                try ModelInstallCoordinator.checkCancellation(module: .tts)
                bar.emit(Double(index + 1) / Double(voices.count), inSegment: 1)
            }
        } catch OfflinePin.RetryError.modelLoadBlocked {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "model-download-blocked-by-load",
                message: "a model load held FluidAudio offline mode; retry the Supertonic-3 download")
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .tts)
        }

        let root = ModelInstallCoordinator.makeRoot(label: "model", url: modelsDirectory)
        let modelFolder = Repo.supertonic3.folderName
        var files: [ModelInstallCoordinator.PreparedReceiptFile] =
            Supertonic3ModelCache.requiredFiles.map { name in
                ModelInstallCoordinator.PreparedReceiptFile(
                    rootLabel: "model",
                    relativePath: "\(modelFolder)/\(name)",
                    kind: ModelInstallCoordinator.receiptKind(for: name))
            }
        // All ten voice styles are hard dependencies.
        files.append(
            contentsOf: voices.map { voice in
                ModelInstallCoordinator.PreparedReceiptFile(
                    rootLabel: "model",
                    relativePath: "\(modelFolder)/\(voice.fileName)",
                    kind: "json")
            })

        try ModelInstallCoordinator.checkCancellation(module: .tts)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: model, vendorIdentifier: Repo.supertonic3.rawValue,
            primaryRoot: modelsDirectory, roots: [root], files: files, module: .tts)

        bar.finish()
    }
}
