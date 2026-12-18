import Foundation
import Synchronization
import VikyEngineCore

/// What every model family's provisioner reports while a download is in flight.
public struct ModelInstallProgress: Sendable, Equatable {
    public var receivedBytes: Int64
    public var totalBytes: Int64?
    /// Normalised 0→1 progress across multi-step vendor installs (the Hub's
    /// `Progress`, FluidAudio's `DownloadProgress` each span only their own
    /// sub-operation). When non-`nil`, this is a fraction-only frame and
    /// `receivedBytes`/`totalBytes` are zero/nil to avoid regressing. `nil`
    /// preserves the legacy byte-based semantics for single-transfer paths.
    public var fraction: Double?

    public init(receivedBytes: Int64, totalBytes: Int64? = nil, fraction: Double? = nil) {
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.fraction = fraction
    }
}

/// One model family's install lifecycle, decoupled from the engines that *use* the model.
///
/// The engines load from a directory; the provisioner decides whether that directory is complete,
/// how many bytes a fresh install needs, how to fetch it, and how to tear it down. Separating the
/// two means a consumer can show install progress and a "repair" button without coupling to any
/// engine's loader — and the loader and the downloader are forced to agree on what "installed"
/// means, which is the bug this seam exists to prevent.
package enum ModelProvisionerRemoval {
    /// Removes a model path and treats a missing path as success. `removeItem` is injectable so
    /// removal failures can be tested without changing the provisioners' filesystem layout.
    package static func remove(
        _ url: URL,
        module: ModuleKind,
        removeItem: (@Sendable (URL) throws -> Void)? = nil
    ) throws(EngineFailure) {
        do {
            try (removeItem ?? { try FileManager.default.removeItem(at: $0) })(url)
        } catch {
            let nsError = error as NSError
            guard nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileNoSuchFileError else {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-remove-failed",
                    message: "cannot remove \(url.lastPathComponent)", underlying: "\(error)")
            }
        }
    }
}

public protocol ModelProvisioner: Sendable {
    /// The module family this provisioner installs, e.g. `"whisperkit"`, `"parakeet"`.
    var family: ModuleID { get }

    /// `true` only when the loader's own bar is met (the family cache and loader
    /// accept the layout) **and** a receipt — when one exists — verifies every
    /// hard entry.
    ///
    /// Loader agreement is **one-way**: `isInstalled(model:) == true` implies
    /// the family cache and loader accept the layout, but the converse is false
    /// by design — a legacy or externally installed directory with no receipt
    /// still loads (the provisioner did not create it, so has no manifest to
    /// contradict the loader). A torn install (partial files, no receipt) is
    /// caught by the loader's own existence checks before this returns `true`.
    func isInstalled(model: String) async -> Bool

    /// Bytes a fresh install of `model` requires on disk. Used for the pre-flight that names the
    /// shortfall before any byte is fetched.
    func requiredBytes(model: String) async throws(EngineFailure) -> Int64

    /// Downloads and commits `model`. Cancellation is the consumer's: cancelling the task that
    /// consumes the stream cancels the transfer (the stream's `onTermination` tears it down).
    /// Throws only `EngineFailure`. A second install for a model already installing throws
    /// `model-install-in-flight`.
    func install(model: String) -> AsyncThrowingStream<ModelInstallProgress, Error>

    /// Removes `model`'s directory, its receipt, and any provisioner-created
    /// receipts. For WhisperKit this deletes only the variant leaf — never
    /// sibling variants, never the shared tokenizer files.
    func remove(model: String) async throws(EngineFailure)
}

public final class ModelInstallDrain: Sendable {
    private struct Writers {
        var active = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    @TaskLocal package static var current: ModelInstallDrain?

    private let writers = Mutex(Writers())

    public init() {}

    public func observe(
        _ install: () -> AsyncThrowingStream<ModelInstallProgress, Error>
    ) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        Self.$current.withValue(self) { install() }
    }

    public func wait() async {
        await withCheckedContinuation { continuation in
            let isDrained = writers.withLock { writers in
                guard writers.active > 0 else { return true }
                writers.waiters.append(continuation)
                return false
            }
            if isDrained { continuation.resume() }
        }
    }

    package func writerStarted() {
        writers.withLock { $0.active += 1 }
    }

    package func writerStopped() {
        let waiters = writers.withLock { writers -> [CheckedContinuation<Void, Never>] in
            writers.active -= 1
            guard writers.active == 0 else { return [] }
            let waiters = writers.waiters
            writers.waiters = []
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

public struct ModelReceiptLocation: Sendable {
    private static let unfinishedInstall = "unfinished-install"
    @TaskLocal private static var ignoresUnfinishedInstall = false

    private let family: ModuleID
    private let model: String
    private let url: URL

    public init(family: ModuleID, model: String, primaryRoot: URL) {
        self.family = family
        self.model = model
        self.url = ModelInstallCoordinator.receiptURL(family: family, model: model, primaryRoot: primaryRoot)
    }

    public var isVerified: Bool { ModelInstallCoordinator.verifyReceipt(at: url) }

    public var marksUnfinishedInstall: Bool { Self.marksUnfinishedInstall(at: url) }

    public func markUnfinishedInstall(module: ModuleKind) throws(EngineFailure) {
        let receipt = ModelInstallCoordinator.Receipt(
            formatVersion: 1, family: family.rawValue, modelID: model,
            vendorIdentifier: Self.unfinishedInstall, roots: [],
            files: [.init(rootLabel: Self.unfinishedInstall, relativePath: "", kind: "bin", byteSize: 0)])
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(receipt).write(to: url, options: [.atomic])
        } catch {
            throw EngineFailure(
                module: module, kind: .recoverable, code: "model-download-failed",
                message: "\(family.rawValue): cannot record that \(model) is installing", underlying: "\(error)")
        }
    }

    public func clearUnfinishedInstallMark(module: ModuleKind) throws(EngineFailure) {
        guard marksUnfinishedInstall else { return }
        try ModelProvisionerRemoval.remove(url, module: module)
    }

    public func loaderAcceptsUnfinishedInstall(of provisioner: any ModelProvisioner, model: String) async -> Bool {
        guard marksUnfinishedInstall else { return false }
        return await Self.$ignoresUnfinishedInstall.withValue(true) { await provisioner.isInstalled(model: model) }
    }

    static func passesAsUnfinishedInstall(at url: URL) -> Bool {
        ignoresUnfinishedInstall && marksUnfinishedInstall(at: url)
    }

    private static func marksUnfinishedInstall(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
            let receipt = try? JSONDecoder().decode(ModelInstallCoordinator.Receipt.self, from: data)
        else { return false }
        return receipt.vendorIdentifier == unfinishedInstall
    }
}
