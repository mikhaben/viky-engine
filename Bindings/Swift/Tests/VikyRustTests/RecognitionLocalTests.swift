import Darwin
import Foundation
import Synchronization
import Testing
import VikyEngineAppleSTT
import VikyEngineCore
import VikyRust

struct RecognitionLocalTests {
    private static let parakeet = NativeRecognition.Model.parakeet(
        modelsDirectory: URL(filePath: "/nonexistent/parakeet"))
    private static let whisper = NativeRecognition.Model.whisperKit(
        modelFolder: URL(filePath: "/nonexistent/whisper"), tokenizerFolder: nil)
    private static let cohere = NativeRecognition.Model.cohere(modelDirectory: URL(filePath: "/nonexistent/cohere"))

    private static let sentences = [
        "One", "two.", "Three", "four.", "Five", "six.", "Seven", "eight.", "Nine", "ten.", "Last", "words.",
    ]

    private static func passage(confidenceOfSeven: Float) -> NativeDecodeResult {
        NativeDecodeResult(
            text: sentences.joined(separator: " "), confidence: 0.9,
            words: sentences.enumerated().map { index, text in
                NativeWord(
                    text: text, startSeconds: Double(index) * 0.25,
                    confidence: text == "Seven" ? confidenceOfSeven : 0.9)
            })
    }

    @Test(.timeLimit(.minutes(1)))
    func confidentAgreementLocksAndOnlyTheTailIsDecodedAgain() async throws {
        let passage = Self.passage(confidenceOfSeven: 0.9)
        let script = DecodeScript([
            passage, passage, passage, NativeDecodeResult(text: "Nine ten. Last words.", confidence: 0.8),
        ])
        let engine = RustLocalSTTEngine(model: Self.parakeet, streaming: true, decode: script.decode)

        let heard = try await results(
            of: engine.transcribe(.stream(chunked(tone(48_000), by: 16_000), sampleRate: 16_000)))

        #expect(heard.map(\.state) == [.preview, .preview, .locked, .final])
        #expect(heard.dropFirst(2).first?.text == "One two. Three four. Five six. Seven eight.")
        #expect(heard.last?.text == Self.sentences.joined(separator: " "))
        #expect(heard.last?.confidence == 0.8)
        #expect(script.calls.map(\.sampleCount) == [32_000, 48_000, 64_000, 32_000])
    }

    @Test(.timeLimit(.minutes(1)))
    func nanoCommitsChineseSentencesWithoutAddingSpaces() async throws {
        let words = ["你好", "世界。", "天气", "很好。", "我们", "出发。", "再见", "朋友。"]
        let passage = NativeDecodeResult(
            text: words.joined(),
            words: words.enumerated().map { index, text in
                NativeWord(text: text, startSeconds: Double(index) * 0.1, confidence: 0.9)
            })
        let script = DecodeScript([passage, passage, passage, NativeDecodeResult(text: words.suffix(4).joined())])
        let engine = RustLocalSTTEngine(
            model: .cohereNano(modelDirectory: URL(filePath: "/nonexistent/nano")),
            streaming: true, decode: script.decode)
        let heard = try await results(
            of: engine.transcribe(.stream(chunked(tone(48_000), by: 16_000), sampleRate: 16_000)))
        #expect(heard.map(\.state) == [.preview, .preview, .locked, .final])
        #expect(heard.last?.text == words.joined())
    }

    @Test(.timeLimit(.minutes(1)))
    func oneUncertainWordAtTheBoundaryKeepsTheWholePassageTentative() async throws {
        let passage = Self.passage(confidenceOfSeven: 0.3)
        let script = DecodeScript([passage, passage, passage, passage])
        let engine = RustLocalSTTEngine(model: Self.parakeet, streaming: true, decode: script.decode)

        let heard = try await results(
            of: engine.transcribe(.stream(chunked(tone(48_000), by: 16_000), sampleRate: 16_000)))

        #expect(heard.map(\.state) == [.preview, .preview, .preview, .final])
        #expect(script.calls.last?.sampleCount == 64_000)
    }

