import Foundation
import VikyEngineAppleSTT
import VikyEngineAppleSupport
import VikyEngineAppleTTS
import VikyEngineCore
import VikyRust

@Sendable func runModels() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "viky-probe-models-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let coordinator = try RustModelCoordinator()
    try await checkStagedInstall(coordinator, root: root.appending(path: "text"))
    try await checkWhisperPaths(coordinator, root: root.appending(path: "whisper"))
    try await checkSharedVoiceModel(coordinator, root: root.appending(path: "fluidaudio"))
    try await checkUnfinishedVoiceModel(coordinator, root: root.appending(path: "interrupted"))
}

private func checkStagedInstall(_ coordinator: RustModelCoordinator, root: URL) async throws {
    let payload = Data("GGUF synthetic fixture for viky\n".utf8)
    guard let source = URL(string: "https://example.invalid/fixture.gguf") else {
        throw ProbeFailure(description: "cannot form the synthetic model URL")
    }
    let artifact = GGUFModelArtifact(
        id: "fixture-q4", sourceURL: source, fileName: "fixture.gguf", byteCount: 32,
        sha256: "559c663b87544019f0f3f84950033194c0584f4e600e28021f792bc96569372d")
    let transfers = TransferControl()
    let provisioner = GGUFModelProvisioner(artifacts: [artifact], root: root) { _, destination, received in
        await transfers.begin()
        received(8)
        await transfers.hold()
        try payload.write(to: destination)
    }
    let directory = root.appending(path: artifact.id)
    let model = ManagedModel(
        provisioner: provisioner, model: artifact.id, module: .session, directory: directory, receiptRoot: directory)

    let cancelled = Task { try await consume(coordinator.install(model)) }
    await transfers.waitForBegins(1)
    cancelled.cancel()
    _ = await cancelled.result
    let retry = Task { try await consume(coordinator.install(model)) }
    let joined = Task { try await consume(coordinator.install(model)) }
    await transfers.open()
    try await retry.value
    try await joined.value
    let begins = await transfers.begins
    try expect(begins == 2, "one cancelled and two concurrent installs began \(begins) transfers instead of 2")
    try expect(await coordinator.isInstalled(model), "the staged model did not verify after its retry")
    try expect(
        await provisioner.isInstalled(model: model.model), "the v1 provisioner cannot reopen the installed model")
    try await coordinator.remove(model)
    let remains = FileManager.default.fileExists(atPath: directory.path)
    try expect(remains == false, "removal left the staged model folder behind")
    print("scenario=models case=staged transfers=\(begins) removed=true")
}

private func checkWhisperPaths(_ coordinator: RustModelCoordinator, root: URL) async throws {
    let provisioner = WhisperKitProvisioner(downloadBase: root, tokenizerBase: root)
    for id in ["openai_whisper-small_216MB", "fixture-org/whisper-custom|custom-variant"] {
        let directory = provisioner.modelDirectory(for: id)
        try makeFolders(["MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"], in: directory)
        let model = ManagedModel(
            provisioner: provisioner, model: id, module: .stt, directory: directory, receiptRoot: root,
            receiptID: directory.standardizedFileURL.path)
        try expect(await coordinator.isInstalled(model), "the receiptless folder for \(id) was not recognized")
        let lease = try await coordinator.acquire(model)
        try await expectFailure("model-operation-in-use", "removing \(id) in use") {
            try await coordinator.remove(model)
        }
        lease.release()
        try await coordinator.remove(model)
        try expect(await coordinator.isInstalled(model) == false, "\(id) survived its removal")
    }
    print("scenario=models case=whisper curated=true custom=true")
}

private func checkSharedVoiceModel(_ coordinator: RustModelCoordinator, root: URL) async throws {
    let model = pocketModel(root: root)
    try makeFolders(Array(PocketTTSModelCache.requiredFiles), in: model.directory)
    let synthesis = try await coordinator.acquire(model)
    try await coordinator.withModel(model) {
        try await expectFailure("model-operation-in-use", "evicting a shared voice model") {
            try await coordinator.unload(model) {}
        }
    }
    try await expectFailure("model-operation-in-use", "removing a voice model during synthesis") {
        try await coordinator.remove(model)
    }
    synthesis.release()
    let evictions = TransferControl()
    try await coordinator.unload(model) { await evictions.begin() }
    try expect(await evictions.begins == 1, "an idle voice model was not evicted under memory pressure")
    try expect(await coordinator.isInstalled(model), "eviction removed the voice model from disk")
    try await coordinator.remove(model)
    print("scenario=models case=voice shared=true evicted=true removed=true")
}

private func checkUnfinishedVoiceModel(_ coordinator: RustModelCoordinator, root: URL) async throws {
    let model = pocketModel(root: root)
    try makeFolders(Array(PocketTTSModelCache.requiredFiles), in: model.directory)
    try ModelReceiptLocation(family: model.provisioner.family, model: model.model, primaryRoot: root)
        .markUnfinishedInstall(module: .tts)
    try expect(
        await model.provisioner.isInstalled(model: model.model) == false,
        "the v1 provisioner accepts an interrupted voice model")
    try await expectFailure("model-install-unfinished", "opening an interrupted voice model") {
        _ = try await coordinator.acquire(model)
    }
    try await coordinator.remove(model)
    print("scenario=models case=interrupted accepted=false")
}

private func pocketModel(root: URL) -> ManagedModel {
    ManagedModel(
        provisioner: PocketTTSProvisioner(modelsDirectory: root), model: "english", module: .tts,
        directory: PocketTTSModelCache.resolvedModelDirectory(for: root), receiptRoot: root)
}

private func makeFolders(_ names: [String], in directory: URL) throws {
    for name in names {
        try FileManager.default.createDirectory(
            at: directory.appending(path: name), withIntermediateDirectories: true)
    }
}

private func consume(_ stream: AsyncThrowingStream<ModelInstallProgress, Error>) async throws {
    for try await _ in stream {}
}

private func expectFailure(
    _ code: String, _ attempt: String, _ operation: () async throws -> Void
) async throws {
    do {
        try await operation()
    } catch let failure as EngineFailure {
        try expect(failure.code == code, "\(attempt) failed with \(failure.code) instead of \(code)")
        return
    }
    throw ProbeFailure(description: "\(attempt) succeeded instead of failing with \(code)")
}

private actor TransferControl {
    private(set) var begins = 0
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func begin() { begins += 1 }

    func hold() async {
        if isOpen == false { await withCheckedContinuation { held.append($0) } }
    }

    func open() {
        isOpen = true
        for continuation in held { continuation.resume() }
        held = []
    }

    func waitForBegins(_ count: Int) async {
        while begins < count { await Task.yield() }
    }
}
