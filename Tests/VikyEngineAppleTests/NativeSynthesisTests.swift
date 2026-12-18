import Foundation
import Testing
import VikyEngineAppleSupport
import VikyEngineCore

@testable import VikyEngineAppleFluidTTS
@testable import VikyEngineAppleTTSSupport

struct NativeSynthesisTests {
    @Test(.timeLimit(.minutes(1)))
    func everyLocalModelReportsItsMissingFilesThroughTheRawEntry() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let models: [(NativeSynthesis, String)] = [
            (.pocketTTS(directory: root, cache: PocketTTSModelCache()), "pockettts-model-missing"),
            (.kokoro(modelsDirectory: root, cache: KokoroModelCache()), "kokoro-model-missing"),
            (
                .supertonic3(modelsDirectory: root, language: "en", cache: Supertonic3ModelCache()),
                "supertonic-model-missing"
            ),
        ]
        for (model, code) in models {
            let failure = await #expect(throws: EngineFailure.self) {
                for try await _ in model.frames(TTSRequest(id: "speech", text: "hello")) {}
            }
            #expect(failure?.code == code)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingARawRequestEndsItsFrames() async throws {
        let model = NativeSynthesis.kokoro(
            modelsDirectory: URL(filePath: "/tmp/fixture-does-not-exist"), cache: KokoroModelCache())
        let frames = model.frames(TTSRequest(id: "speech", text: "hello"))
        await model.cancel("speech")
        for try await _ in frames { Issue.record("a cancelled request produced audio") }
    }

    @Test(.timeLimit(.minutes(1)))
    func cloningWithoutTheModelNamesItAndLeavesNoVoiceFile() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "sample.wav")
        let destination = root.appending(path: "voice.bin")
        try WAVCodec.wavData(from: [0.1, -0.1], sampleRate: 24_000).write(to: source)
        let cache = PocketTTSModelCache()

        for _ in 0..<2 {
            let failure = await #expect(throws: EngineFailure.self) {
                try await cache.clone(directory: root, source: source, destination: destination)
            }
            #expect(failure?.code == "pockettts-model-missing")
            await cache.unload()
        }
        #expect(FileManager.default.fileExists(atPath: destination.path) == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func workOnTheSharedManagerRunsOneAtATimeInOrder() async throws {
        let lease = SerialLease()
        let log = EventLog()
        let (cloneStarted, started) = AsyncStream<Void>.makeStream()
        let (cloneMayFinish, finish) = AsyncStream<Void>.makeStream()

        let clone = Task {
            try await lease.exclusively {
                started.finish()
                for await _ in cloneMayFinish {}
                await log.add("clone")
            }
        }
        for await _ in cloneStarted {}

        let withdrawn = Task { try await lease.exclusively { await log.add("withdrawn") } }
        withdrawn.cancel()
        await #expect(throws: CancellationError.self) { try await withdrawn.value }

        let unload = Task { await lease.afterCurrentWork { await log.add("unload") } }
        unload.cancel()
        finish.finish()
        try await clone.value
        await unload.value
        #expect(await log.entries == ["clone", "unload"])

        try await lease.exclusively { await log.add("synthesis") }
        #expect(await log.entries == ["clone", "unload", "synthesis"])
    }

    @Test func anEncodedContainerDecodesAtItsOwnRate() async throws {
        let bytes = WAVCodec.wavData(from: [0.5, -0.5, 0.25], sampleRate: 16_000)
        let chunk = try await NativeSynthesis.decode(container: bytes, fileExtension: "wav", source: "test")
        #expect(chunk.sampleRate == 16_000)
        #expect(chunk.samples.count == 3)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "native-speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private actor EventLog {
    private(set) var entries: [String] = []

    func add(_ entry: String) {
        entries.append(entry)
    }
}
