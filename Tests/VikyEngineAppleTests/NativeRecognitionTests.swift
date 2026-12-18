import Foundation
import Testing
import VikyEngineCore
import WhisperKit

import struct FluidAudio.TokenTiming

@testable import VikyEngineAppleFluidSTT
@testable import VikyEngineAppleSTT
@testable import VikyEngineAppleSTTSupport
@testable import VikyEngineAppleWhisperSTT

struct NativeRecognitionTests {
    private static let absent = FileManager.default.temporaryDirectory.appending(
        path: "absent-model-\(UUID().uuidString)")
    private static let parakeet = NativeRecognition(model: .parakeet(modelsDirectory: absent.appending(path: "v3")))
    private static let whisper = NativeRecognition(model: .whisperKit(modelFolder: absent, tokenizerFolder: nil))
    private static let cohere = NativeRecognition(model: .cohere(modelDirectory: absent))

    private static func failureCode(
        _ recognition: NativeRecognition, sampleRate: Double = 16_000, language: String? = "en",
        prompt: String? = nil
    ) async -> String? {
        do {
            _ = try await recognition.decode(
                samples: [Float](repeating: 0.1, count: 16_000), sampleRate: sampleRate, language: language,
                prompt: prompt)
            return nil
        } catch {
            return (error as? EngineFailure)?.code
        }
    }

    @Test(arguments: [NativeRecognitionTests.parakeet, NativeRecognitionTests.whisper, NativeRecognitionTests.cohere])
    func audioAtAnotherRateIsRefusedBeforeTheModelLoads(_ recognition: NativeRecognition) async {
        #expect(await Self.failureCode(recognition, sampleRate: 48_000) == "stt-sample-rate-mismatch")
    }

    @Test(arguments: [NativeRecognitionTests.parakeet, NativeRecognitionTests.whisper, NativeRecognitionTests.cohere])
    func aMissingModelIsUnavailableAndFailsThroughTheDecode(_ recognition: NativeRecognition) async {
        #expect(recognition.isAvailable() == false)
        let code = await Self.failureCode(recognition)
        #expect(code != nil)
        #expect(code != "stt-language-unsupported")
    }

    @Test(arguments: [NativeRecognitionTests.parakeet, NativeRecognitionTests.cohere])
    func aModelWithoutPromptSupportNamesTheRefusal(_ recognition: NativeRecognition) async {
        #expect(await Self.failureCode(recognition, prompt: "Vocabulary: Voxtral") == "stt-prompt-unsupported")
    }

    @Test func aLanguageTheModelCannotDecodeIsNeverReplacedByAnother() async {
        #expect(await Self.failureCode(Self.parakeet, language: "xx") == "stt-language-unsupported")
        #expect(await Self.failureCode(Self.cohere, language: "xx") == "stt-language-unsupported")
        #expect(await Self.failureCode(Self.cohere, language: nil) == "stt-language-unsupported")
    }

    @Test func onlyWindowsWithoutTextTokensBecomeTextlessSpans() {
        let results = [
            TranscriptionResult(
                text: "Hello",
                segments: [
                    TranscriptionSegment(start: 0, end: 30, tokens: [50_258, 1_234, 50_257]),
                    TranscriptionSegment(start: 30, end: 45.5, tokens: [50_258, 50_364, 50_257]),
                ],
                language: "en", timings: TranscriptionTimings())
        ]

        #expect(
            WhisperKitModelCache.textlessSpans(in: results, specialTokenBegin: 50_257)
                == [NativeTimeSpan(startSeconds: 30, endSeconds: 45.5)])
    }

    @Test func eachWordEndsWithItsLastTokenAndKeepsItsWeakestScore() {
        let timings = [
            TokenTiming(token: " good", tokenId: 1, startTime: 0.5, endTime: 0.7, confidence: 0.9),
            TokenTiming(token: "bye", tokenId: 2, startTime: 0.7, endTime: 0.9, confidence: 0.4),
            TokenTiming(token: " now", tokenId: 3, startTime: 1.0, endTime: 1.2, confidence: 0.8),
        ]

        #expect(
            ParakeetRecognition.words(from: timings) == [
                NativeWord(text: "goodbye", startSeconds: 0.5, endSeconds: 0.9, confidence: 0.4),
                NativeWord(text: "now", startSeconds: 1.0, endSeconds: 1.2, confidence: 0.8),
            ])
        #expect(ParakeetRecognition.words(from: nil) == nil)
    }

    @Test func realtimePCMAtTheWireRateKeepsEverySample() throws {
        var pcm = NativeRealtimePCM()
        let payloads = try pcm.append([0, 1, -1], sampleRate: NativeRealtimePCM.sampleRate) + pcm.finish()

        #expect(payloads.reduce(Data(), +) == Data([0, 0, 0xFF, 0x7F, 0x01, 0x80]))
    }

    @Test func compressedAudioIsAnMPEG4Container() throws {
        let tone = (0..<16_000).map { 0.2 * sin(Float($0) * 0.1) }

        let encoded = try NativeRecognitionAudio.aac(from: tone, sampleRate: 16_000)

        #expect(encoded.dropFirst(4).prefix(4) == Data("ftyp".utf8))
        #expect(encoded.count < tone.count * 2)
    }
}