    @Test(.timeLimit(.minutes(1)))
    func theStreamedFinalTimesEveryWordFromTheStartOfTheTake() async throws {
        func timed(_ words: ArraySlice<String>) -> NativeDecodeResult {
            NativeDecodeResult(
                text: words.joined(separator: " "), confidence: 0.9,
                words: words.enumerated().map { index, text in
                    let start = Double(index) * 0.25
                    return NativeWord(text: text, startSeconds: start, endSeconds: start + 0.125, confidence: 0.9)
                })
        }
        let passage = timed(Self.sentences[...])
        let script = DecodeScript([passage, passage, passage, timed(Self.sentences[8...])])
        let engine = RustLocalSTTEngine(model: Self.parakeet, streaming: true, decode: script.decode)

        let heard = try await results(
            of: engine.transcribe(.stream(chunked(tone(48_000), by: 16_000), sampleRate: 16_000)))

        #expect(heard.map(\.state) == [.preview, .preview, .locked, .final])
        let expected = Self.sentences.enumerated().map { index, text in
            WordTiming(word: text, start: Double(index) * 0.25, end: Double(index) * 0.25 + 0.125)
        }
        #expect(heard.last?.words == expected)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [0.7, nil] as [Double?])
    func aBatchResultTimesACorrectedTermOnlyFromCompleteTimings(lastEnd: Double?) async throws {
        let decoded = NativeDecodeResult(
            text: "open code x",
            words: [
                NativeWord(text: "open", startSeconds: 0, endSeconds: 0.2),
                NativeWord(text: "code", startSeconds: 0.25, endSeconds: 0.5),
                NativeWord(text: "x", startSeconds: 0.5, endSeconds: lastEnd),
            ])
        let engine = RustLocalSTTEngine(
            model: Self.parakeet, hints: STTHintStore(STTHints(terms: ["Codex"])),
            decode: DecodeScript([decoded]).decode)

        let heard = try await results(of: engine.transcribe(.samples(tone(16_000), sampleRate: 16_000)))

        #expect(heard.map(\.text) == ["open Codex"])
        let expected = lastEnd.map {
            [WordTiming(word: "open", start: 0, end: 0.2), WordTiming(word: "Codex", start: 0.25, end: $0)]
        }
        #expect(heard.first?.words == expected)
    }

    @Test(.timeLimit(.minutes(1)))
    func hintsAreFrozenWhenTheTakeStarts() async throws {
        let hints = STTHintStore(STTHints(language: "de", terms: ["Voxtral"]))
        let script = DecodeScript([NativeDecodeResult(text: "voxtrall")])
        let engine = RustLocalSTTEngine(model: Self.parakeet, hints: hints, decode: script.decode)

        let stream = engine.transcribe(.samples(tone(16_000), sampleRate: 16_000))
        hints.set(STTHints(language: "fr"))
        let heard = try await results(of: stream)

        #expect(script.calls.map(\.language) == ["de"])
        #expect(heard.map(\.text) == ["Voxtral"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aPromptedDecodeThatLostSpeechIsRepeatedWithoutThePrompt() async throws {
        let lost = NativeDecodeResult(
            text: "", textlessSpans: [NativeTimeSpan(startSeconds: 0, endSeconds: 1)])
        let script = DecodeScript([lost, NativeDecodeResult(text: "hello there", language: "en")])
        let engine = RustLocalSTTEngine(
            model: Self.whisper, hints: STTHintStore(STTHints(terms: ["Voxtral"])), decode: script.decode)

        let heard = try await results(of: engine.transcribe(.samples(tone(16_000), sampleRate: 16_000)))

        #expect(heard.map(\.text) == ["hello there"])
        #expect(script.calls.map { $0.prompt == nil } == [false, true])
    }

    @Test(.timeLimit(.minutes(1)))
    func cohereDecodesEnglishWhenTheHintIsOutsideItsLanguages() async throws {
        let script = DecodeScript([NativeDecodeResult(text: "hello")])
        let engine = RustLocalSTTEngine(
            model: Self.cohere, hints: STTHintStore(STTHints(language: "uk")), decode: script.decode)

        _ = try await results(of: engine.transcribe(.samples(tone(16_000), sampleRate: 16_000)))

        #expect(script.calls.map(\.language) == ["en"])
    }

    @Test(.timeLimit(.minutes(1)))
    func cohereNanoPreviewsAndFinishesWithAutoAndUnpaddedAudio() async throws {
        let script = DecodeScript([
            NativeDecodeResult(text: "hello"),
            NativeDecodeResult(
                text: "hello", words: [NativeWord(text: "hello", startSeconds: 0.1, endSeconds: 0.4)]),
        ])
        let engine = RustLocalSTTEngine(
            model: .cohereNano(modelDirectory: URL(filePath: "/nonexistent/nano")),
            hints: STTHintStore(STTHints(language: "uk", context: "meeting")), streaming: true, decode: script.decode)
        let heard = try await results(
            of: engine.transcribe(.stream(chunked(tone(17_600), by: 16_000), sampleRate: 16_000)))

        #expect(engine.capabilities.streaming)
        #expect(heard.map(\.state) == [.preview, .final])
        #expect(heard.last?.words == [WordTiming(word: "hello", start: 0.1, end: 0.4)])
        #expect(script.calls.map(\.sampleCount) == [16_000, 17_600])
        #expect(script.calls.allSatisfy { $0.language == nil && $0.prompt == nil })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func onlyAQualifiedDetectorTurnsABlankIntoAFailure(qualified: Bool) async {
        let detector = RecognitionSpeechDetector(id: "scripted", qualified: qualified) { _, _ in true }
        let script = DecodeScript([NativeDecodeResult(text: " ")])
        let engine = RustLocalSTTEngine(model: Self.parakeet, speechDetector: detector, decode: script.decode)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(16_000), sampleRate: 16_000)))

        #expect((error as? EngineFailure)?.code == (qualified ? "stt-suspicious-blank" : nil))
        #expect((error == nil) == (qualified == false))
    }

    @Test(.timeLimit(.minutes(1)))
    func aModelThatCancelsItselfFailsTheTake() async {
        let engine = RustLocalSTTEngine(model: Self.parakeet) { _, _, _, _ in throw CancellationError() }

        let error = await recognitionError(of: engine.transcribe(.samples(tone(16_000), sampleRate: 16_000)))

        #expect((error as? EngineFailure)?.code == "stt-cancelled")
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingTheTakeCancelsTheRunningDecode() async {
        let (started, startedSignal) = AsyncStream<Void>.makeStream()
        let (cancelled, cancelledSignal) = AsyncStream<Void>.makeStream()
        let engine = RustLocalSTTEngine(model: Self.parakeet) { _, _, _, _ in
            startedSignal.finish()
            do {
                try await Task.sleep(for: .seconds(3_600))
            } catch {
                cancelledSignal.finish()
                throw error
            }
            return NativeDecodeResult(text: "late")
        }
        let take = Task { await recognitionError(of: engine.transcribe(.samples(tone(16_000), sampleRate: 16_000))) }

        for await _ in started {}
        take.cancel()

        for await _ in cancelled {}
        _ = await take.value
    }

    @Test(.timeLimit(.minutes(1)))
    func aBatchModelRefusesLiveAudio() async {
        let script = DecodeScript([])
        let engine = RustLocalSTTEngine(model: Self.whisper, streaming: true, decode: script.decode)

        let error = await recognitionError(
            of: engine.transcribe(.stream(chunked(tone(16_000), by: 4_000), sampleRate: 16_000)))

        #expect(engine.capabilities.streaming == false)
        #expect((error as? EngineFailure)?.code == "stt-batch-only")
        #expect(script.calls.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLocalBatchTakeMakesAtMostOneFullCopyBeforeDecoding() async throws {
        let sampleCount = 2_000_000
        let takeBytes = sampleCount * MemoryLayout<Float>.stride
        let samples = [Float](repeating: 0.25, count: sampleCount)
        let parakeet = RustLocalSTTEngine(model: Self.parakeet) { received, _, _, _ in
            #expect(received.count == sampleCount + 16_000)
            return NativeDecodeResult(text: "ok", confidence: 0.9)
        }
        let parakeetCopies = try await countLargeAllocations(atLeast: takeBytes) {
            _ = try await results(of: parakeet.transcribe(.samples(samples, sampleRate: 16_000)))
        }
        #expect(parakeetCopies <= 1)

        let whisper = RustLocalSTTEngine(model: Self.whisper) { received, _, _, _ in
            #expect(received.count == sampleCount)
            return NativeDecodeResult(text: "ok", confidence: 0.9)
        }
        let whisperCopies = try await countLargeAllocations(atLeast: takeBytes) {
            _ = try await results(of: whisper.transcribe(.samples(samples, sampleRate: 16_000)))
        }
        #expect(whisperCopies == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCompletelySilentStreamingTakeSkipsTheModel() async throws {
        let script = DecodeScript([])
        let engine = RustLocalSTTEngine(model: Self.parakeet, streaming: true, decode: script.decode)
        let silence = [Float](repeating: 0, count: 5 * 16_000)

        let heard = try await results(
            of: engine.transcribe(.stream(chunked(silence, by: 1_600), sampleRate: 16_000)))

        #expect(script.calls.isEmpty)
        #expect(heard.last?.state == .final)
        #expect(heard.last?.text == "")
    }

    @Test(.timeLimit(.minutes(1)))
    func quietNonZeroAudioStillReachesTheModelAndSilenceAfterACommitIsSkipped() async throws {
        let quiet = [Float](repeating: 1e-6, count: 2 * 16_000)
        let quietScript = DecodeScript([
            NativeDecodeResult(text: "", confidence: 0),
            NativeDecodeResult(text: "", confidence: 0),
            NativeDecodeResult(text: "", confidence: 0),
        ])
        let quietEngine = RustLocalSTTEngine(model: Self.parakeet, streaming: true, decode: quietScript.decode)
        _ = try await results(of: quietEngine.transcribe(.stream(chunked(quiet, by: 16_000), sampleRate: 16_000)))
        #expect(quietScript.calls.count == 3)

        let passage = Self.passage(confidenceOfSeven: 0.9)
        let afterCommitScript = DecodeScript([passage, passage, passage])
        let afterCommitEngine = RustLocalSTTEngine(
            model: Self.parakeet, streaming: true, decode: afterCommitScript.decode)
        let audio = tone(32_000) + [Float](repeating: 0, count: 64_000)
        let heard = try await results(
            of: afterCommitEngine.transcribe(.stream(chunked(audio, by: 16_000), sampleRate: 16_000)))
        #expect(afterCommitScript.calls.count == 3)
        #expect(heard.last?.text == "One two. Three four. Five six. Seven eight.")
    }

    @Test(.timeLimit(.minutes(1)))
    func everyBatchLocalStartWarmsBecauseFirstDecodeAfterRestIsSlow() async throws {
        let warmups = Mutex(0)
        let recognizer = NativeRecognizer(
            family: .parakeet, languages: .any,
            prepare: { warmup in
                if warmup { warmups.withLock { $0 += 1 } }
            },
            decode: { _, _, _, _ in NativeDecodeResult(text: "ok", confidence: 1) })
        let batch = RustLocalSTTEngine(recognizer: recognizer)
        try await batch.prepare()
        try await batch.prepare()
        try await batch.prepare()
        #expect(warmups.withLock { $0 } == 3)

        let streaming = RustLocalSTTEngine(recognizer: recognizer, streaming: true)
        try await streaming.prepare()
        #expect(warmups.withLock { $0 } == 3)
    }
}

private typealias TestMallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
private let largeAllocationThreshold = Atomic<Int>(Int.max)
private let largeAllocationCount = Atomic<Int>(0)

private let recordLargeAllocation: TestMallocLogger = { type, _, second, third, _, _ in
    guard type & 2 != 0 else { return }
    let size = Int(bitPattern: type & 4 != 0 ? third : second)
    if size >= largeAllocationThreshold.load(ordering: .relaxed) {
        _ = largeAllocationCount.wrappingAdd(1, ordering: .relaxed)
    }
}

private func countLargeAllocations(atLeast bytes: Int, during body: () async throws -> Void) async throws -> Int {
    let symbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger"))
    let logger = symbol.assumingMemoryBound(to: TestMallocLogger?.self)
    let previous = logger.pointee
    largeAllocationThreshold.store(bytes, ordering: .relaxed)
    largeAllocationCount.store(0, ordering: .relaxed)
    logger.pointee = recordLargeAllocation
    defer {
        logger.pointee = previous
        largeAllocationThreshold.store(Int.max, ordering: .relaxed)
    }
    try await body()
    return largeAllocationCount.load(ordering: .relaxed)
}
