import AVFoundation
import Foundation
import Testing
import VikyEngineAppleCohereMetalSTT
import VikyEngineAppleSTTSupport
import VikyEngineCore

struct CohereNanoRealModelTests {
    private static let environment = ProcessInfo.processInfo.environment
    private static let modelKey = "VIKY_COHERE_NANO_MODEL_DIRECTORY"
    private static let audioKey = "VIKY_COHERE_NANO_AUDIO"

    @Test(
        .enabled(if: environment[modelKey] != nil || environment[audioKey] != nil),
        .timeLimit(.minutes(1))
    )
    func realMetalDecodeReturnsShortAutoAndLongExplicitWordTimings() async throws {
        try #require(CohereNanoProvisioner.isSupported)
        let modelDirectory = URL(fileURLWithPath: try #require(Self.environment[Self.modelKey]))
        let audioURL = URL(fileURLWithPath: try #require(Self.environment[Self.audioKey]))
        let sampleRate: Double = 16_000
        let file = try AVAudioFile(forReading: audioURL)
        try #require(file.processingFormat.sampleRate == sampleRate)
        try #require(file.processingFormat.channelCount == 1)
        let frameCount = try #require(AVAudioFrameCount(exactly: file.length))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        try #require(samples.count < 30 * Int(sampleRate))

        let hints = STTHintStore(STTHints(terms: ["CLOUD"]))
        let engine = CohereNanoSTTEngine(modelDirectory: modelDirectory, hints: hints)
        #expect(await engine.isAvailable())
        try await engine.prepare()
        var results = engine.transcribe(.samples(samples, sampleRate: sampleRate)).makeAsyncIterator()
        let short = try #require(try await results.next())
        #expect(try await results.next() == nil)
        #expect(short.state == .final)
        #expect(short.language == nil)
        #expect(short.text.contains("CLOUD"))
        #expect(Self.tokens(in: short.text).isSuperset(of: ["fox", "dog", "cloud"]))
        let shortWords = try #require(short.words)
        #expect(shortWords.count >= 3)
        let duration = Double(samples.count) / sampleRate
        #expect(shortWords.allSatisfy { 0 <= $0.start && $0.start < $0.end && $0.end <= duration })

        let secondStart = 36 * Int(sampleRate)
        let longAudio = samples + [Float](repeating: 0, count: secondStart - samples.count) + samples
        let recognizer = NativeRecognizer.cohereNano(modelDirectory: modelDirectory)
        let long = try await recognizer.decode(samples: longAudio, sampleRate: sampleRate, language: "en")
        #expect(long.language == "en")
        #expect(Self.tokens(in: long.text).isSuperset(of: ["fox", "dog", "cloud"]))
        let words = try #require(long.words)
        #expect(words.contains { $0.confidence != nil })
        let foxes = words.filter { Self.tokens(in: $0.text).contains("fox") }
        #expect(foxes.count == 2)
        #expect(foxes.first.map { $0.startSeconds < Double(samples.count) / sampleRate } == true)
        #expect(foxes.last.map { $0.startSeconds >= Double(secondStart) / sampleRate } == true)
        #expect(zip(words, words.dropFirst()).allSatisfy { $0.startSeconds <= $1.startSeconds })
        await CohereNanoModelCache.shared.unload()
    }

    private static func tokens(in text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter }.map(String.init))
    }
}
