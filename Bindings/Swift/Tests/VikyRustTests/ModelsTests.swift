import Foundation
import Testing
import VikyEngineAppleSupport
import VikyEngineCore
import VikyRust

@Suite(.timeLimit(.minutes(1)))
struct ModelsTests {
    @Test func concurrentInstallsShareOneTransferAndOneCallerMayLeave() async throws {
        let fixture = try StagedFixture()
        defer { fixture.delete() }
        let coordinator = try RustModelCoordinator()
        let leaving = Task { try await fractions(of: coordinator.install(fixture.model)) }
        await fixture.script.waitForTransfers(1)
        var staying = coordinator.install(fixture.model).makeAsyncIterator()
        let joined = try await staying.next()
        #expect(joined != nil)

        leaving.cancel()
        _ = await leaving.result
        await fixture.script.open()
        var last = joined?.fraction
        while let progress = try await staying.next() { last = progress.fraction }

        #expect(last == 1)
        #expect(await fixture.script.transfers == 1)
        #expect(await coordinator.isInstalled(fixture.model))
    }

    @Test func removalRightAfterCancellingWaitsForTheNativeWriter() async throws {
        let fixture = try StagedFixture()
        defer { fixture.delete() }
        let coordinator = try RustModelCoordinator()
        let install = Task { try await fractions(of: coordinator.install(fixture.model)) }
        await fixture.script.waitForTransfers(1)
        install.cancel()
        _ = await install.result

        let removal = Task {
            try await coordinator.remove(fixture.model)
            return await fixture.script.finishedTransfers
        }
        for _ in 0..<100 { await Task.yield() }
        #expect(await fixture.script.finishedTransfers == 0)
        await fixture.script.open()

        #expect(try await removal.value == 1)
        #expect(FileManager.default.fileExists(atPath: fixture.model.directory.path) == false)
        #expect(await coordinator.isInstalled(fixture.model) == false)
    }

    @Test(arguments: [0, 1, 2, 4, 8, 16])
    func removalAfterCancellingDuringAdmissionIsNeverRefused(stepsBeforeCancelling: Int) async throws {
        let fixture = try StagedFixture()
        defer { fixture.delete() }
        await fixture.script.open()
        let coordinator = try RustModelCoordinator()
        for _ in 0..<20 {
            let install = Task { try await fractions(of: coordinator.install(fixture.model)) }
            for _ in 0..<stepsBeforeCancelling { await Task.yield() }
            install.cancel()
            _ = await install.result
            #expect(await failureCode { try await coordinator.remove(fixture.model) } == nil)
            #expect(await fixture.script.finishedTransfers == fixture.script.transfers)
            #expect(await coordinator.isInstalled(fixture.model) == false)
        }
    }

    @Test func aVerifiedModelIsNotDownloadedAgain() async throws {
        let fixture = try StagedFixture()
        defer { fixture.delete() }
        await fixture.script.open()
        let coordinator = try RustModelCoordinator()
        _ = try await fractions(of: coordinator.install(fixture.model))
        let repeated = try await fractions(of: coordinator.install(fixture.model))
        #expect(repeated == [1])
        #expect(await fixture.script.transfers == 1)
    }

    @Test func aLeaseBlocksRemovalAndEvictionUntilTheLastReaderLeaves() async throws {
        let fixture = try await StagedFixture.installed()
        defer { fixture.delete() }
        let coordinator = try RustModelCoordinator()
        let synthesis = try await coordinator.acquire(fixture.model)
        let clone = try await coordinator.acquire(fixture.model)
        synthesis.release()
        synthesis.release()

        #expect(await failureCode { try await coordinator.remove(fixture.model) } == "model-operation-in-use")
        let eviction = await failureCode {
            try await coordinator.unload(fixture.model) { Issue.record("evicted a model in use") }
        }
        #expect(eviction == "model-operation-in-use")
        #expect(await coordinator.isInstalled(fixture.model))

        clone.release()
        try await coordinator.remove(fixture.model)
        #expect(await coordinator.isInstalled(fixture.model) == false)
    }

    @Test func anOperationThatThrowsReturnsItsLease() async throws {
        let fixture = try await StagedFixture.installed()
        defer { fixture.delete() }
        let coordinator = try RustModelCoordinator()
        await #expect(throws: CancellationError.self) {
            try await coordinator.withModel(fixture.model) { throw CancellationError() }
        }
        try await coordinator.remove(fixture.model)
    }

    @Test func aReaderWaitsForAnEvictionInProgress() async throws {
        let fixture = try await StagedFixture.installed()
        defer { fixture.delete() }
        let coordinator = try RustModelCoordinator()
        let log = OrderLog()
        let eviction = Gate()
        let unloading = Task {
            try await coordinator.unload(fixture.model) {
                await eviction.hold()
                await log.append("evicted")
            }
        }
        await eviction.waitUntilHeld()
        let reading = Task {
            let lease = try await coordinator.acquire(fixture.model)
            await log.append("acquired")
            lease.release()
        }
        for _ in 0..<100 { await Task.yield() }
        await eviction.open()
        try await unloading.value
        try await reading.value
        #expect(await log.entries == ["evicted", "acquired"])
    }

    @Test func anInterruptedInstallIsRefusedUntilARetryCompletes() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let provisioner = InPlaceProvisioner(root: root, outcomes: [.stopsAfterWriting, .completes])
        let model = provisioner.managed
        let coordinator = try RustModelCoordinator()

        #expect(
            await failureCode { _ = try await fractions(of: coordinator.install(model)) } == "model-download-failed")
        #expect(await provisioner.isInstalled(model: model.model))
        #expect(await coordinator.isInstalled(model) == false)

        let restarted = try RustModelCoordinator()
        #expect(await failureCode { _ = try await restarted.acquire(model) } == "model-install-unfinished")
        _ = try await fractions(of: restarted.install(model))
        #expect(await restarted.isInstalled(model))
        try await restarted.acquire(model).release()
    }

    @Test func aFailedReinstallKeepsAWorkingModelWithoutAReceipt() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let provisioner = InPlaceProvisioner(root: root, outcomes: [.stopsBeforeWriting])
        let model = provisioner.managed
        try provisioner.write()
        let coordinator = try RustModelCoordinator()

        #expect(
            await failureCode { _ = try await fractions(of: coordinator.install(model)) } == "model-download-failed")
        #expect(await coordinator.isInstalled(model))
        try await coordinator.acquire(model).release()
    }
}

