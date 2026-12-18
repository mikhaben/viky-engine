import Foundation
import VikyEngineAppleSupport
import VikyEngineCore
import WhisperKit

/// Installs WhisperKit models by wrapping the vendor's own downloader.
///
/// `install` calls ``WhisperKit/download(variant:downloadBase:from:progressCallback:)``
/// for the model leaf and ``ModelUtilities/loadTokenizer(for:tokenizerFolder:)`` for the
/// tokenizer repo (so first-use never triggers a second download). The receipt records
/// every hard file (three `.mlmodelc` bundles + `tokenizer.json`) across two roots
/// (`downloadBase` and `tokenizerBase`).
///
/// Model ids follow ``LocalModelStore`` conventions: `repo|variant` on the first `|`,
/// both halves non-empty; a bare id uses the default repo. The provisioner rejects a
/// returned leaf that doesn't match the canonical id.
public struct WhisperKitProvisioner: ModelProvisioner {
    private static let requiredModelBytes: [String: Int64] = [
        "openai_whisper-small_216MB": 217_350_763,
        "openai_whisper-large-v3-v20240930_turbo_632MB": 645_668_913,
        "openai_whisper-large-v3_947MB": 948_108_786,
    ]

    public let family = ModuleID(rawValue: "whisperkit")
    private let downloadBase: URL
    private let tokenizerBase: URL
    private let defaultRepo: String
    private let recorders: WhisperKitRecorders

    /// Package-internal recorder closures that call the real vendors (production).
    package struct WhisperKitRecorders: Sendable {
        let downloadModel:
            @Sendable (
                String, URL, String, @escaping @Sendable (Double) -> Void
            ) async throws -> URL
        let downloadTokenizer: @Sendable (String, URL) async throws -> Void

        package init(
            downloadModel:
                @escaping @Sendable (
                    String, URL, String, @escaping @Sendable (Double) -> Void
                ) async throws -> URL,
            downloadTokenizer: @escaping @Sendable (String, URL) async throws -> Void
        ) {
            self.downloadModel = downloadModel
            self.downloadTokenizer = downloadTokenizer
        }
    }

    /// Constructs a provisioner that installs WhisperKit models into `downloadBase`
    /// (the Hub cache root) and provisions the tokenizer into `tokenizerBase`.
    public init(
        downloadBase: URL,
        tokenizerBase: URL,
        defaultRepo: String = "argmaxinc/whisperkit-coreml"
    ) {
        self.downloadBase = downloadBase
        self.tokenizerBase = tokenizerBase
        self.defaultRepo = defaultRepo
        self.recorders = WhisperKitRecorders(
            downloadModel: { variant, base, repo, emit in
                let cb: ProgressCallback? = { progress in
                    emit(progress.fractionCompleted)
                }
                return try await WhisperKit.download(
                    variant: variant, downloadBase: base, from: repo,
                    progressCallback: cb)
            },
            downloadTokenizer: { tokenizerRepo, base in
                guard let variant = Self.modelVariant(forRepoName: tokenizerRepo) else {
                    throw EngineFailure(
                        module: .stt, kind: .recoverable, code: "model-unknown",
                        message: "WhisperKit has no tokenizer variant for \(tokenizerRepo)")
                }
                _ = try await ModelUtilities.loadTokenizer(for: variant, tokenizerFolder: base)
            }
        )
    }

    /// Package-internal test constructor that injects recorder closures.
    package init(
        downloadBase: URL,
        tokenizerBase: URL,
        defaultRepo: String = "argmaxinc/whisperkit-coreml",
        recorders: WhisperKitRecorders
    ) {
        self.downloadBase = downloadBase
        self.tokenizerBase = tokenizerBase
        self.defaultRepo = defaultRepo
        self.recorders = recorders
    }

    // MARK: - ModelProvisioner

    public func isInstalled(model: String) async -> Bool {
        guard let leaf = try? validatedModelDirectory(for: model) else { return false }
        let canonical = leaf.standardizedFileURL.path
        return ModelInstallCoordinator.installedWithReceipt(
            family: family, model: canonical, primaryRoot: downloadBase,
            loaderSaysInstalled: WhisperKitModelCache.isInstalled(in: leaf))
    }

    public func requiredBytes(model: String) async throws(EngineFailure) -> Int64 {
        _ = try validatedModelDirectory(for: model)
        let (_, variant) = parseModelID(model)
        return Self.requiredModelBytes[variant] ?? 0
    }

