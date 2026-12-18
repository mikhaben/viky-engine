import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleSupport

/// Thread-safe collectors for `@Sendable` emit closures in progress tests.
private final class ProgressCollector: @unchecked Sendable {
    private var _values: [Double] = []
    func append(_ value: Double) { _values.append(value) }
    var values: [Double] { _values }
}

private final class ProgressCollector2: @unchecked Sendable {
    private var _values: [ModelInstallProgress] = []
    func append(_ value: ModelInstallProgress) { _values.append(value) }
    var values: [ModelInstallProgress] { _values }
}

/// Tests for the multi-root hard-asset receipt system in ``ModelInstallCoordinator``.
@Suite("Receipt model")
struct ReceiptTests {

    private func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "viky-receipt-\(UUID().uuidString)")
    }

    private func writeMLModelC(_ name: String, in dir: URL, bytes: Int64) throws {
        let mlDir = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: mlDir, withIntermediateDirectories: true)
        try writeBytes("coremldata.bin", in: mlDir, bytes: bytes)
    }

    private func writeJSON(_ name: String, in dir: URL, content: Data) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try content.write(to: dir.appendingPathComponent(name))
    }

    private func writeBytes(_ name: String, in dir: URL, bytes: Int64) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = Data(repeating: 0xA5, count: Int(bytes))
        try data.write(to: dir.appendingPathComponent(name))
    }

    // MARK: - Structural validation (pre-receipt)

    @Test("Receipt: truncated .mlmodelc rejected before write")
    func truncatedMLModelCRejectedPreReceipt() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let modelsRoot = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: modelsRoot.appendingPathComponent("Encoder.mlmodelc"), withIntermediateDirectories: true)

        let family = ModuleID(rawValue: "test")
        let roots = [ModelInstallCoordinator.makeRoot(label: "models", url: modelsRoot)]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "models", relativePath: "Encoder.mlmodelc", kind: "mlmodelc")
        ]

        #expect(throws: EngineFailure.self) {
            try ModelInstallCoordinator.writeReceipt(
                family: family, model: "m1", vendorIdentifier: "test",
                primaryRoot: modelsRoot, roots: roots, files: files, module: .tts)
        }
        let receiptURL = ModelInstallCoordinator.receiptURL(
            family: family, model: "m1", primaryRoot: modelsRoot)
        #expect(FileManager.default.fileExists(atPath: receiptURL.path) == false)
        try? FileManager.default.removeItem(at: root)
    }

    @Test("Receipt: malformed JSON rejected before write")
    func malformedJSONRejectedPreReceipt() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let modelsRoot = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try "not json".write(to: modelsRoot.appendingPathComponent("vocab.json"), atomically: true, encoding: .utf8)

        let family = ModuleID(rawValue: "test")
        let roots = [ModelInstallCoordinator.makeRoot(label: "models", url: modelsRoot)]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "models", relativePath: "vocab.json", kind: "json")
        ]
        #expect(throws: EngineFailure.self) {
            try ModelInstallCoordinator.writeReceipt(
                family: family, model: "m1", vendorIdentifier: "test",
                primaryRoot: modelsRoot, roots: roots, files: files, module: .tts)
        }
        let receiptURL = ModelInstallCoordinator.receiptURL(
            family: family, model: "m1", primaryRoot: modelsRoot)
        #expect(FileManager.default.fileExists(atPath: receiptURL.path) == false)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Post-receipt verification

    @Test("Receipt: size mutation after write fails verification")
    func sizeMutationFailsVerification() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let modelsRoot = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try writeMLModelC("Encoder.mlmodelc", in: modelsRoot, bytes: 100)
        try writeJSON("config.json", in: modelsRoot, content: Data("{\"ok\":true}".utf8))

        let family = ModuleID(rawValue: "test")
        let roots = [ModelInstallCoordinator.makeRoot(label: "models", url: modelsRoot)]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "models", relativePath: "Encoder.mlmodelc", kind: "mlmodelc"),
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "models", relativePath: "config.json", kind: "json"),
        ]
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: "m1", vendorIdentifier: "test",
            primaryRoot: modelsRoot, roots: roots, files: files, module: .tts)

        #expect(ModelInstallCoordinator.verifyReceipt(family: family, model: "m1", primaryRoot: modelsRoot) == true)

        try writeJSON("config.json", in: modelsRoot, content: Data("{\"ok\":true,\"extra\":1}".utf8))
        #expect(ModelInstallCoordinator.verifyReceipt(family: family, model: "m1", primaryRoot: modelsRoot) == false)
        try? FileManager.default.removeItem(at: root)
    }

    @Test("Receipt: vendor additions do not break verification")
    func vendorAdditionsDoNotBreakVerification() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let modelsRoot = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try writeMLModelC("Encoder.mlmodelc", in: modelsRoot, bytes: 100)

        let family = ModuleID(rawValue: "test")
        let roots = [ModelInstallCoordinator.makeRoot(label: "models", url: modelsRoot)]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "models", relativePath: "Encoder.mlmodelc", kind: "mlmodelc")
        ]
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: "m1", vendorIdentifier: "test",
            primaryRoot: modelsRoot, roots: roots, files: files, module: .tts)
        #expect(ModelInstallCoordinator.verifyReceipt(family: family, model: "m1", primaryRoot: modelsRoot) == true)

        try writeBytes("extra.bin", in: modelsRoot, bytes: 50)
        #expect(ModelInstallCoordinator.verifyReceipt(family: family, model: "m1", primaryRoot: modelsRoot) == true)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Receipt location

    @Test("Receipt: directory additions do not break verification")
    func directoryAdditionsDoNotBreakVerification() async throws {
        let root = tempRoot()
        let modelsRoot = root.appendingPathComponent("models")
        let assets = modelsRoot.appendingPathComponent("constants_bin")
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try writeBytes("weights.bin", in: assets, bytes: 8)

        let family = ModuleID(rawValue: "pockettts")
        let roots = [ModelInstallCoordinator.makeRoot(label: "models", url: modelsRoot)]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "models", relativePath: "constants_bin", kind: "dir")
        ]
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: "english", vendorIdentifier: "test",
            primaryRoot: modelsRoot, roots: roots, files: files, module: .tts)
        #expect(
            ModelInstallCoordinator.verifyReceipt(
                family: family, model: "english", primaryRoot: modelsRoot) == true)

        try writeBytes(".DS_Store", in: assets, bytes: 4)
        #expect(
            ModelInstallCoordinator.verifyReceipt(
                family: family, model: "english", primaryRoot: modelsRoot) == true)
        try? FileManager.default.removeItem(at: root)
    }

    @Test("Receipt: stored outside hashed roots")
    func receiptLivesOutsideRoots() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let modelsRoot = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try writeMLModelC("Encoder.mlmodelc", in: modelsRoot, bytes: 100)

        let family = ModuleID(rawValue: "test")
        let roots = [ModelInstallCoordinator.makeRoot(label: "models", url: modelsRoot)]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "models", relativePath: "Encoder.mlmodelc", kind: "mlmodelc")
        ]
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: "m1", vendorIdentifier: "test",
            primaryRoot: modelsRoot, roots: roots, files: files, module: .tts)

        let receiptURL = ModelInstallCoordinator.receiptURL(
            family: family, model: "m1", primaryRoot: modelsRoot)
        let expected = modelsRoot.deletingLastPathComponent()
            .appendingPathComponent(".viky-receipts")
            .appendingPathComponent("test-m1.receipt")

        #expect(receiptURL.standardizedFileURL == expected.standardizedFileURL)
        #expect(receiptURL.path.hasSuffix(".receipt"))
        #expect(!receiptURL.path.contains(modelsRoot.path))
        #expect(FileManager.default.fileExists(atPath: receiptURL.path))
        try? FileManager.default.removeItem(at: root)
    }

    @Test("Receipt: removal + one-way loader agreement")
    func receiptRemovalOneWayAgreement() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let modelsRoot = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try writeMLModelC("Encoder.mlmodelc", in: modelsRoot, bytes: 100)

        let family = ModuleID(rawValue: "test")
        let roots = [ModelInstallCoordinator.makeRoot(label: "models", url: modelsRoot)]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "models", relativePath: "Encoder.mlmodelc", kind: "mlmodelc")
        ]
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: "m1", vendorIdentifier: "test",
            primaryRoot: modelsRoot, roots: roots, files: files, module: .tts)

        #expect(ModelInstallCoordinator.verifyReceipt(family: family, model: "m1", primaryRoot: modelsRoot) == true)

        ModelInstallCoordinator.removeReceipt(family: family, model: "m1", primaryRoot: modelsRoot)
        #expect(ModelInstallCoordinator.verifyReceipt(family: family, model: "m1", primaryRoot: modelsRoot) == false)
        try? FileManager.default.removeItem(at: root)
    }

    @Test("Receipt: multi-root verifies across roots")
    func multiRootVerification() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let modelRoot = root.appendingPathComponent("models")
        let tokenizerRoot = root.appendingPathComponent("tokenizers")
        try FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tokenizerRoot, withIntermediateDirectories: true)
        try writeMLModelC("Encoder.mlmodelc", in: modelRoot, bytes: 100)
        try writeJSON("tokenizer.json", in: tokenizerRoot, content: Data("{\"vocab\":{}}".utf8))

        let family = ModuleID(rawValue: "whisperkit")
        let roots = [
            ModelInstallCoordinator.makeRoot(label: "model", url: modelRoot),
            ModelInstallCoordinator.makeRoot(label: "tokenizer", url: tokenizerRoot),
        ]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model", relativePath: "Encoder.mlmodelc", kind: "mlmodelc"),
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "tokenizer", relativePath: "tokenizer.json", kind: "json"),
        ]
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: "argmaxinc/whisperkit-coreml|openai_whisper-small_216MB",
            vendorIdentifier: "argmaxinc/whisperkit-coreml",
            primaryRoot: modelRoot, roots: roots, files: files, module: .stt)

        let receiptURL = ModelInstallCoordinator.receiptURL(
            family: family, model: "argmaxinc/whisperkit-coreml|openai_whisper-small_216MB",
            primaryRoot: modelRoot)
        #expect(FileManager.default.fileExists(atPath: receiptURL.path))
        #expect(
            ModelInstallCoordinator.verifyReceipt(
                family: family,
                model: "argmaxinc/whisperkit-coreml|openai_whisper-small_216MB",
                primaryRoot: modelRoot) == true)

        try writeJSON("tokenizer.json", in: tokenizerRoot, content: Data("{\"changed\":true}".utf8))
        #expect(
            ModelInstallCoordinator.verifyReceipt(
                family: family,
                model: "argmaxinc/whisperkit-coreml|openai_whisper-small_216MB",
                primaryRoot: modelRoot) == false)
        try? FileManager.default.removeItem(at: root)
    }

    @Test("Receipt: multi-root receipt stored outside both roots")
    func multiRootReceiptLocation() async throws {
        let root = tempRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let modelRoot = root.appendingPathComponent("model-leaf")
        let tokenizerRoot = root.appendingPathComponent("tokenizer-leaf")
        try FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        try writeMLModelC("Encoder.mlmodelc", in: modelRoot, bytes: 100)

        let family = ModuleID(rawValue: "whisperkit")
        let roots = [
            ModelInstallCoordinator.makeRoot(label: "model", url: modelRoot),
            ModelInstallCoordinator.makeRoot(label: "tokenizer", url: tokenizerRoot),
        ]
        let files = [
            ModelInstallCoordinator.PreparedReceiptFile(
                rootLabel: "model", relativePath: "Encoder.mlmodelc", kind: "mlmodelc")
        ]
        try ModelInstallCoordinator.writeReceipt(
            family: family, model: "variant", vendorIdentifier: "repo",
            primaryRoot: modelRoot, roots: roots, files: files, module: .stt)

        let receiptURL = ModelInstallCoordinator.receiptURL(
            family: family, model: "variant", primaryRoot: modelRoot)
        #expect(!receiptURL.path.hasPrefix(modelRoot.path))
        #expect(!receiptURL.path.hasPrefix(tokenizerRoot.path))
        #expect(FileManager.default.fileExists(atPath: receiptURL.path))
        try? FileManager.default.removeItem(at: root)
    }
}

