import CryptoKit
import Foundation
import Synchronization
import VikyEngineCore

public struct GGUFModelArtifact: Sendable, Hashable {
    public let id: String
    public let sourceURL: URL
    public let fileName: String
    public let byteCount: Int64
    public let sha256: String

    public init(id: String, sourceURL: URL, fileName: String, byteCount: Int64, sha256: String) {
        self.id = id
        self.sourceURL = sourceURL
        self.fileName = fileName
        self.byteCount = byteCount
        self.sha256 = sha256.lowercased()
    }
}

public struct GGUFModelProvisioner: ModelProvisioner {
    public typealias Transfer =
        @Sendable (
            _ source: URL, _ destination: URL, _ receivedBytes: @escaping @Sendable (Int64) -> Void
        ) async throws -> Void

    public let family = ModuleID(rawValue: "gguf")
    private let artifacts: [String: GGUFModelArtifact]
    private let root: URL
    private let transfer: Transfer

    private static let module = ModuleKind.session
    private static let hashChunkBytes = 8 * 1024 * 1024
    private static let downloadShare = 0.9

    public init(artifacts: [GGUFModelArtifact], root: URL, transfer: @escaping Transfer = Self.urlSessionTransfer) {
        self.artifacts = Dictionary(artifacts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.root = root.standardizedFileURL
        self.transfer = transfer
    }

    public func fileURL(model: String) throws(EngineFailure) -> URL {
        let artifact = try artifact(model)
        return try directory(for: artifact).appendingPathComponent(artifact.fileName)
    }

    public func isInstalled(model: String) async -> Bool {
        guard let artifact = try? artifact(model), let directory = try? directory(for: artifact),
            !isSymbolicLink(directory)
        else { return false }
        let file = directory.appendingPathComponent(artifact.fileName)
        guard Self.fileSize(file) == artifact.byteCount else { return false }
        let receipt = ModelInstallCoordinator.receiptURL(family: family, model: model, primaryRoot: directory)
        guard let data = try? Data(contentsOf: receipt),
            let decoded = try? JSONDecoder().decode(ModelInstallCoordinator.Receipt.self, from: data),
            decoded.vendorIdentifier == Self.vendorIdentifier(artifact)
        else { return false }
        return ModelInstallCoordinator.verifyReceipt(at: receipt)
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        try artifact(model).byteCount
    }

    public func install(model: String) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        ModelInstallCoordinator.installStream { continuation in
            let artifact = try artifact(model)
            let directory = try directory(for: artifact)
            let inFlightKey = directory.path
            try ModelInstallCoordinator.guardInFlight(family: family, model: inFlightKey, module: Self.module)
            defer { ModelInstallCoordinator.releaseInFlight(family: family, model: inFlightKey) }
            if await isInstalled(model: model) {
                continuation.yield(ModelInstallProgress(receivedBytes: 0, totalBytes: nil, fraction: 1))
                return
            }
            let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0, Self.downloadShare, 1]) {
                continuation.yield($0)
            }
            let staging = root.appendingPathComponent(".staging").appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: staging) }
            do {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                let staged = staging.appendingPathComponent(artifact.fileName)
                try await transfer(artifact.sourceURL, staged) { received in
                    bar.emit(Double(received) / Double(artifact.byteCount), inSegment: 0)
                }
                try ModelInstallCoordinator.checkCancellation(module: Self.module)
                try verify(staged, artifact: artifact) { bar.emit($0, inSegment: 1) }
                try ModelInstallCoordinator.checkCancellation(module: Self.module)
                try publish(staging: staging, to: directory, artifact: artifact)
            } catch {
                throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: Self.module)
            }
            bar.finish()
        }
    }

    public func remove(model: String) async throws(EngineFailure) {
        let artifact = try artifact(model)
        let directory = try directory(for: artifact)
        ModelInstallCoordinator.removeReceipt(family: family, model: model, primaryRoot: directory)
        guard FileManager.default.fileExists(atPath: directory.path) || isSymbolicLink(directory) else { return }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            throw EngineFailure(
                module: Self.module, kind: .recoverable, code: "model-remove-failed",
                message: "\(artifact.fileName) could not be removed: \(error.localizedDescription)")
        }
    }

    private func artifact(_ model: String) throws(EngineFailure) -> GGUFModelArtifact {
        guard let artifact = artifacts[model] else {
            throw EngineFailure(
                module: Self.module, kind: .recoverable, code: "model-unknown",
                message: "\(model) is not an allowlisted GGUF model")
        }
        return artifact
    }

    private func directory(for artifact: GGUFModelArtifact) throws(EngineFailure) -> URL {
        let safe = { (component: String) in
            !component.isEmpty && component != "." && component != ".." && !component.contains("/")
                && !component.hasPrefix(".")
        }
        guard safe(artifact.id), safe(artifact.fileName) else {
            throw EngineFailure(
                module: Self.module, kind: .recoverable, code: "model-path-invalid",
                message: "\(artifact.id)/\(artifact.fileName) is not a contained model path")
        }
        return root.appendingPathComponent(artifact.id)
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private func verify(_ file: URL, artifact: GGUFModelArtifact, progress: (Double) -> Void) throws {
        let size = Self.fileSize(file) ?? -1
        guard size == artifact.byteCount else {
            throw EngineFailure(
                module: Self.module, kind: .recoverable, code: "model-corrupt",
                message: "\(artifact.fileName) is \(size) bytes; expected \(artifact.byteCount)")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        var hashed: Int64 = 0
        while let chunk = try handle.read(upToCount: Self.hashChunkBytes), !chunk.isEmpty {
            try ModelInstallCoordinator.checkCancellation(module: Self.module)
            hasher.update(data: chunk)
            hashed += Int64(chunk.count)
            progress(Double(hashed) / Double(artifact.byteCount))
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == artifact.sha256 else {
            throw EngineFailure(
                module: Self.module, kind: .recoverable, code: "model-corrupt",
                message: "\(artifact.fileName) has SHA-256 \(digest); expected \(artifact.sha256)")
        }
    }

    private func publish(staging: URL, to directory: URL, artifact: GGUFModelArtifact) throws {
        if FileManager.default.fileExists(atPath: directory.path) || isSymbolicLink(directory) {
            try FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.moveItem(at: staging, to: directory)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: artifact.id, vendorIdentifier: Self.vendorIdentifier(artifact),
            primaryRoot: directory,
            roots: [ModelInstallCoordinator.makeRoot(label: "model", url: directory)],
            files: [.init(rootLabel: "model", relativePath: artifact.fileName, kind: "bin")],
            module: Self.module)
    }

    private static func vendorIdentifier(_ artifact: GGUFModelArtifact) -> String {
        "\(artifact.sourceURL.absoluteString)#sha256=\(artifact.sha256)"
    }

    private static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    public static let urlSessionTransfer: Transfer = { source, destination, receivedBytes in
        let delegate = TransferProgressDelegate(report: receivedBytes)
        let (location, response) = try await URLSession.shared.download(from: source, delegate: delegate)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            throw EngineFailure(
                module: module, kind: .recoverable, code: "http-\(http.statusCode)",
                message: "\(source.lastPathComponent) download returned HTTP \(http.statusCode)")
        }
        try FileManager.default.moveItem(at: location, to: destination)
    }
}

private final class TransferProgressDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let report: @Sendable (Int64) -> Void
    private let observation = Mutex<NSKeyValueObservation?>(nil)

    init(report: @escaping @Sendable (Int64) -> Void) {
        self.report = report
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let report = report
        let observer = task.progress.observe(\.completedUnitCount) { progress, _ in
            report(progress.completedUnitCount)
        }
        observation.withLock { $0 = observer }
    }
}