    public func install(model: String) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        ModelInstallCoordinator.installStream { continuation in
            try await self.performInstall(model: model, continuation: continuation)
        }
    }

    public func remove(model: String) async throws(EngineFailure) {
        let leaf = try validatedModelDirectory(for: model)
        let removal = try STTModelAccess.beginRemoval(in: leaf)
        defer { removal.finish() }
        await WhisperKitModelCache.shared.unload()
        try ModelProvisionerRemoval.remove(leaf, module: .stt)
        ModelInstallCoordinator.removeReceipt(
            family: family, model: leaf.standardizedFileURL.path, primaryRoot: downloadBase)
    }

    // MARK: - Public path resolution

    /// The canonical leaf URL for `model`. Parses `repo|variant` on the first `|`
    /// (both halves must be non-empty); a bare id uses the default repo.
    public func modelDirectory(for model: String) -> URL {
        let (repo, variant) = parseModelID(model)
        return
            downloadBase
            .appending(path: "models")
            .appending(path: repo)
            .appending(path: variant)
    }

    // MARK: - Private helpers

    private func validatedModelDirectory(for model: String) throws(EngineFailure) -> URL {
        let (repo, variant) = parseModelID(model)
        let repoComponents = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard !repo.isEmpty, !variant.isEmpty,
            !repoComponents.isEmpty,
            repoComponents.allSatisfy({ $0 != "." && $0 != ".." }),
            !variant.contains(".."), !variant.contains("/")
        else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "WhisperKit model id must name one repository and variant; got \(model)")
        }
        let leaf = modelDirectory(for: model).standardizedFileURL
        let root = downloadBase.appending(path: "models").standardizedFileURL.path
        guard leaf.path.hasPrefix(root + "/") else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-unknown",
                message: "WhisperKit model id resolves outside the download directory; got \(model)")
        }
        return leaf
    }

    private func parseModelID(_ model: String) -> (repo: String, variant: String) {
        if let sep = model.firstIndex(of: "|") {
            let repo = String(model[model.startIndex..<sep])
            let variant = String(model[model.index(after: sep)...])
            return (repo, variant)
        }
        return (defaultRepo, model)
    }

    private func performInstall(
        model: String,
        continuation: AsyncThrowingStream<ModelInstallProgress, Error>.Continuation
    ) async throws {
        let (repo, variant) = parseModelID(model)
        let canonicalLeaf = try validatedModelDirectory(for: model)
        let install = try STTModelAccess.beginOperation(in: canonicalLeaf)
        defer { install.finish() }
        let canonicalKey = canonicalLeaf.standardizedFileURL.path
        try ModelInstallCoordinator.guardInFlight(
            family: family, model: canonicalKey, module: .stt)
        defer {
            ModelInstallCoordinator.releaseInFlight(family: family, model: canonicalKey)
        }

        let required = Self.requiredModelBytes[variant] ?? 0
        try ModelInstallCoordinator.preflight(requiredBytes: required, at: downloadBase, module: .stt)

        let bar = ModelInstallCoordinator.ProgressBar(boundaries: [0.0, 0.9, 1.0]) {
            continuation.yield($0)
        }

        let leaf: URL
        do {
            leaf = try await recorders.downloadModel(variant, downloadBase, repo) { fraction in
                bar.emit(fraction, inSegment: 0)
            }
            try ModelInstallCoordinator.checkCancellation(module: .stt)
            let expected = canonicalLeaf
            guard leaf.standardizedFileURL == expected.standardizedFileURL else {
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "model-download-failed",
                    message: "WhisperKit returned \(leaf.path), expected \(expected.path)")
            }
        } catch {
            throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .stt)
        }

        // Provision the tokenizer repo (hard dependency for first-use).
        if let tokenizerRepo = Self.tokenizerRepoName(for: variant) {
            do {
                try await recorders.downloadTokenizer(tokenizerRepo, tokenizerBase)
                try ModelInstallCoordinator.checkCancellation(module: .stt)
            } catch {
                throw ModelInstallCoordinator.mapDownloadError(error, family: family, module: .stt)
            }
        }

        // Build the multi-root receipt.
        let modelRoot = ModelInstallCoordinator.makeRoot(label: "model", url: downloadBase)
        var roots = [modelRoot]
        var files: [ModelInstallCoordinator.PreparedReceiptFile] = [
            "MelSpectrogram", "AudioEncoder", "TextDecoder",
        ].map { name in
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model",
                relativePath: "models/\(repo)/\(variant)/\(name).mlmodelc",
                kind: "mlmodelc")
        }
        if let tokenizerRepo = Self.tokenizerRepoName(for: variant) {
            let tokRoot = ModelInstallCoordinator.makeRoot(label: "tokenizer", url: tokenizerBase)
            roots.append(tokRoot)
            files.append(
                ModelInstallCoordinator.PreparedReceiptFile(
                    rootLabel: "tokenizer",
                    relativePath: "models/\(tokenizerRepo)/tokenizer.json",
                    kind: "json"))
        }

        try ModelInstallCoordinator.checkCancellation(module: .stt)
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: canonicalKey, vendorIdentifier: repo,
            primaryRoot: downloadBase, roots: roots, files: files, module: .stt)

        bar.finish()
    }

    /// Maps a curated variant folder name to its tokenizer repo name.
    /// Returns `nil` for custom repos (tokenizer provisioned lazily by the loader).
    private static func tokenizerRepoName(for variant: String) -> String? {
        switch variant {
        case "openai_whisper-small_216MB": return "openai/whisper-small"
        case "openai_whisper-large-v3_947MB",
            "openai_whisper-large-v3-v20240930_turbo_632MB":
            return "openai/whisper-large-v3"
        default: return nil
        }
    }

    /// Maps a tokenizer repo name back to the `ModelVariant` needed by
    /// `ModelUtilities.loadTokenizer`. Mirrors `tokenizerNameForVariant`.
    private static func modelVariant(forRepoName repoName: String) -> ModelVariant? {
        switch repoName {
        case "openai/whisper-small": return .small
        case "openai/whisper-large-v3": return .largev3
        default: return nil
        }
    }
}
