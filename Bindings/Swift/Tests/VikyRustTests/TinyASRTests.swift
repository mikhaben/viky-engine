import AVFoundation
import Foundation
import Testing
import VikyEngineAppleSTT
import VikyEngineAppleSupport
import VikyEngineCore
import VikyRustRecognition

struct TinyASRTests {
    @Test
    func missingPackDoesNotStartANativeDecode() async throws {
        let pack = try #require(TinyASRPack.catalog.first { $0.id == "en-ru-uk" })
        let engine = TinyASRSTTEngine(pack: pack, modelDirectory: URL(fileURLWithPath: "/nonexistent/tinyasr"))
        #expect(engine.capabilities.languages == ["en", "ru", "uk"])
        #expect(await engine.isAvailable() == false)
        do {
            try await engine.prepare()
            Issue.record("A missing pack should fail before inference")
        } catch {
            #expect(error.code == "stt-model-missing")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIKY_TINYASR_AUDIO"] != nil))
    func nativeTinyASRSmoke() async throws {
        let env = ProcessInfo.processInfo.environment
        let pack = try #require(TinyASRPack.catalog.first { $0.id == "en-ru-uk" })
        let directory = URL(fileURLWithPath: try #require(env["VIKY_TINYASR_MODEL_DIRECTORY"]))
        let audioURL = URL(fileURLWithPath: try #require(env["VIKY_TINYASR_AUDIO"]))
        let audio = try AVAudioFile(forReading: audioURL)
        #expect(audio.processingFormat.sampleRate == 16_000)
        #expect(audio.processingFormat.channelCount == 1)
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
        try audio.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        for language in [nil, "en"] as [String?] {
            let engine = TinyASRSTTEngine(
                pack: pack, modelDirectory: directory, hints: STTHintStore(STTHints(language: language)))
            #expect(await engine.isAvailable())
            try await engine.prepare()
            var results: [STTResult] = []
            for try await update in engine.transcribe(.samples(samples, sampleRate: 16_000)) {
                results.append(update)
            }
            #expect(results.count == 1)
            let result = try #require(results.last)
            #expect(result.state == .final)
            #expect(result.language == "en")
            let words = Set(result.text.lowercased().split { !$0.isLetter }.map(String.init))
            #expect(words.isSuperset(of: ["fox", "dog", "cloud"]), "Recognized \(result.text)")
            let timings = try #require(result.words)
            #expect(timings.contains { $0.end > $0.start })
            #expect(timings.allSatisfy { $0.start >= 0 && $0.end >= $0.start })
        }
        await TinyASRSTTEngine.unload(in: directory)
    }
}
