import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleFluidTTS
@testable import VikyEngineAppleSupport

@Suite(.timeLimit(.minutes(1)))
struct ModelInstallDrainTests {
    @Test(arguments: [true, false])
    func aCancelledInstallIsDrainedOnlyAfterItsWriterExits(cancelsAfterStart: Bool) async {
        let drain = ModelInstallDrain()
        let gate = WriterGate()
        let stream = drain.observe {
            ModelInstallCoordinator.installStream { _ in
                await gate.write()
            }
        }
        if cancelsAfterStart { await gate.waitUntilStarted() }
        let consumer = Task { for try await _ in stream {} }
        consumer.cancel()
        _ = await consumer.result

        let waiting = Task {
            await drain.wait()
            return await gate.hasExited
        }
        await gate.waitUntilStarted()
        #expect(await gate.hasExited == false)
        await gate.open()
        #expect(await waiting.value)
    }

    @Test func aDrainWithoutAWriterReturnsAtOnce() async {
        await ModelInstallDrain().wait()
    }

    @Test func anUnfinishedInstallIsNotInstalledEvenWhenEveryModelFolderExists() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "unfinished-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let modelsDirectory = root.appending(path: "fluidaudio")
        let directory = PocketTTSModelCache.resolvedModelDirectory(for: modelsDirectory)
        for file in PocketTTSModelCache.requiredFiles {
            try FileManager.default.createDirectory(
                at: directory.appending(path: file), withIntermediateDirectories: true)
        }
        let provisioner = PocketTTSProvisioner(modelsDirectory: modelsDirectory)
        let receipt = ModelReceiptLocation(
            family: provisioner.family, model: "english", primaryRoot: modelsDirectory)
        #expect(await provisioner.isInstalled(model: "english"))

        try receipt.markUnfinishedInstall(module: .tts)

        #expect(await provisioner.isInstalled(model: "english") == false)
        #expect(receipt.isVerified == false)
        #expect(await receipt.loaderAcceptsUnfinishedInstall(of: provisioner, model: "english"))
        let url = ModelInstallCoordinator.receiptURL(
            family: provisioner.family, model: "english", primaryRoot: modelsDirectory)
        let stored = try JSONDecoder().decode(ModelInstallCoordinator.Receipt.self, from: Data(contentsOf: url))
        #expect(stored.formatVersion == 1)
        #expect(stored.modelID == "english")

        try await provisioner.remove(model: "english")
        #expect(FileManager.default.fileExists(atPath: url.path) == false)
        #expect(FileManager.default.fileExists(atPath: directory.path) == false)
    }
}

private actor WriterGate {
    private(set) var hasExited = false
    private var isStarted = false
    private var isOpen = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var writer: CheckedContinuation<Void, Never>?

    func write() async {
        isStarted = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters = []
        if isOpen == false { await withCheckedContinuation { writer = $0 } }
        hasExited = true
    }

    func waitUntilStarted() async {
        if isStarted == false { await withCheckedContinuation { startWaiters.append($0) } }
    }

    func open() {
        isOpen = true
        writer?.resume()
        writer = nil
    }
}