struct StagedFixture: Sendable {
    let root: URL
    fileprivate let script = TransferScript()
    let model: ManagedModel

    init() throws {
        root = temporaryRoot()
        let payload = Data("GGUF synthetic fixture for viky\n".utf8)
        let source = try #require(URL(string: "https://example.invalid/fixture.gguf"))
        let artifact = GGUFModelArtifact(
            id: "fixture-q4", sourceURL: source, fileName: "fixture.gguf", byteCount: 32,
            sha256: "559c663b87544019f0f3f84950033194c0584f4e600e28021f792bc96569372d")
        let script = script
        let provisioner = GGUFModelProvisioner(artifacts: [artifact], root: root) { _, destination, received in
            await script.transferStarted()
            received(8)
            await script.hold()
            try payload.write(to: destination)
            await script.transferFinished()
        }
        let directory = root.appending(path: artifact.id)
        model = ManagedModel(
            provisioner: provisioner, model: artifact.id, module: .session, directory: directory,
            receiptRoot: directory)
    }

    static func installed() async throws -> Self {
        let fixture = try Self()
        await fixture.script.open()
        for try await _ in fixture.model.provisioner.install(model: fixture.model.model) {}
        return fixture
    }

    func delete() {
        try? FileManager.default.removeItem(at: root)
    }
}

private struct InPlaceProvisioner: ModelProvisioner {
    enum Outcome {
        case completes
        case stopsAfterWriting
        case stopsBeforeWriting
    }

    let family = ModuleID(rawValue: "fixture")
    let root: URL
    private let outcomes: OutcomeQueue

    init(root: URL, outcomes: [Outcome]) {
        self.root = root
        self.outcomes = OutcomeQueue(outcomes)
    }

    var managed: ManagedModel {
        ManagedModel(provisioner: self, model: "v1", module: .tts, directory: directory, receiptRoot: models)
    }

    private var models: URL { root.appending(path: "models") }
    private var directory: URL { models.appending(path: "fixture-v1") }
    private var weights: URL { directory.appending(path: "weights.bin") }

    func write() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: weights)
    }

    func isInstalled(model: String) async -> Bool {
        FileManager.default.fileExists(atPath: weights.path)
    }

    func requiredBytes(model: String) async throws(EngineFailure) -> Int64 { 7 }

    func install(model: String) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    let outcome = await outcomes.next()
                    if outcome == .stopsBeforeWriting { throw CocoaError(.fileReadCorruptFile) }
                    try write()
                    if outcome == .stopsAfterWriting { throw CocoaError(.fileReadCorruptFile) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    func remove(model: String) async throws(EngineFailure) {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            throw EngineFailure(module: .tts, kind: .recoverable, code: "model-remove-failed", message: "\(error)")
        }
    }
}

private actor OutcomeQueue {
    private var outcomes: [InPlaceProvisioner.Outcome]

    init(_ outcomes: [InPlaceProvisioner.Outcome]) {
        self.outcomes = outcomes
    }

    func next() -> InPlaceProvisioner.Outcome {
        outcomes.removeFirst()
    }
}

private actor TransferScript {
    private(set) var transfers = 0
    private(set) var finishedTransfers = 0
    private let gate = Gate()

    func transferStarted() { transfers += 1 }

    func transferFinished() { finishedTransfers += 1 }

    func hold() async { await gate.hold() }

    func open() async { await gate.open() }

    func waitForTransfers(_ count: Int) async {
        while transfers < count { await Task.yield() }
    }
}

private actor Gate {
    private var isOpen = false
    private var isHeld = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        isHeld = true
        if isOpen == false { await withCheckedContinuation { held.append($0) } }
    }

    func open() {
        isOpen = true
        for continuation in held { continuation.resume() }
        held = []
    }

    func waitUntilHeld() async {
        while isHeld == false { await Task.yield() }
    }
}

private actor OrderLog {
    private(set) var entries: [String] = []

    func append(_ entry: String) { entries.append(entry) }
}

private func temporaryRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "viky-models-\(UUID().uuidString)")
}

private func fractions(of stream: AsyncThrowingStream<ModelInstallProgress, Error>) async throws -> [Double] {
    var fractions: [Double] = []
    for try await progress in stream { fractions.append(progress.fraction ?? 0) }
    return fractions
}

private func failureCode(_ operation: () async throws -> Void) async -> String? {
    do {
        try await operation()
        return nil
    } catch let failure as EngineFailure {
        return failure.code
    } catch {
        return "\(error)"
    }
}
