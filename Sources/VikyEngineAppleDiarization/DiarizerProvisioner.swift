import FluidAudio
import Foundation
import VikyEngineAppleFluidSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Installs FluidAudio's streaming pyannote diarizer models.
///
/// The provisioner receives the exact directory passed to `DiarizerModels.load(from:)`.
/// FluidAudio derives the parent download root from it and appends `Repo.diarizer.folderName`.
///
/// FluidAudio pins this repository to `Repo.diarizer.revision` and loads a cache only when its
/// revision marker names that revision, so a folder downloaded by an older release (no marker, or
/// another revision) is not installed: offline-pinned loads would throw `modelMissing` on it.
public struct DiarizerProvisioner: ModelProvisioner {
    private static let acceptedModel = "pyannote"

    /// FluidAudio's revision marker file name. The constant is `private` upstream
    /// (`ModelCache.revisionMarkerName`, `Sources/FluidAudio/Shared/Download/ModelCache.swift:13`
    /// at v0.17.2), so it is restated here.
    static let revisionMarkerName = ".fluidaudio-revision"

    /// Measured after the download on 2026-08-26:
    /// `$ du -sk "$HOME/Library/Application Support/com.mikeben.vikyvoice/Models/fluidaudio/Models/speaker-diarization"`
    /// `13696 ~/Library/Application Support/com.mikeben.vikyvoice/Models/fluidaudio/Models/speaker-diarization`
    /// `13696 KiB × 1024 bytes/KiB = 14,024,704 bytes`.
    private static let requiredModelBytes: Int64 = 14_024_704

    public let family = ModuleID(rawValue: "diarizer")
    private let modelsDirectory: URL
    private let recorders: DiarizerRecorders

    /// Package-internal recorder closure that calls the real vendor in production.
    package struct DiarizerRecorders: Sendable {
        let download:
            @Sendable (
                URL, @escaping @Sendable (Double) -> Void
            ) async throws -> Void

        package init(
            download:
                @escaping @Sendable (
                    URL, @escaping @Sendable (Double) -> Void
                ) async throws -> Void
        ) {
            self.download = download
        }
    }

    /// Constructs a provisioner for the exact diarizer directory FluidAudio reads.
    public init(modelsDirectory: URL) {
        self.modelsDirectory = modelsDirectory
        self.recorders = DiarizerRecorders(
            download: { to, emit in
                let cb: ProgressHandler? = { progress in
                    emit(progress.fractionCompleted)
                }
                _ = try await OfflinePin.retryAfterLoad {
                    try await DiarizerModels.download(
                        to: to, configuration: nil, progressHandler: cb)
                }
            }
        )
    }

    /// Package-internal test constructor that injects recorder closures.
    package init(
        modelsDirectory: URL,
        recorders: DiarizerRecorders
    ) {
        self.modelsDirectory = modelsDirectory
        self.recorders = recorders
    }

    // MARK: - ModelProvisioner

    public func isInstalled(model: String) async -> Bool {
        guard model == Self.acceptedModel else { return false }
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: modelsDirectory,
            loaderSaysInstalled: Self.loaderSaysInstalled(in: modelsDirectory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Diarizer accepts only '\(Self.acceptedModel)'; got \(model)")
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
                message: "Diarizer accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        try ModelProvisionerRemoval.remove(modelsDirectory, module: .stt)
        ModelInstallCoordinator.removeReceipt(
            family: family, model: model, primaryRoot: modelsDirectory)
    }

    // MARK: - Private helpers

    private static func loaderSaysInstalled(in directory: URL) -> Bool {
        let filesExist = ModelNames.Diarizer.requiredModels.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
        return filesExist && revisionMatches(in: directory)
    }

    private static func revisionMatches(in directory: URL) -> Bool {
        let marker = directory.appending(path: revisionMarkerName)
        guard let data = try? Data(contentsOf: marker),
            let stored = String(data: data, encoding: .utf8)
        else { return false }
        return stored.trimmingCharacters(in: .whitespacesAndNewlines) == Repo.diarizer.revision
    }

    private func performInstall(
        model: String,
        continuation: AsyncThrowingStream<ModelInstallProgress, Error>.Continuation
    ) async throws {
        guard model == Self.acceptedModel else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Diarizer accepts only '\(Self.acceptedModel)'; got \(model)")
        }
        try ModelInstallCoordinator.guardInFlight(family: family, model: model, module: .stt)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: model) }

        try ModelInstallCoordinator.preflight(
            requiredBytes: Self.requiredModelBytes, at: modelsDirectory, module: .stt)

        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0.0, 1.0]) {
            continuation.yield($0)
        }

        do {
            try await recorders.download(modelsDirectory) { fraction in
                bar.emit(fraction, inSegment: 0)
            }
            try ModelInstallCoordinator.checkCancellation(module: .stt)
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .stt)
        }

        let root = ModelInstallCoordinator.makeRoot(label: "model", url: modelsDirectory)
        let files = ModelNames.Diarizer.requiredModels.map { name in
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model", relativePath: name,
                kind: ModelInstallCoordinator.receiptKind(for: name))
        }

        try ModelInstallCoordinator.checkCancellation(module: .stt)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: model, vendorIdentifier: "\(Repo.diarizer.rawValue)@\(Repo.diarizer.revision)",
            primaryRoot: modelsDirectory, roots: [root], files: files, module: .stt)

        bar.finish()
    }
}
