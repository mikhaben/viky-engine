import FluidAudio
import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleCloudSTT
@testable import VikyEngineAppleFluidSTT
@testable import VikyEngineAppleSTTSupport
@testable import VikyEngineAppleSupport
@testable import VikyEngineAppleSystemTTS
@testable import VikyEngineAppleWhisperSTT

/// Records the sample count of every decode the adapter asks for, in order.
private actor DecodedSampleCounts {
    private(set) var counts: [Int] = []

    func record(_ audio: STTAudioSource) {
        guard case .samples(let samples, _) = audio else { return }
        counts.append(samples.count)
    }
}

/// Offline coverage for the STT/TTS adapters: nothing here reaches the network, downloads a model,
/// or synthesizes to a speaker. What can be checked without those is the shape of each adapter —
/// identity, capabilities, availability, the request it would send, and the bytes it would upload.
struct AdapterTests {

    // MARK: - Construction

    @Test func everyAdapterConstructsWithoutTouchingAModelOrTheNetwork() async throws {
        let whisper = WhisperKitSTTEngine(modelFolder: URL(filePath: "/nonexistent/whisperkit"))
        #expect(whisper.id.rawValue == "whisperkit")
        #expect(whisper.capabilities.streaming == false)
        #expect(whisper.capabilities.wantsSampleRate == 16_000)
        #expect(whisper.capabilities.languages == nil)

        let parakeet = ParakeetSTTEngine(modelsDirectory: URL(filePath: "/nonexistent/parakeet"))
        #expect(parakeet.id.rawValue == "parakeet")
        #expect(parakeet.capabilities.streaming == false)
        #expect(parakeet.capabilities.wantsSampleRate == 16_000)
        #expect(parakeet.capabilities.languages?.contains("en") == true)

        let cohere = CohereSTTEngine(modelDirectory: URL(filePath: "/nonexistent/cohere"))
        #expect(cohere.id.rawValue == "cohere")
        #expect(cohere.capabilities.streaming == false)
        #expect(cohere.capabilities.wantsSampleRate == 16_000)
        #expect(cohere.capabilities.languages?.count == 14)

        let cloud = OpenAICompatibleSTTEngine(
            baseURL: try #require(URL(string: "https://api.example.com/v1")), apiKey: "",
            model: "whisper-large-v3", descriptor: .groq)
        #expect(cloud.id.rawValue == "openai-compatible")
        #expect(cloud.capabilities.streaming == false)

        let elevenLabs = ElevenLabsSTTEngine(apiKey: "")
        #expect(elevenLabs.id.rawValue == "elevenlabs")
        #expect(elevenLabs.capabilities.languages == nil)
        #expect(await elevenLabs.isAvailable() == false)
        #expect(await ElevenLabsSTTEngine(apiKey: "k").isAvailable() == true)

        let xai = XAISTTEngine(apiKey: "")
        #expect(xai.id.rawValue == "xai")
        #expect(xai.capabilities.languages == nil)
        #expect(await xai.isAvailable() == false)
        #expect(await XAISTTEngine(apiKey: "k").isAvailable() == true)

        let tts = AVSpeechTTSEngine()
        #expect(tts.id.rawValue == "avspeech")
    }

    // MARK: - Availability

    /// W3 — one `.mlmodelc` is not a model. WhisperKit's loader resolves all three bundles and
    /// throws if any is missing, so a folder holding two of the three is a half-written download,
    /// not an installed variant.
    @Test func whisperKitNeedsAllThreeModelBundles() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let engine = WhisperKitSTTEngine(modelFolder: folder)

        #expect(await engine.isAvailable() == false)
        // A compiled model bundle is a directory, which is what the check looks for.
        try FileManager.default.createDirectory(
            at: folder.appending(path: "AudioEncoder.mlmodelc"), withIntermediateDirectories: false)
        #expect(await engine.isAvailable() == false)

        try FileManager.default.createDirectory(
            at: folder.appending(path: "MelSpectrogram.mlmodelc"), withIntermediateDirectories: false)
        #expect(await engine.isAvailable() == false)

