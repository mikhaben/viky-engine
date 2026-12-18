import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Installs Cohere Transcribe STT models by wrapping FluidAudio's
/// ``ModelHub`` subdirectory overload (two calls: the quantized bundle
/// plus the vocabulary at repo root).
///
/// The two calls mirror the app's `downloadCohere` exactly:
/// call 1 prunes `.mlpackage` and the legacy v1 decoder; call 2 fetches
/// `vocab.json` from the repo root. The receipt records all three required
/// files (two `.mlmodelc` + `vocab.json`) across a single root.
public struct CohereProvisioner: ModelProvisioner {
    private static let acceptedModel = "q8"
    private static let requiredModelBytes: Int64 = 2_189_426_884

    public let family = ModuleID(rawValue: "cohere-stt")
    private let modelsDirectory: URL
    private let recorders: CohereRecorders

    /// Package-internal recorder closures that call the real vendors (production).
    package struct CohereRecorders: Sendable {
        let downloadQ8: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> Void
        let downloadVocab: @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> Void

        package init(
            downloadQ8: @escaping @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> Void,
            downloadVocab: @escaping @Sendable (URL, @escaping @Sendable (Double) -> Void) async throws -> Void
        ) {
            self.downloadQ8 = downloadQ8
            self.downloadVocab = downloadVocab
        }
    }

    /// Constructs a provisioner that installs Cohere models into the
    /// consumer's models root.
    public init(modelsDirectory: URL) {
        self.modelsDirectory = modelsDirectory
        let q8Dir =
            Repo.cohereTranscribeCoreml.folderName
            .components(separatedBy: "/").last ?? ""
        self.recorders = CohereRecorders(
            downloadQ8: { to, emit in
                let cb: ProgressHandler? = { progress in
                    emit(progress.fractionCompleted)
                }
                try await ModelHub.download(
                    .cohereTranscribeCoreml, subdirectory: q8Dir, to: to,
                    progressHandler: cb, shouldSkip: Self.cohereDownloadSkips)
            },
            downloadVocab: { to, emit in
                let cb: ProgressHandler? = { progress in
                    emit(progress.fractionCompleted)
                }
                try await ModelHub.download(
                    .cohereTranscribeCoreml, subdirectory: "", to: to,
                    progressHandler: cb, shouldSkip: { $0 != ModelNames.CohereTranscribe.vocab })
            }
        )
    }

    /// Package-internal test constructor that injects recorder closures.
    package init(
        modelsDirectory: URL,
        recorders: CohereRecorders
    ) {
        self.modelsDirectory = modelsDirectory
        self.recorders = recorders
    }

    // MARK: - ModelProvisioner

    public func isInstalled(model: String) async -> Bool {
        guard model == Self.acceptedModel else { return false }
        let modelDirectory = modelsDirectory.appending(path: Repo.cohereTranscribeCoreml.folderName)
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: modelsDirectory,
            loaderSaysInstalled: CohereModelCache.isInstalled(in: modelDirectory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Cohere accepts only '\(Self.acceptedModel)'; got \(model)")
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
                message: "Cohere accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        let modelDirectory = modelsDirectory.appending(path: Repo.cohereTranscribeCoreml.folderName)
        let removal = try STTModelAccess.beginRemoval(in: modelDirectory)
        defer { removal.finish() }
        await CohereModelCache.shared.unload()
        try ModelProvisionerRemoval.remove(modelDirectory, module: .stt)
        ModelInstallCoordinator.removeReceipt(
            family: family, model: model, primaryRoot: modelsDirectory)
    }

    // MARK: - Private helpers

    /// Prunes `.mlpackage` and the legacy v1 decoder (superseded by v2).
    private static let cohereDownloadSkips: @Sendable (String) -> Bool = { path in
        path.contains(".mlpackage")
            || path.contains("/\(ModelNames.CohereTranscribe.decoderCacheExternal).mlmodelc")
    }

    private func performInstall(
        model: String,
        continuation: AsyncThrowingStream<ModelInstallProgress, Error>.Continuation
    ) async throws {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Cohere accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        let install = try STTModelAccess.beginOperation(
            in: modelsDirectory.appending(path: Repo.cohereTranscribeCoreml.folderName))
        defer { install.finish() }
        try ModelInstallCoordinator.guardInFlight(family: family, model: model, module: .stt)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: model) }

        let required = Self.requiredModelBytes
        try ModelInstallCoordinator.preflight(requiredBytes: required, at: modelsDirectory, module: .stt)

        let modelDirectory = modelsDirectory.appending(
            path: Repo.cohereTranscribeCoreml.folderName)
        let to1 = modelDirectory.deletingLastPathComponent()

        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0.0, 0.5, 1.0]) {
            continuation.yield($0)
        }

        do {
            try await recorders.downloadQ8(to1) { fraction in
                bar.emit(fraction, inSegment: 0)
            }
            try ModelInstallCoordinator.checkCancellation(module: .stt)
            try await recorders.downloadVocab(modelDirectory) { fraction in
                bar.emit(fraction, inSegment: 1)
            }
            try ModelInstallCoordinator.checkCancellation(module: .stt)
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .stt)
        }

        let root = ModelInstallCoordinator.makeRoot(label: "model", url: modelsDirectory)
        let requiredFiles = ModelNames.CohereTranscribe.requiredModels
        let files = requiredFiles.map { name in
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model",
                relativePath: Repo.cohereTranscribeCoreml.folderName + "/" + name,
                kind: ModelInstallCoordinator.receiptKind(for: name))
        }

        try ModelInstallCoordinator.checkCancellation(module: .stt)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: model, vendorIdentifier: Repo.cohereTranscribeCoreml.rawValue,
            primaryRoot: modelsDirectory, roots: [root], files: files, module: .stt)

        bar.finish()
    }
}
