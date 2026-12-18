import Foundation
import Synchronization
import VikyEngineCore

/// Package-scoped install mechanics shared by every ``ModelProvisioner``: a
/// process-wide in-flight collision guard, disk pre-flight, cancellation
/// checkpoints, segment-mapped monotonic progress, uniform ``EngineFailure``
/// mapping, and the versioned multi-root hard-asset receipt.
///
/// Provisioners route their family-specific vendor calls through this; the
/// coordinator owns the bits that must not vary per family — cancellation
/// discipline, progress monotonicity, receipt integrity — so a mistake in one
/// provisioner can never silently weaken another.
package enum ModelInstallCoordinator {

    /// Runs one provisioner's install body in a cancellable progress stream. The shared wrapper
    /// keeps task cancellation and stream termination identical across all six model families.
    package static func installStream(
        _ perform:
            @escaping @Sendable (
                AsyncThrowingStream<ModelInstallProgress, Error>.Continuation
            ) async throws -> Void
    ) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        AsyncThrowingStream(ModelInstallProgress.self, bufferingPolicy: .unbounded) { continuation in
            let drain = ModelInstallDrain.current
            drain?.writerStarted()
            let task = Task<Void, Never> {
                defer { drain?.writerStopped() }
                do {
                    try await perform(continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Installation agreement

    /// Applies the receipt-optional rule shared by every provisioner.
    package static func installedWithReceipt(
        family: ModuleID,
        model: String,
        primaryRoot: URL,
        loaderSaysInstalled: @autoclosure () -> Bool
    ) -> Bool {
        guard loaderSaysInstalled() else { return false }
        let receiptURL = receiptURL(family: family, model: model, primaryRoot: primaryRoot)
        guard FileManager.default.fileExists(atPath: receiptURL.path) else { return true }
        return ModelReceiptLocation.passesAsUnfinishedInstall(at: receiptURL) || verifyReceipt(at: receiptURL)
    }

    // MARK: - In-flight collision guard

    /// Process-wide set of canonical family/model keys; `install(model:)` must call
    /// this before the first vendor await and pair it with ``releaseInFlight``.
    private static let inFlight = Mutex(Set<String>())

    /// Throws `model-install-in-flight` if another install for this
    /// family+model is already active. Call before the first vendor `await`.
    package static func guardInFlight(
        family: ModuleID, model: String, module: ModuleKind
    ) throws(EngineFailure) {
        let key = "\(family.rawValue)|\(model)"
        let inserted = inFlight.withLock { $0.insert(key).inserted }
        if !inserted {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "model-install-in-flight",
                message: "\(family.rawValue)/\(model) is already installing")
        }
    }

    /// Releases the in-flight lock. Always call in a `defer` so cancellation
    /// and failure both unlock.
    package static func releaseInFlight(family: ModuleID, model: String) {
        let key = "\(family.rawValue)|\(model)"
        _ = inFlight.withLock { $0.remove(key) }
    }

    // MARK: - Disk pre-flight

    /// Checks free space against the bytes a fresh model install needs.
    package static func diskPreflight(
        requiredBytes: Int64,
        at destination: URL,
        module: ModuleKind
    ) throws(EngineFailure) {
        let needed = max(0, requiredBytes)
        guard needed > 0 else { return }
        let url = destination.deletingLastPathComponent()
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
            let available = values.volumeAvailableCapacityForImportantUsage
        else { return }
        guard available >= needed else {
            let message = "needs \(needed) bytes; \(available) available"
            throw EngineFailure(
                module: module, kind: .recoverable, code: "model-disk-full", message: message)
        }
    }

    /// Checks a fresh install with no partial bytes.
    package static func preflight(
        requiredBytes: Int64, at directory: URL, module: ModuleKind
    ) throws(EngineFailure) {
        try diskPreflight(requiredBytes: requiredBytes, at: directory, module: module)
    }

    // MARK: - Cancellation discipline

    /// Throws `model-download-cancelled` (a recoverable, non-fatal code) if the
    /// current task is cancelled. Call after every vendor `await` and before
    /// verification / receipt-writing.
    package static func checkCancellation(module: ModuleKind) throws(EngineFailure) {
        if Task.isCancelled {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "model-download-cancelled",
                message: "install was cancelled")
        }
    }

    // MARK: - Error mapping

    /// Maps any vendor error to a single ``EngineFailure``. Cancellation
    /// (both Swift `CancellationError` and `URLError.cancelled`) becomes
    /// `model-download-cancelled`; everything else is `model-download-failed`
    /// with the vendor message preserved verbatim.
    package static func mapDownloadError(
        _ error: any Error, family: ModuleID, module: ModuleKind
    ) -> EngineFailure {
        if error is CancellationError {
            return EngineFailure(
                module: module,
                kind: .recoverable,
                code: "model-download-cancelled",
                message: "\(family.rawValue) install was cancelled")
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return EngineFailure(
                module: module,
                kind: .recoverable,
                code: "model-download-cancelled",
                message: "\(family.rawValue) install was cancelled")
        }
        if let existing = error as? EngineFailure { return existing }
        return EngineFailure(
            module: module,
            kind: .recoverable,
            code: "model-download-failed",
            message: "\(family.rawValue) install failed: \(error.localizedDescription)")
    }

    // MARK: - Progress

    /// Maps each vendor sub-operation's raw 0→1 fraction into a fixed
    /// [start,end] segment of the overall stream, emitting only
    /// `fraction`-only frames so the consumer never sees a regression.
    package final class ProgressBar: Sendable {
        private let lock: Mutex<Double>
        private let emit: @Sendable (ModelInstallProgress) -> Void
        private let boundaries: [Double]

        /// Segment boundaries on [0, 1], e.g. `[0.0, 0.5, 0.95]` gives two
        /// download segments (0–50 % and 50–95 %); `finish()` emits 1.0.
        package init(
            boundaries: [Double],
            emit: @escaping @Sendable (ModelInstallProgress) -> Void
        ) {
            self.lock = Mutex<Double>(0.0)
            self.emit = emit
            self.boundaries = boundaries
        }

        /// Maps `fraction` (0→1 within a vendor operation) into the segment
        /// at `index`, clamping to monotonic non-decreasing output.
        package func emit(_ fraction: Double, inSegment index: Int) {
            let start = boundaries[min(index, boundaries.count - 1)]
            let end = boundaries[min(index + 1, boundaries.count - 1)]
            let mapped = start + (end - start) * fraction
            let current = lock.withLock { current in
                if mapped > current { current = mapped }
                return current
            }
            emit(ModelInstallProgress(receivedBytes: 0, totalBytes: nil, fraction: current))
        }

        /// Emits the terminal `1.0` frame after verification and receipt are
        /// committed. Must be the last emission.
        package func finish() {
            let current = lock.withLock { current in
                current = 1.0
                return current
            }
            emit(ModelInstallProgress(receivedBytes: 0, totalBytes: nil, fraction: current))
        }
    }

    // MARK: - Receipt

    /// One root directory referenced by receipt files, identified by a
    /// short stable label (e.g. `"model"`, `"tokenizer"`, `"g2p"`).
    package struct ReceiptRoot: Codable, Sendable {
        package let label: String
        package let path: String
    }

    /// One hard asset passed *into* ``writeReceipt``: the root label, path
    /// relative to that root, and kind. The byte size is filled in by the
    /// coordinator during write — the caller should not guess it.
    package struct PreparedReceiptFile: Sendable {
        package let rootLabel: String
        package let relativePath: String
        /// `"mlmodelc"`, `"json"`, or `"bin"`.
        package let kind: String

        package init(rootLabel: String, relativePath: String, kind: String) {
            self.rootLabel = rootLabel
            self.relativePath = relativePath
            self.kind = kind
        }
    }

    /// One hard asset in the receipt: a path relative to a root, its kind,
    /// and the byte size recorded at install time.
    package struct ReceiptFile: Codable, Sendable {
        package let rootLabel: String
        package let relativePath: String
        /// `"mlmodelc"` (directory containing `coremldata.bin`), `"json"`, or `"bin"`.
        package let kind: String
        /// For `.mlmodelc` this is the size of `coremldata.bin` inside; for
        /// `.json`/`.bin` the file size.
        package let byteSize: Int64
    }

    /// Versioned multi-root hard-asset manifest. Stored as JSON outside every
    /// hashed root. Verification requires every recorded file to be present
    /// with a matching kind and size; additions (vendor voice packs, extra
    /// tensors) are ignored.
    package struct Receipt: Codable, Sendable {
        package let formatVersion: Int
        package let family: String
        package let modelID: String
        package let vendorIdentifier: String
        package let roots: [ReceiptRoot]
        package let files: [ReceiptFile]
    }

    /// Convenience: build a `ReceiptRoot` from a label + directory URL.
    package static func makeRoot(label: String, url: URL) -> ReceiptRoot {
        ReceiptRoot(label: label, path: url.path)
    }

    /// Infers the receipt file kind from a relative path: `.mlmodelc`
    /// (Compiled CoreML bundle, validated by its inner `coremldata.bin`),
    /// `.json`, `.bin`, or a bare directory (e.g. PocketTTS `constants_bin`).
    package static func receiptKind(for relativePath: String) -> String {
        if relativePath.hasSuffix(".mlmodelc") { return "mlmodelc" }
        if relativePath.hasSuffix(".json") { return "json" }
        if relativePath.hasSuffix(".bin") { return "bin" }
        // No recognised file extension → treat as a directory of assets.
        return "dir"
    }

    /// Computes the receipt URL, always stored outside the hashed roots:
    /// `<primaryRoot.parent>/.viky-receipts/<family>-<sanitized-model>.receipt`.
    package static func receiptURL(
        family: ModuleID, model: String, primaryRoot: URL
    ) -> URL {
        let sanitizedID =
            model
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "|", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return primaryRoot.deletingLastPathComponent()
            .appendingPathComponent(".viky-receipts")
            .appendingPathComponent("\(family.rawValue)-\(sanitizedID)")
            .appendingPathExtension("receipt")
    }

    /// Runs structural validation on every hard file in `files` (relative to
    /// `roots`), then writes the receipt. Throws `model-corrupt` if any file
    /// fails — e.g. a `.mlmodelc` without `coremldata.bin` or a truncated JSON.
    package static func writeReceipt(
        family: ModuleID,
        model: String,
        vendorIdentifier: String,
        primaryRoot: URL,
        roots: [ReceiptRoot],
        files: [PreparedReceiptFile],
        module: ModuleKind
    ) throws(EngineFailure) {
        // 1. Structural validation BEFORE touching the receipt.
        for file in files {
            guard let root = roots.first(where: { $0.label == file.rootLabel }) else {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-corrupt",
                    message: "receipt references unknown root label \(file.rootLabel)")
            }
            let base = URL(fileURLWithPath: root.path)
            let fileURL = base.appendingPathComponent(file.relativePath)
            try validateStructure(of: fileURL, kind: file.kind, module: module, family: family.rawValue)
        }

        // 2. Build the receipt with recorded byte sizes.
        let receiptFiles = files.map { file -> ReceiptFile in
            let root = roots.first { $0.label == file.rootLabel }!
            let base = URL(fileURLWithPath: root.path)
            let fileURL = base.appendingPathComponent(file.relativePath)
            let size: Int64
            switch file.kind {
            case "mlmodelc":
                size = coreDataSize(at: fileURL) ?? 0
            case "dir":
                size = 0
            default:
                size = fileSize(at: fileURL) ?? 0
            }
            return ReceiptFile(
                rootLabel: file.rootLabel,
                relativePath: file.relativePath,
                kind: file.kind,
                byteSize: size)
        }

        let receipt = Receipt(
            formatVersion: 1,
            family: family.rawValue,
            modelID: model,
            vendorIdentifier: vendorIdentifier,
            roots: roots,
            files: receiptFiles)

        // 3. Write the receipt outside the hashed roots.
        let url = receiptURL(family: family, model: model, primaryRoot: primaryRoot)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw EngineFailure(
                module: module, kind: .recoverable, code: "model-corrupt",
                message: "\(family): cannot create receipt directory for \(model)")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(receipt)
            try data.write(to: url, options: [.atomic])
        } catch {
            throw EngineFailure(
                module: module, kind: .recoverable, code: "model-corrupt",
                message: "\(family): cannot write receipt for \(model)")
        }
    }

    /// Verifies the receipt at `url`: every recorded hard file must be present
    /// with a matching kind and byte size. Files added after install (vendor
    /// voice packs, extra tensors) are silently accepted.
    package static func verifyReceipt(family: ModuleID, model: String, primaryRoot: URL) -> Bool {
        let url = receiptURL(family: family, model: model, primaryRoot: primaryRoot)
        return verifyReceipt(at: url)
    }

    /// Verifies an already-located receipt. Returns `false` if the receipt is
    /// missing, malformed, or any hard entry fails.
    package static func verifyReceipt(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else { return false }
        guard receipt.formatVersion == 1 else { return false }

        for file in receipt.files {
            guard let root = receipt.roots.first(where: { $0.label == file.rootLabel }) else {
                return false
            }
            let fileURL = URL(fileURLWithPath: root.path).appendingPathComponent(file.relativePath)
            if !verifySingleFile(fileURL, kind: file.kind, expectedSize: file.byteSize) {
                return false
            }
        }
        return true
    }

    /// Removes the receipt file (and the `.viky-receipts` dir if empty).
    package static func removeReceipt(
        family: ModuleID, model: String, primaryRoot: URL
    ) {
        let url = receiptURL(family: family, model: model, primaryRoot: primaryRoot)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Structural validation (pre-receipt)

    private static func validateStructure(
        of url: URL, kind: String, module: ModuleKind, family: String
    ) throws(EngineFailure) {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        switch kind {
        case "mlmodelc":
            guard exists && isDir.boolValue else {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-corrupt",
                    message: "\(family): \(url.lastPathComponent) is not an .mlmodelc directory")
            }
            let coreData = url.appendingPathComponent("coremldata.bin")
            if !FileManager.default.fileExists(atPath: coreData.path) {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-corrupt",
                    message: "\(family): \(url.lastPathComponent) is missing coremldata.bin — truncated install")
            }
        case "json":
            guard exists && !isDir.boolValue else {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-corrupt",
                    message: "\(family): \(url.lastPathComponent) is missing or not a file")
            }
            guard let data = try? Data(contentsOf: url) else {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-corrupt",
                    message: "\(family): cannot read \(url.lastPathComponent)")
            }
            if (try? JSONSerialization.jsonObject(with: data)) == nil {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-corrupt",
                    message: "\(family): \(url.lastPathComponent) is not valid JSON — truncated")
            }
        case "bin":
            guard exists && !isDir.boolValue else {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-corrupt",
                    message: "\(family): \(url.lastPathComponent) is missing or not a file")
            }
        case "dir":
            guard exists && isDir.boolValue else {
                throw EngineFailure(
                    module: module, kind: .recoverable, code: "model-corrupt",
                    message: "\(family): \(url.lastPathComponent) is missing or not a directory")
            }
        default:
            throw EngineFailure(
                module: module, kind: .recoverable, code: "model-corrupt",
                message: "\(family): unknown file kind \(kind)")
        }
    }

    // MARK: - Verification (per-file)

    private static func verifySingleFile(
        _ url: URL, kind: String, expectedSize: Int64
    ) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        switch kind {
        case "mlmodelc":
            guard isDir.boolValue else { return false }
            let coreData = url.appendingPathComponent("coremldata.bin")
            guard let size = fileSize(at: coreData) else { return false }
            return size == expectedSize
        case "json", "bin":
            guard !isDir.boolValue else { return false }
            guard let size = fileSize(at: url) else { return false }
            return size == expectedSize
        case "dir":
            guard isDir.boolValue else { return false }
            guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            else { return false }
            return enumerator.nextObject() != nil
        default:
            return false
        }
    }

    // MARK: - Size helpers

    private static func fileSize(at url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64)
    }

    /// Size of `coremldata.bin` inside an `.mlmodelc` directory.
    private static func coreDataSize(at mlmodelcURL: URL) -> Int64? {
        fileSize(at: mlmodelcURL.appendingPathComponent("coremldata.bin"))
    }

}