        try FileManager.default.createDirectory(
            at: folder.appending(path: "TextDecoder.mlmodelc"), withIntermediateDirectories: false)
        #expect(await engine.isAvailable() == true)
    }

    /// The uncompiled `.mlpackage` spelling counts too — WhisperKit's own resolver accepts it.
    @Test func whisperKitAlsoAcceptsUncompiledPackages() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }

        for name in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            let payload = folder.appending(path: "\(name).mlpackage/Data/com.apple.CoreML")
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
            try Data().write(to: payload.appending(path: "model.mlmodel"))
        }
        #expect(await WhisperKitSTTEngine(modelFolder: folder).isAvailable() == true)
    }

    /// P2 — FluidAudio does not read the directory it is handed: it drops the last path component
    /// and re-appends the repo folder. One function derives that, and this is the check that it
    /// agrees with FluidAudio's own loader-side derivation.
    @Test func parakeetResolvesTheDirectoryFluidAudioWillActuallyRead() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let passed = root.appending(path: "whatever-the-consumer-called-it")
        let resolved = ParakeetModelCache.resolvedModelDirectory(for: passed)

        #expect(resolved == root.appending(path: Repo.parakeetV3.folderName))
        #expect(resolved.lastPathComponent == "parakeet-tdt-0.6b-v3")

        let engine = ParakeetSTTEngine(modelsDirectory: passed)
        #expect(await engine.isAvailable() == false)

        try FileManager.default.createDirectory(at: resolved, withIntermediateDirectories: true)
        let required = ModelNames.ASR.requiredModelsV3(precision: .int8)
            .union([ModelNames.ASR.vocabulary(for: .parakeetV3)])
        for (index, name) in required.sorted().enumerated() {
            try Data().write(to: resolved.appending(path: name))
            // Everything but the last file present is still "not installed".
            #expect(await engine.isAvailable() == (index == required.count - 1))
        }
        // And the derivation matches FluidAudio's, asserted against its own existence check.
        #expect(AsrModels.modelsExist(at: passed, version: .v3))
    }

    /// The derivation is the cache key as well as the path, so a trailing slash — the spelling a
    /// shell tab-completion hands a consumer — must not produce a second key for the same models.
    /// It does not: `deletingLastPathComponent()` reads the slash as the directory marker it is.
    @Test func aTrailingSlashDoesNotForkTheParakeetDerivation() {
        #expect(
            ParakeetModelCache.resolvedModelDirectory(for: URL(filePath: "/a/b/Models/"))
                == ParakeetModelCache.resolvedModelDirectory(for: URL(filePath: "/a/b/Models")))
    }

    /// The same hazard as Parakeet and Cohere, on the one on-device adapter that was not guarding
    /// against it. WhisperKit's `[Float]` entry point never resamples — every `resampleAudio`
    /// overload at the pinned 1.0.0 takes an `AVAudioPCMBuffer` and belongs to the file loader — so
    /// a take at another rate reaches a mel front end that assumes 16 kHz and comes back as fluent
    /// nonsense at the wrong speed. Silently: nothing in the samples says what rate they are.
    @Test func whisperKitRefusesAMismatchedSampleRateByName() async throws {
        let engine = WhisperKitSTTEngine(modelFolder: URL(filePath: "/nonexistent/whisperkit"))
        do {
            for try await result in engine.transcribe(.samples([0, 0, 0], sampleRate: 44_100)) {
                Issue.record("transcribed \(result) at the wrong sample rate")
            }
            Issue.record("the stream finished without reporting the mismatch")
        } catch let failure as EngineFailure {
            // Before the model load, like its siblings: a rate the engine cannot honor is knowable
            // without touching a gigabyte of CoreML.
            #expect(failure.code == "stt-sample-rate-mismatch")
            #expect(failure.message.contains("16000"))
            #expect(failure.message.contains("44100"))
        }
    }

    /// P3 — Parakeet has no resampler on the samples path, so audio at another rate is transcribed
    /// as if it were 16 kHz. The refusal names both numbers, and happens before any model load.
    @Test func parakeetRefusesAMismatchedSampleRateByName() async throws {
        let engine = ParakeetSTTEngine(modelsDirectory: URL(filePath: "/nonexistent/parakeet"))
        do {
            for try await result in engine.transcribe(.samples([0, 0, 0], sampleRate: 44_100)) {
                Issue.record("transcribed \(result) at the wrong sample rate")
            }
            Issue.record("the stream finished without reporting the mismatch")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-sample-rate-mismatch")
            #expect(failure.message.contains("16000"))
            #expect(failure.message.contains("44100"))
        }
    }

    /// R9 — Parakeet drops the last word when the audio ends on a hard cut, so every batch decode
    /// is handed a second of trailing silence on top of the take.
    @Test func parakeetPadsABatchDecodeWithTrailingSilence() async throws {
        let seen = DecodedSampleCounts()
        let engine = ParakeetSTTEngine(
            modelsDirectory: URL(filePath: "/nonexistent/parakeet"),
            decode: { audio, _ in
                await seen.record(audio)
                return ASRResult(text: "padded", confidence: 0.9, duration: 1, processingTime: 0.01)
            })

        var texts: [String] = []
        for try await result in engine.transcribe(
            .samples([Float](repeating: 0, count: 16_000), sampleRate: 16_000))
        {
            texts.append(result.text)
        }

        #expect(texts == ["padded"])
        #expect(await seen.counts == [32_000])
    }

    /// The pad is applied *after* the length check, never before: a padded 0.1 s take would clear
    /// FluidAudio's 0.3 s minimum and the user would get a second of silence transcribed instead of
    /// "hold the key a little longer". The reported length is the take's own.
    @Test func parakeetRejectsATakeBelowTheModelMinimumBeforeItPads() async throws {
        let seen = DecodedSampleCounts()
        let engine = ParakeetSTTEngine(
            modelsDirectory: URL(filePath: "/nonexistent/parakeet"),
            decode: { audio, _ in
                await seen.record(audio)
                return ASRResult(text: "reached", confidence: 0.9, duration: 1, processingTime: 0.01)
            })

        do {
            for try await result in engine.transcribe(
                .samples([Float](repeating: 0, count: 1_600), sampleRate: 16_000))
            {
                Issue.record("transcribed \(result) from a take below the model minimum")
            }
            Issue.record("the stream finished without reporting the short take")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-audio-too-short")
            #expect(failure.message.contains("0.10"))
        }
        #expect(await seen.counts.isEmpty)
    }

    /// Cohere's loader reads the directory it is handed verbatim — unlike Parakeet's, which drops
    /// the last component and re-appends the repo folder — so the availability check and the load
    /// share the URL itself. The required file list is FluidAudio's own, and it is the **v2**
    /// decoder's set, matching the variant `CoherePipeline.loadModels` loads by default.
    @Test func cohereChecksTheDirectoryItWillActuallyRead() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = CohereSTTEngine(modelDirectory: directory)

        #expect(await engine.isAvailable() == false)
        let required = ModelNames.CohereTranscribe.requiredModels.sorted()
        #expect(required.contains(ModelNames.CohereTranscribe.encoderCompiledFile))
        #expect(required.contains(ModelNames.CohereTranscribe.decoderCacheExternalV2CompiledFile))
        #expect(required.contains(ModelNames.CohereTranscribe.vocab))

        for (index, name) in required.enumerated() {
            try Data().write(to: directory.appending(path: name))
            // Everything but the last file present is still "not installed".
            #expect(await engine.isAvailable() == (index == required.count - 1))
        }
        // No derivation to disagree with: a sibling directory is not the one that was checked.
        #expect(CohereModelCache.isInstalled(in: directory.deletingLastPathComponent()) == false)
    }

    /// Cohere has no auto-detect: an unset hint and one it cannot honour both resolve to English at
    /// the adapter's own call site. `capabilities.languages` publishes the 14 so a consumer can warn
    /// before that silently happens.
    @Test func cohereResolvesEveryUnsupportedHintToEnglish() {
        #expect(CohereSTTEngine.languageSupport.codes?.count == 14)
        #expect(CohereSTTEngine.languageSupport.resolve("el") == "el")  // Greek is in, unlike Parakeet's set
        #expect(CohereSTTEngine.languageSupport.resolve("uk") == nil)
        #expect(CohereSTTEngine.languageSupport.resolve("ru") == nil)
        #expect(CohereSTTEngine.languageSupport.resolve(nil) == nil)

        // What the adapter does with that `nil`, expressed the same way its call site does.
        func decoded(_ hint: String?) -> CohereAsrConfig.Language {
            CohereSTTEngine.languageSupport.resolve(hint)
                .flatMap(CohereAsrConfig.Language.init(rawValue:)) ?? .english
        }
        #expect(decoded(nil) == .english)
        #expect(decoded("uk") == .english)  // silently English, which is why the consumer must warn
        #expect(decoded("ru") == .english)
        #expect(decoded("ja") == .japanese)
        #expect(decoded("EL") == .greek)  // case-folded on the way in
    }

    /// Same refusal as Parakeet, for the same reason: no resampler on the samples path, so audio at
    /// another rate would decode as nonsense at the wrong speed rather than fail. Happens before any
    /// model load.
    @Test func cohereAppliesVocabularyCorrectionAfterTranscription() async throws {
        let engine = CohereSTTEngine(
            hints: STTHintStore(STTHints(terms: ["Kokoro"])),
            transcribe: { _, _ in "cocorro" })
        var results: [STTResult] = []
        for try await result in engine.transcribe(
            .samples([Float](repeating: 0.1, count: 16_000), sampleRate: 16_000))
        {
            results.append(result)
        }
        #expect(results.map(\.text) == ["Kokoro"])
    }

    @Test func cohereRefusesAMismatchedSampleRateByName() async throws {
        let engine = CohereSTTEngine(modelDirectory: URL(filePath: "/nonexistent/cohere"))
        do {
            for try await result in engine.transcribe(.samples([0, 0, 0], sampleRate: 44_100)) {
                Issue.record("transcribed \(result) at the wrong sample rate")
            }
            Issue.record("the stream finished without reporting the mismatch")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-sample-rate-mismatch")
            #expect(failure.message.contains("16000"))
            #expect(failure.message.contains("44100"))
        }
    }

    /// A missing model is an answer with no I/O and a message naming the engine's own contract —
    /// not FluidAudio's `modelNotFound(…decoder…)`, which reads like corruption when the truth is
    /// that nothing was ever downloaded.
    @Test func cohereNamesAMissingModelRatherThanFailingInsideFluidAudio() async throws {
        let cache = CohereModelCache()
        do {
            try await cache.load(modelDirectory: URL(filePath: "/nonexistent/cohere"))
            Issue.record("a missing model directory loaded")
        } catch {
            #expect(error.code == "cohere-model-missing")
            #expect(error.kind == .recoverable)
            #expect(error.message.contains("vocab.json"))
        }
    }

    @Test func loadModelRunsTheAdaptersOwnKeyedLoadWithoutAWarmup() async {
        let missing = URL(filePath: "/nonexistent/local-stt-\(UUID().uuidString)")
        let engines: [(any STTEngine, String)] = [
            (WhisperKitSTTEngine(modelFolder: missing, cache: WhisperKitModelCache()), "whisperkit-model-missing"),
            (ParakeetSTTEngine(modelsDirectory: missing, cache: ParakeetModelCache()), "parakeet-model-missing"),
            (CohereSTTEngine(modelDirectory: missing, cache: CohereModelCache()), "cohere-model-missing"),
        ]
        for (engine, code) in engines {
            do {
                switch engine {
                case let whisper as WhisperKitSTTEngine: try await whisper.loadModel()
                case let parakeet as ParakeetSTTEngine: try await parakeet.loadModel()
                case let cohere as CohereSTTEngine: try await cohere.loadModel()
                default: Issue.record("unexpected engine \(engine.id)")
                }
                Issue.record("\(engine.id) loaded a missing model")
            } catch {
                #expect(error.code == code)
            }
        }
    }

    @Test func modelCacheErrorLadderRethrowsEngineFailure() async {
        let expected = EngineFailure(
            module: .stt, kind: .recoverable, code: "provider-failed", message: "provider failed")
        do {
            _ = try await withModelLoadErrorMapping(
                directory: URL(filePath: "/nonexistent/cache"), module: .stt, engineName: "test"
            ) {
                throw expected
            }
            Issue.record("an EngineFailure was remapped")
        } catch {
            let failure = error as? EngineFailure
            #expect(failure?.code == expected.code)
            #expect(failure?.message == expected.message)
        }

        do {
            _ = try await withModelLoadErrorMapping(
                directory: URL(filePath: "/nonexistent/cache"), module: .stt, engineName: "test"
            ) {
                throw CancellationError()
            }
            Issue.record("a cancellation was swallowed")
        } catch is CancellationError {
        } catch {
            Issue.record("cancellation was remapped to \(error)")
        }
    }

    @Test func whisperKitWarmupClipIsPackagedAtTheEngineRate() throws {
        let samples = try WarmupClip.samples()
        #expect(samples.count == 16_000)
        #expect(samples.contains(where: { abs($0) > 0.01 }))
        #expect(WarmupClip.failure("broken").code == "stt-model-warmup-failed")
    }

    // MARK: - WhisperKit inference serialization (E3)

    /// E3 — being an actor is not enough. Every `await` inside one is a suspension the next caller
    /// enters through, so two transcriptions would interleave on a single non-`Sendable` kit with
    /// mutable decoder state. The consumer's retranscribe path makes that reachable: a library
    /// retranscribe can start while a live take is in flight.
    ///
    /// Tested through the shipping primitive with a stand-in workload — a resident WhisperKit model
    /// cannot be loaded on a headless runner, and the ordering is what is under test either way.
    @Test func twoConcurrentTranscriptionsOnOneCacheDoNotInterleave() async throws {
        let cache = WhisperKitModelCache()
        let overlap = OverlapTracker()
        let (entered, enteredSignal) = AsyncStream<Void>.makeStream()

        let first = Task {
            try await cache.serialized {
                await overlap.enter("first")
                enteredSignal.yield()
                try await Task.sleep(for: .milliseconds(50))
                await overlap.leave()
            }
        }
        // Only enqueue the second once the first is genuinely running: without that, the test could
        // pass by scheduling luck rather than by the queue doing its job.
        var enteredIterator = entered.makeAsyncIterator()
        _ = await enteredIterator.next()

        let second = Task {
            try await cache.serialized {
                await overlap.enter("second")
                await overlap.leave()
            }
        }
        try await first.value
        try await second.value

        #expect(await overlap.peak == 1)  // never two decodes against one kit at once
        #expect(await overlap.order == ["first", "second"])  // and in the order they were asked for
    }

    /// Cancelling one queued caller must not take the queue down with it: the next one still runs.
    @Test func cancellingAQueuedTranscriptionLeavesTheQueueUsable() async throws {
        let cache = WhisperKitModelCache()
        let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()

        let running = Task {
            try await cache.serialized {
                enteredSignal.yield()
                var iterator = release.makeAsyncIterator()
                _ = await iterator.next()
            }
        }
        var enteredIterator = entered.makeAsyncIterator()
        _ = await enteredIterator.next()

        let queued = Task { try await cache.serialized { Issue.record("cancelled work ran anyway") } }
        queued.cancel()
        releaseSignal.yield()
        try await running.value

        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(try await cache.serialized { 7 } == 7)
    }

    /// A8 — the language authority is one shape per engine, and Parakeet's is derived from
    /// FluidAudio rather than transcribed from it.
    @Test func theLanguageAuthorityAnswersForEveryEngine() {
        #expect(WhisperKitSTTEngine.languageSupport.codes == nil)  // any code, auto-detects
        #expect(WhisperKitSTTEngine.languageSupport.resolve("uk") == "uk")

        #expect(ParakeetSTTEngine.languageSupport.codes == Set(Language.allCases.map(\.rawValue)))
        #expect(ParakeetSTTEngine.languageSupport.resolve("uk") == "uk")
        #expect(ParakeetSTTEngine.languageSupport.resolve("ru") == "ru")
        #expect(ParakeetSTTEngine.languageSupport.resolve("th") == nil)  // outside the script filter
        #expect(ParakeetSTTEngine.languageSupport.resolve(nil) == nil)

        // Voxtral's 13, and the Ukrainian gap viky-voice has been special-casing in code.
        #expect(STTLanguageSupport.voxtral.codes?.count == 13)
        #expect(STTLanguageSupport.voxtral.resolve("uk") == nil)
        #expect(STTLanguageSupport.voxtral.resolve("EN") == "en")  // case-folded on the way in
        #expect(STTWireDescriptor.mistral.languageSupport == .voxtral)
    }

    @Test func theCloudEngineIsAvailableOnlyWithAKey() async throws {
        let base = try #require(URL(string: "https://api.example.com/v1"))
        #expect(
            await OpenAICompatibleSTTEngine(baseURL: base, apiKey: "", model: "m", descriptor: .groq)
                .isAvailable() == false)
        #expect(
            await OpenAICompatibleSTTEngine(baseURL: base, apiKey: "sk-test", model: "m", descriptor: .groq)
                .isAvailable() == true)
    }

    /// Batch adapters name the mismatch instead of hanging on a stream they cannot consume. Reaches
    /// no network: the source check runs before the key check and before any request is built.
    @Test func aBatchEngineRejectsAStreamingSource() async throws {
        let engine = OpenAICompatibleSTTEngine(
            baseURL: try #require(URL(string: "https://api.example.com/v1")), apiKey: "sk-test", model: "m",
            descriptor: .groq)
        let (samples, continuation) = AsyncStream<[Float]>.makeStream()
        continuation.finish()

        do {
            for try await result in engine.transcribe(.stream(samples, sampleRate: 16_000)) {
                Issue.record("a batch engine yielded \(result) for a streaming source")
            }
            Issue.record("the stream finished without reporting the mismatch")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-batch-only")
            #expect(failure.kind == .recoverable)
            #expect(failure.module == .stt)
        }
    }

    // MARK: - Long takes

    /// A take past the descriptor's part length goes up as parts cut in its pause, each an upload
    /// the endpoint accepts — even as uncompressed WAV.
    @Test func aLongTakeIsUploadedInPartsCutAtItsPause() async throws {
        let rate = 16_000
        var samples = [Float](repeating: 0.5, count: 700 * rate)
        for index in stride(from: 1, to: samples.count, by: 2) { samples[index] = -0.5 }
        let pause = Int(589.8 * Double(rate))..<Int(590.2 * Double(rate))
        for index in pause { samples[index] = 0 }

        let uploads = UploadSizes()
        let engine = OpenAICompatibleSTTEngine(
            baseURL: try #require(URL(string: "https://api.openai.com/v1")), apiKey: "sk-test",
            model: "gpt-transcribe", descriptor: .openAI, hints: STTHintStore(), compress: false,
            send: { request, _ in
                let bytes = request.httpBody?.count ?? 0
                await uploads.record(bytes)
                return Data(#"{"text":"part of \#(bytes)"}"#.utf8)
            })

        var results: [STTResult] = []
        for try await result in engine.transcribe(.samples(samples, sampleRate: Double(rate))) {
            results.append(result)
        }

        let sizes = await uploads.sizes.sorted(by: >)
        try #require(sizes.count == 2)
        let ceiling = try #require(STTWireDescriptor.openAI.uploadByteCeiling)
        #expect(sizes.allSatisfy { $0 < ceiling })
        // 16-bit WAV is 2 bytes a sample; the first part ends inside the pause, plus the header and
        // the multipart fields.
        #expect(sizes[0] > pause.lowerBound * 2)
        #expect(sizes[0] < pause.upperBound * 2 + 4_096)
        #expect(results.count == 1)
        #expect(results.first?.segments?.count == 2)
        #expect(results.first?.text == "part of \(sizes[0]) part of \(sizes[1])")
    }

    // MARK: - WAV encoding

    @Test func wavDataIsCanonicalMono16BitPCM() {
        let oneSecondOfSilence = [Float](repeating: 0, count: 16_000)
        let bytes = [UInt8](WAVCodec.wavData(from: oneSecondOfSilence, sampleRate: 16_000))

        #expect(bytes.count == 32_044)  // 44-byte header + 16 000 frames × 2 bytes
        #expect(ascii(bytes, at: 0, count: 4) == "RIFF")
        #expect(uint32(bytes, at: 4) == 32_036)  // everything after the size field
        #expect(ascii(bytes, at: 8, count: 4) == "WAVE")
        #expect(ascii(bytes, at: 12, count: 4) == "fmt ")
        #expect(uint32(bytes, at: 16) == 16)  // PCM `fmt ` chunk size
        #expect(uint16(bytes, at: 20) == 1)  // format tag: PCM
        #expect(uint16(bytes, at: 22) == 1)  // channels: mono
        #expect(uint32(bytes, at: 24) == 16_000)  // sample rate
        #expect(uint32(bytes, at: 28) == 32_000)  // byte rate
        #expect(uint16(bytes, at: 32) == 2)  // block align
        #expect(uint16(bytes, at: 34) == 16)  // bits per sample
        #expect(ascii(bytes, at: 36, count: 4) == "data")
        #expect(uint32(bytes, at: 40) == 32_000)
    }

    /// `Int16.init(_:)` traps on NaN and on anything past full scale; the encoder must stay total.
    /// So does the header: E6's byte rate is `rate × blockAlign`, which overflows `UInt32` for every
    /// sample rate above 2^31 — the last input that could still crash a host through a function
    /// whose whole contract is that it cannot.
    @Test func outOfRangeSamplesAndRatesClampInsteadOfTrapping() {
        let bytes = [UInt8](WAVCodec.wavData(from: [.nan, 2, -2], sampleRate: 16_000))

        #expect(bytes.count == 50)
        #expect(int16(bytes, at: 44) == 0)
        #expect(int16(bytes, at: 46) == 32_767)
        #expect(int16(bytes, at: 48) == -32_767)

        let absurd = [UInt8](WAVCodec.wavData(from: [0], sampleRate: 4_000_000_000))
        #expect(uint32(absurd, at: 28) == UInt32.max)  // byte rate saturates rather than trapping
        #expect([UInt8](WAVCodec.wavData(from: [0], sampleRate: .infinity)).count == 46)
    }

    // MARK: - AVSpeech

    @Test func avSpeechPublishesTheInstalledVoices() async {
        let engine = AVSpeechTTSEngine()
        let voices = engine.capabilities.voices

        #expect(engine.capabilities.outputSampleRate == 22_050)
        #expect(await engine.isAvailable() == (voices.isEmpty == false))
        withKnownIssue("a headless runner ships no speech voices", isIntermittent: true) {
            #expect(voices.isEmpty == false)
        }
    }
}

// MARK: - Helpers

/// The body size of every request a stubbed adapter sent.
private actor UploadSizes {
    private(set) var sizes: [Int] = []
    func record(_ bytes: Int) { sizes.append(bytes) }
}

/// Records how many units of work were in flight at once, and in what order they started.
private actor OverlapTracker {
    private(set) var peak = 0
    private(set) var order: [String] = []
    private var active = 0

    func enter(_ label: String) {
        active += 1
        peak = max(peak, active)
        order.append(label)
    }

    func leave() { active -= 1 }
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "adapter-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func ascii(_ bytes: [UInt8], at offset: Int, count: Int) -> String {
    String(decoding: bytes[offset..<(offset + count)], as: UTF8.self)
}

private func uint16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
    UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
}

private func uint32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
    UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
        | UInt32(bytes[offset + 3]) << 24
}

private func int16(_ bytes: [UInt8], at offset: Int) -> Int16 {
    Int16(bitPattern: uint16(bytes, at: offset))
}
