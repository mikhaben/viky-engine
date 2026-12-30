import Foundation
import VikyEngineAppleSupport
import VikyEngineCore

public struct CohereNanoProvisioner: ModelProvisioner {
    public static let downloadBytes: Int64 = CohereNanoArtifacts.files.reduce(0) { $0 + $1.bytes }

    public static var isSupported: Bool {
        #if os(macOS) && arch(arm64)
            if #available(macOS 26, *) { return true }
        #endif
        return false
    }

    public let family = CohereNanoArtifacts.family
    private let modelsDirectory: URL
    private let transfer: GGUFModelProvisioner.Transfer

    public init(modelsDirectory: URL) {
        self.init(modelsDirectory: modelsDirectory, transfer: GGUFModelProvisioner.urlSessionTransfer)
    }

    init(modelsDirectory: URL, transfer: @escaping GGUFModelProvisioner.Transfer) {
        self.modelsDirectory = modelsDirectory.standardizedFileURL
        self.transfer = transfer
    }

    public func isInstalled(model: String) async -> Bool {
        guard model == CohereNanoArtifacts.model else { return false }
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: modelsDirectory,
            loaderSaysInstalled: CohereNanoModelCache.isInstalled(in: modelsDirectory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        try checkModel(model)
        return Self.downloadBytes
    }

    public func install(model: String) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        ModelInstallCoordinator.installStream { continuation in
            try await performInstall(model: model) { continuation.yield($0) }
        }
    }

    public func remove(model: String) async throws(EngineFailure) {
        try checkModel(model)
        let removal = try STTModelAccess.beginRemoval(in: modelsDirectory)
        defer { removal.finish() }
        await CohereNanoModelCache.shared.unload(modelDirectory: modelsDirectory)
        try ModelProvisionerRemoval.remove(modelsDirectory, module: .stt)
        ModelInstallCoordinator.removeReceipt(family: family, model: model, primaryRoot: modelsDirectory)
    }

    static func checkSupported() throws(EngineFailure) {
        guard isSupported else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "cohere-nano-unsupported-platform",
                message: "Cohere Transcribe 2 Nano requires Apple Silicon and macOS 26 or later")
        }
    }

    private func checkModel(_ model: String) throws(EngineFailure) {
        guard model == CohereNanoArtifacts.model else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "Cohere Nano accepts only '\(CohereNanoArtifacts.model)', got \(model)")
        }
    }

    private func performInstall(
        model: String, emit: @escaping @Sendable (ModelInstallProgress) -> Void
    ) async throws(EngineFailure) {
        try checkModel(model)
        try Self.checkSupported()
        try ModelInstallCoordinator.guardInFlight(family: family, model: model, module: .stt)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: model) }
        let install = try STTModelAccess.beginOperation(in: modelsDirectory)
        defer { install.finish() }

        let staging = modelsDirectory.deletingLastPathComponent().appendingPathComponent(".cohere-nano-\(UUID())")
        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0, 0.9], emit: emit)
        let fileManager = FileManager.default
        defer { try? fileManager.removeItem(at: staging) }
        do {
            try ModelInstallCoordinator.checkCancellation(module: .stt)
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            try ModelInstallCoordinator.preflight(requiredBytes: Self.downloadBytes, at: modelsDirectory, module: .stt)
            var received: Int64 = 0
            for file in CohereNanoArtifacts.files {
                let offset = received
                let destination = staging.appendingPathComponent(file.name)
                try await transfer(try file.sourceURL(), destination) { count in
                    let fraction = Double(offset + min(max(0, count), file.bytes)) / Double(Self.downloadBytes)
                    bar.emit(fraction, inSegment: 0)
                }
                try ModelInstallCoordinator.checkCancellation(module: .stt)
                try file.verify(in: staging)
                received += file.bytes
                bar.emit(Double(received) / Double(Self.downloadBytes), inSegment: 0)
            }
            try ModelInstallCoordinator.checkCancellation(module: .stt)
            install.finish()
            let publication = try STTModelAccess.beginRemoval(in: modelsDirectory)
            defer { publication.finish() }
            await CohereNanoModelCache.shared.unload(modelDirectory: modelsDirectory)
            try ModelInstallCoordinator.checkCancellation(module: .stt)
            if (try? fileManager.attributesOfItem(atPath: modelsDirectory.path)) != nil {
                _ = try fileManager.replaceItemAt(modelsDirectory, withItemAt: staging)
            } else {
                try fileManager.moveItem(at: staging, to: modelsDirectory)
            }
            try ModelInstallCoordinator.writeReceipt(
                family: family, model: model, vendorIdentifier: CohereNanoArtifacts.vendorIdentifier,
                primaryRoot: modelsDirectory,
                roots: [ModelInstallCoordinator.makeRoot(label: "model", url: modelsDirectory)],
                files: CohereNanoArtifacts.files.map {
                    .init(
                        rootLabel: "model", relativePath: $0.name,
                        kind: ModelInstallCoordinator.receiptKind(for: $0.name))
                },
                module: .stt)
        } catch let failure as EngineFailure where failure.module != .stt {
            throw EngineFailure(
                module: .stt, kind: failure.kind, code: failure.code, message: failure.message,
                underlying: failure.underlying)
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .stt)
        }
        bar.finish()
    }
}
