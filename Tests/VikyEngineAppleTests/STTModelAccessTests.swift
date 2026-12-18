import FluidAudio
import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleFluidSTT
@testable import VikyEngineAppleSupport
@testable import VikyEngineAppleWhisperSTT

@Suite(.serialized, .timeLimit(.minutes(1)))
struct STTModelAccessTests {
    @Test func realSingleEntryLoaderKeepsOwnershipAcrossJoinersCancellationAndUnload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "load-use-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SingleEntryCache<Int>()
        let gate = AccessGate()
        let first = Task {
            try await cache.value(for: root.path, operationDirectory: root) {
                await gate.hold()
                return 42
            }
        }
        await gate.waitUntilStarted()
        let second = Task {
            try await cache.value(for: root.path, operationDirectory: root) {
                Issue.record("Joined load ran twice")
                return 0
            }
        }
        while await cache.joinCount == 0 { await Task.yield() }
        first.cancel()
        await cache.unload()
        #expect(STTModelAccess.isInUse(root))
        #expect(throws: EngineFailure.self) { try STTModelAccess.beginRemoval(in: root) }
        await gate.release()
        _ = try? await first.value
        _ = try? await second.value
        #expect(!STTModelAccess.isInUse(root))
        let removal = try STTModelAccess.beginRemoval(in: root)
        removal.finish()
        removal.finish()
        #expect(!STTModelAccess.isInUse(root))
    }

    @Test func realWhisperInferenceOwnerKeepsExclusionWhenCancelledAndUnloaded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "whisper-use-\(UUID().uuidString)")
        let cache = WhisperKitModelCache()
        let gate = AccessGate()
        let work = Task {
            try await cache.serialized(modelFolder: root) {
                await gate.hold()
                return 1
            }
        }
        await gate.waitUntilStarted()
        work.cancel()
        await cache.unload()
        #expect(STTModelAccess.isInUse(root))
        #expect(throws: EngineFailure.self) { try STTModelAccess.beginRemoval(in: root) }
        await gate.release()
        _ = try? await work.value
        #expect(!STTModelAccess.isInUse(root))
    }

    @Test(arguments: ["whisper", "parakeet", "cohere"])
    func actualRemoversAndInstallersRespectBothAdmissionOrderings(family: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "family-use-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let provisioner: any ModelProvisioner
        let directory: URL
        let model: String
        switch family {
        case "whisper":
            let value = WhisperKitProvisioner(downloadBase: root, tokenizerBase: root)
            provisioner = value
            model = "operator/repo|variant"
            directory = value.modelDirectory(for: model)
        case "parakeet":
            let alias = root.appending(path: "alias")
            provisioner = ParakeetProvisioner(modelsDirectory: alias)
            model = "v3"
            directory = ParakeetModelCache.resolvedModelDirectory(for: alias)
        default:
            provisioner = CohereProvisioner(modelsDirectory: root)
            model = "q8"
            directory = root.appending(path: Repo.cohereTranscribeCoreml.folderName)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appending(path: "owned.bin")
        try Data([1]).write(to: marker)
        let operation = try STTModelAccess.beginOperation(in: directory)
        do {
            try await provisioner.remove(model: model)
            Issue.record("Removed an admitted model")
        } catch { #expect(error.code == "model-operation-in-use") }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        operation.finish()
        let removal = try STTModelAccess.beginRemoval(in: directory)
        #expect(throws: EngineFailure.self) { try STTModelAccess.beginOperation(in: directory) }
        do {
            for try await _ in provisioner.install(model: model) {}
            Issue.record("Install entered while removal was reserved")
        } catch { #expect((error as? EngineFailure)?.code == "model-removal-in-progress") }
        removal.finish()
        try await provisioner.remove(model: model)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(!STTModelAccess.isInUse(directory))
    }

    @Test func activeInstallRejectsRemovalUntilItsActualRecorderCompletes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "install-use-\(UUID().uuidString)")
        let alias = root.appending(path: "alias")
        let directory = ParakeetModelCache.resolvedModelDirectory(for: alias)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = AccessGate()
        let provisioner = ParakeetProvisioner(
            modelsDirectory: alias,
            recorders: .init(download: { _, _, _ in
                await gate.hold()
                throw CocoaError(.fileReadCorruptFile)
            }))
        let install = Task { do { for try await _ in provisioner.install(model: "v3") {} } catch {} }
        await gate.waitUntilStarted()
        do {
            try await provisioner.remove(model: "v3")
            Issue.record("Removed during active install")
        } catch { #expect(error.code == "model-operation-in-use") }
        #expect(FileManager.default.fileExists(atPath: directory.path))
        await gate.release()
        await install.value
        #expect(!STTModelAccess.isInUse(directory))
        try await provisioner.remove(model: "v3")
    }

    @Test func symlinkAliasesAndFailureReleaseUseTheSameAtomicBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "alias-use-\(UUID().uuidString)")
        let actual = root.appending(path: "model")
        let alias = root.appending(path: "alias")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: actual)
        defer { try? FileManager.default.removeItem(at: root) }
        let use = try STTModelAccess.beginOperation(in: alias)
        #expect(throws: EngineFailure.self) { try STTModelAccess.beginRemoval(in: actual) }
        use.finish()
        do {
            let removal = try STTModelAccess.beginRemoval(in: actual)
            defer { removal.finish() }
            try ModelProvisionerRemoval.remove(
                actual, module: .stt, removeItem: { _ in throw CocoaError(.fileWriteNoPermission) })
            Issue.record("Injected removal failure did not throw")
        } catch { #expect(error.code == "model-remove-failed") }
        let retry = try STTModelAccess.beginOperation(in: alias)
        retry.finish()
        #expect(!STTModelAccess.isInUse(actual))
    }
}

private actor AccessGate {
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var startWaiter: CheckedContinuation<Void, Never>?
    func hold() async {
        await withCheckedContinuation {
            waiter = $0
            started = true
            startWaiter?.resume()
            startWaiter = nil
        }
    }
    func waitUntilStarted() async { if !started { await withCheckedContinuation { startWaiter = $0 } } }
    func release() {
        waiter?.resume()
        waiter = nil
    }
}
