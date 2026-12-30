import Foundation
import Testing
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

@testable import VikyEngineAppleCohereMetalSTT

struct CohereNanoTests {
    @Test
    func nativeRecognizerRejectsInvalidInputBeforeLoading() async {
        let recognizer = NativeRecognizer.cohereNano(modelDirectory: URL(fileURLWithPath: "/nonexistent/cohere-nano"))
        let invalidRate = await #expect(throws: EngineFailure.self) {
            try await recognizer.decode(samples: [], sampleRate: .nan, language: nil)
        }
        #expect(invalidRate?.code == "stt-sample-rate-mismatch")
        let unsupportedPrompt = await #expect(throws: EngineFailure.self) {
            try await recognizer.decode(samples: [], sampleRate: 16_000, language: nil, prompt: "technical vocabulary")
        }
        #expect(unsupportedPrompt?.code == "stt-prompt-unsupported")
        let unsupportedLanguage = await #expect(throws: EngineFailure.self) {
            try await recognizer.decode(samples: [], sampleRate: 16_000, language: "uk")
        }
        #expect(unsupportedLanguage?.code == "stt-language-unsupported")
    }

    @Test
    func longAutoDecodeCutsAtSilenceAndOffsetsWordTimes() throws {
        let sampleRate = 16_000
        var audio = [Float](repeating: 0.1, count: 40 * sampleRate)
        let pause = 32 * sampleRate..<33 * sampleRate
        audio.replaceSubrange(pause, with: [Float](repeating: 0, count: pause.count))
        var lengths: [Int] = []
        let result = try CohereNanoRecognition.decode(audio, language: nil) { chunk, code in
            #expect(code == "auto")
            lengths.append(chunk.count)
            let word = lengths.count == 1 ? "first" : "last"
            return (word, [NativeWord(text: word, startSeconds: 1, endSeconds: 2)])
        }
        #expect(lengths.count == 2)
        let first = try #require(lengths.first)
        #expect(pause.contains(first))
        #expect(lengths.reduce(0, +) == audio.count)
        #expect(result.language == nil)
        #expect(result.text == "first last")
        let offset = Double(first) / Double(sampleRate)
        #expect(result.words?.last == NativeWord(text: "last", startSeconds: 1 + offset, endSeconds: 2 + offset))
    }

    @Test
    func cancelledDecodeStopsAfterActiveWindow() async {
        let calls = await Task {
            var calls = 0
            let audio = [Float](repeating: 0, count: 40 * 16_000)
            #expect(throws: CancellationError.self) {
                try CohereNanoRecognition.decode(audio, language: "pl") { _, code in
                    #expect(code == "pl")
                    calls += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    return ("fragment", [])
                }
            }
            return calls
        }.value
        #expect(calls == 1)
    }

    @Test(.enabled(if: CohereNanoProvisioner.isSupported))
    func corruptDownloadCannotPublishOrHoldTheInstallLease() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("nano")
        let provisioner = CohereNanoProvisioner(modelsDirectory: directory) { source, destination, progress in
            #expect(source.path.hasSuffix("/23e893b49131b5ae536cc4179c9bd5973936d95e/index.json"))
            let corrupt = Data(repeating: 0, count: 93_690)
            try corrupt.write(to: destination)
            progress(Int64(corrupt.count))
        }
        #expect(try await provisioner.requiredBytes(model: "q8q4") == 485_747_865)
        for _ in 0..<2 {
            let error = await #expect(throws: EngineFailure.self) {
                for try await _ in provisioner.install(model: "q8q4") {}
            }
            #expect(error?.code == "model-corrupt")
            #expect(error?.message.contains("index.json") == true)
            #expect(await provisioner.isInstalled(model: "q8q4") == false)
            #expect(STTModelAccess.isInUse(directory) == false)
            #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
        }
    }

    @Test
    func removalRejectsAnActiveModelLease() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let provisioner = CohereNanoProvisioner(modelsDirectory: directory)
        let use = try STTModelAccess.beginOperation(in: directory)
        defer { use.finish() }

        let busy = await #expect(throws: EngineFailure.self) { try await provisioner.remove(model: "q8q4") }
        #expect(busy?.code == "model-operation-in-use")
        #expect(FileManager.default.fileExists(atPath: directory.path))

        use.finish()
        try await provisioner.remove(model: "q8q4")
        #expect(FileManager.default.fileExists(atPath: directory.path) == false)
    }
}