// MARK: - Progress emitter

@Suite("Progress: segment-mapped monotonic")
struct ProgressTests {

    @Test("Progress: never regresses across segments")
    func progressNeverRegresses() {
        let collector = ProgressCollector()
        let emitter = ModelInstallCoordinator.ProgressBar(
            boundaries: [0.0, 0.5, 0.9],
            emit: { progress in collector.append(progress.fraction ?? -1) }
        )

        emitter.emit(0.0, inSegment: 0)
        emitter.emit(0.5, inSegment: 0)
        emitter.emit(1.0, inSegment: 0)
        emitter.emit(0.0, inSegment: 1)
        emitter.emit(0.5, inSegment: 1)
        emitter.emit(1.0, inSegment: 1)
        emitter.finish()

        let fractions = collector.values
        #expect(fractions.count == 7)
        for i in 1..<fractions.count {
            #expect(fractions[i] >= fractions[i - 1])
        }
        #expect(fractions.last == 1.0)
        #expect(fractions.first == 0.0)
    }

    @Test("Progress: fraction-only frames have zero bytes")
    func fractionOnlyFramesHaveZeroBytes() {
        let progresses = ProgressCollector2()
        let emitter = ModelInstallCoordinator.ProgressBar(
            boundaries: [0.0, 1.0],
            emit: { progresses.append($0) }
        )

        emitter.emit(0.3, inSegment: 0)
        emitter.finish()

        let values = progresses.values
        for p in values {
            #expect(p.receivedBytes == 0)
            #expect(p.totalBytes == nil)
        }
        #expect(values.count == 2)
        #expect(values[0].fraction == 0.3)
        #expect(values[1].fraction == 1.0)
    }

    @Test("Progress: out-of-order segment emission stays monotonic")
    func progressMonotonicAcrossOutOfOrder() {
        let collector = ProgressCollector()
        let emitter = ModelInstallCoordinator.ProgressBar(
            boundaries: [0.0, 0.3, 0.6, 0.9],
            emit: { progress in collector.append(progress.fraction ?? -1) }
        )

        emitter.emit(1.0, inSegment: 0)
        emitter.emit(1.0, inSegment: 1)
        emitter.emit(0.5, inSegment: 2)
        emitter.finish()

        let fractions = collector.values
        for i in 1..<fractions.count {
            #expect(fractions[i] >= fractions[i - 1])
        }
        #expect(fractions == [0.3, 0.6, 0.75, 1.0])
    }
}
