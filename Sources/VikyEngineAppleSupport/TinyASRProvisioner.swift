import CryptoKit
import Foundation
import VikyEngineCore

public struct TinyASRProvisioner: ModelProvisioner {
    public let family = ModuleID(rawValue: "tinyasr")
    private let packs: [TinyASRPack]
    private let repository: String
    private let revision: String
    private let root: URL
    private let evict: @Sendable (URL) async -> Void
    private let transfer: GGUFModelProvisioner.Transfer
    private let link: Link

    package typealias Link = @Sendable (_ source: URL, _ destination: URL) throws -> Void

    package init(
        packs: [TinyASRPack], repository: String, revision: String, root: URL,
        evict: @escaping @Sendable (URL) async -> Void = { _ in },
        link: Link? = nil, transfer: @escaping GGUFModelProvisioner.Transfer
    ) {
        self.packs = packs
        self.repository = repository
        self.revision = revision
        self.root = root.standardizedFileURL
        self.evict = evict
        self.link = link ?? Self.hardLink
        self.transfer = transfer
    }

    public func directory(for pack: TinyASRPack) -> URL {
        root.appendingPathComponent(pack.id, isDirectory: true)
    }

    public func isInstalled(model: String) async -> Bool {
        guard let pack = try? pack(for: model) else { return false }
        let directory = directory(for: pack)
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: model, primaryRoot: directory, loaderSaysInstalled: pack.isPresent(in: directory))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        try pack(for: model).downloadBytes
    }

    public func install(model: String) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        ModelInstallCoordinator.installStream { output in
            let pack = try pack(for: model)
            let directory = directory(for: pack)
            let key = directory.path
            try ModelInstallCoordinator.guardInFlight(family: family, model: key, module: .stt)
            defer { ModelInstallCoordinator.releaseInFlight(family: family, model: key) }
            let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0, 0.95]) { output.yield($0) }
            if await isInstalled(model: model) {
                bar.finish()
                return
            }
            let staging = root.appendingPathComponent(".staging").appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: staging) }
            do {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try ModelInstallCoordinator.preflight(requiredBytes: pack.downloadBytes, at: directory, module: .stt)
                var received: Int64 = 0
                for artifact in pack.artifacts {
                    try ModelInstallCoordinator.checkCancellation(module: .stt)
                    let destination = staging.appendingPathComponent(artifact.fileName)
                    if pack.common.contains(artifact),
                        try await reuse(artifact, from: packs.filter { $0.id != pack.id }, in: staging)
                    {
                        received += artifact.bytes
                        bar.emit(Double(received) / Double(pack.downloadBytes), inSegment: 0)
                        continue
                    }
                    let prior = received
                    try await transfer(source(of: artifact), destination) { count in
                        let total = prior + min(max(0, count), artifact.bytes)
                        bar.emit(Double(total) / Double(pack.downloadBytes), inSegment: 0)
                    }
                    try ModelInstallCoordinator.checkCancellation(module: .stt)
                    try verify(artifact, in: staging)
                    received += artifact.bytes
                }
                let removal = try STTModelAccess.beginRemoval(in: directory)
                defer { removal.finish() }
                await evict(directory)
                try ModelInstallCoordinator.checkCancellation(module: .stt)
                try ModelProvisionerRemoval.remove(directory, module: .stt)
                try FileManager.default.moveItem(at: staging, to: directory)
                do {
                    try ModelInstallCoordinator.writeReceipt(
                        family: family, model: model, vendorIdentifier: revision, primaryRoot: directory,
                        roots: [ModelInstallCoordinator.makeRoot(label: "pack", url: directory)],
                        files: pack.artifacts.map { .init(rootLabel: "pack", relativePath: $0.fileName, kind: "bin") },
                        module: .stt)
                } catch {
                    try ModelProvisionerRemoval.remove(directory, module: .stt)
                    throw error
                }
                bar.finish()
            } catch {
                throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .stt)
            }
        }
    }

    public func remove(model: String) async throws(EngineFailure) {
        let directory = directory(for: try pack(for: model))
        let key = directory.path
        try ModelInstallCoordinator.guardInFlight(family: family, model: key, module: .stt)
        defer { ModelInstallCoordinator.releaseInFlight(family: family, model: key) }
        let removal = try STTModelAccess.beginRemoval(in: directory)
        defer { removal.finish() }
        await evict(directory)
        try ModelProvisionerRemoval.remove(directory, module: .stt)
        ModelInstallCoordinator.removeReceipt(family: family, model: model, primaryRoot: directory)
    }

    private func pack(for model: String) throws(EngineFailure) -> TinyASRPack {
        guard let pack = packs.first(where: { $0.id == model }) else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "\(model) is not in the TinyASR pack catalog")
        }
        return pack
    }

    private func source(of artifact: TinyASRPack.Artifact) -> URL {
        guard let base = URL(string: "https://huggingface.co") else {
            preconditionFailure("Hugging Face model host URL must be valid")
        }
        return
            base
            .appendingPathComponent(repository)
            .appendingPathComponent("resolve")
            .appendingPathComponent(revision)
            .appendingPathComponent("models")
            .appendingPathComponent(artifact.fileName)
    }

    private func reuse(
        _ artifact: TinyASRPack.Artifact, from siblings: [TinyASRPack], in staging: URL
    ) async throws -> Bool {
        let destination = staging.appendingPathComponent(artifact.fileName)
        for sibling in siblings where sibling.common.contains(artifact) {
            guard await isInstalled(model: sibling.id) else { continue }
            try ModelInstallCoordinator.checkCancellation(module: .stt)
            let source = directory(for: sibling).appendingPathComponent(artifact.fileName)
            do {
                try linkOrCopy(source, to: destination)
                try verify(artifact, in: staging)
                return true
            } catch {
                try ModelProvisionerRemoval.remove(destination, module: .stt)
            }
        }
        return false
    }

    private func linkOrCopy(_ source: URL, to destination: URL) throws {
        do {
            try link(source, destination)
        } catch let error as POSIXError where [.ENOTSUP, .EMLINK].contains(error.code) {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    private static let hardLink: Link = { source, destination in
        guard Darwin.link(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func verify(_ artifact: TinyASRPack.Artifact, in directory: URL) throws {
        let file = directory.appendingPathComponent(artifact.fileName)
        guard artifact.isPresent(in: directory) else {
            let actual = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-corrupt",
                message: "\(artifact.fileName) is \(actual) bytes and must be a regular file of \(artifact.bytes) bytes"
            )
        }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == artifact.sha256 else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-corrupt",
                message: "\(artifact.fileName) did not match the published SHA-256")
        }
    }
}
