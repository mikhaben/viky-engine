import FluidAudio
import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleCloudTTS
@testable import VikyEngineAppleFluidTTS
@testable import VikyEngineAppleTTSSupport

/// The three on-device synthesis adapters and their model caches (T4).
///
/// Nothing here loads a model — the bundles run to hundreds of megabytes and a suite that needed
/// one would only ever run on a machine that had already downloaded it. What *is* exercised is
/// everything a missing model does not stop: the path derivations the loaders actually use, the
/// existence pre-checks built on them, the input/voice/language gates that run before a byte is
/// read, and cancellation.
struct TTSLocalTests {

    // MARK: - Path derivation (the loaders do not read what they are handed)

    /// PocketTTS appends three components of its own, so a consumer's directory and the loader's
    /// are never the same. The check and the failure messages both go through this derivation, which
    /// is the whole point of having one.
    @Test func pocketTTSResolvesThreeComponentsPastTheDirectoryItIsHanded() {
        let root = URL(filePath: "/tmp/fixture")
        let resolved = PocketTTSModelCache.resolvedModelDirectory(for: root)

        #expect(resolved != root)
        #expect(resolved.path.hasPrefix(root.path + "/"))
        // Compared as a relative path rather than by components: the language's own subdirectory is
        // itself two deep (`v2.1/english` at the pinned 0.15.5), which a component count would get
        // silently wrong.
        let relative = resolved.path.dropFirst(root.path.count + 1)
        #expect(
            relative
                == "\(PocketTtsConstants.defaultModelsSubdirectory)/\(Repo.pocketTts.folderName)/"
                + PocketTTSModelCache.language.repoSubdirectory)
    }

    /// Kokoro and Supertonic each append their repo's own folder — additive rather than Parakeet's
    /// drop-and-re-append, but passed ≠ read all the same.
    @Test func theOtherTwoResolveTheirRepoFolder() {
        let root = URL(filePath: "/tmp/fixture")

        let kokoro = KokoroModelCache.resolvedModelDirectory(for: root)
        #expect(kokoro == root.appending(path: KokoroAneVariant.english.repo.folderName))
        #expect(kokoro != root)

        let supertonic = Supertonic3ModelCache.resolvedModelDirectory(for: root)
        #expect(supertonic == root.appending(path: Repo.supertonic3.folderName))
        #expect(supertonic != root)
    }

    /// The G2P assets are the one path a consumer's directory cannot move: `G2PModel.shared`
    /// hardcodes FluidAudio's shared cache root. A consumer that downloaded them into its own folder
    /// has written bytes nothing reads, which is exactly why this is published.
    @Test func theG2PDirectoryIsFluidAudiosSharedCacheAndNotTheConsumersFolder() throws {
        let directory = try #require(KokoroModelCache.g2pDirectory)
        let consumerRoot = URL(filePath: "/tmp/fixture")

        #expect(directory.path.hasPrefix(consumerRoot.path) == false)
        #expect(
            Array(directory.pathComponents.suffix(2))
                == [KokoroAneResourceDownloader.modelsSubdirectory, Repo.kokoro.folderName])
        #expect(KokoroModelCache.requiredG2PFiles == ModelNames.G2P.requiredModels)
    }

    // MARK: - Existence pre-checks

    /// Absent, then present: creating exactly the published required set in exactly the derived
    /// directory has to flip the check. That is the assertion worth making — it pins the derivation
    /// and the file list to each other, where comparing either against its own constant would prove
    /// nothing.
    @Test func eachPreCheckFlipsWhenItsPublishedFileSetLandsInItsDerivedDirectory() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(PocketTTSModelCache.isInstalled(in: root) == false)
        #expect(KokoroModelCache.isInstalled(in: root) == false)
        #expect(Supertonic3ModelCache.isInstalled(in: root) == false)

        try place(PocketTTSModelCache.requiredFiles, in: PocketTTSModelCache.resolvedModelDirectory(for: root))
        try place(KokoroModelCache.requiredFiles, in: KokoroModelCache.resolvedModelDirectory(for: root))
        try place(
            Supertonic3ModelCache.requiredFiles, in: Supertonic3ModelCache.resolvedModelDirectory(for: root))

        #expect(PocketTTSModelCache.isInstalled(in: root))
        #expect(KokoroModelCache.isInstalled(in: root))
        #expect(Supertonic3ModelCache.isInstalled(in: root))
    }

    /// A partial download reads as absent rather than failing later at load.
    @Test func onemissingFileIsEnoughToReadAsNotInstalled() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let directory = Supertonic3ModelCache.resolvedModelDirectory(for: root)
        try place(Supertonic3ModelCache.requiredFiles, in: directory)
        let dropped = try #require(Supertonic3ModelCache.requiredFiles.sorted().first)
        try FileManager.default.removeItem(at: directory.appending(path: dropped))

        #expect(Supertonic3ModelCache.isInstalled(in: root) == false)
    }

    /// Kokoro's availability is *both* halves: the ANE chain and the G2P assets. A complete chain
    /// with no G2P cannot speak a word of English, so reporting it available would be a lie the
    /// consumer only discovers mid-utterance.
    @Test func kokoroAvailabilityRequiresTheG2PAssetsAsWellAsTheModel() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try place(KokoroModelCache.requiredFiles, in: KokoroModelCache.resolvedModelDirectory(for: root))

        let engine = KokoroTTSEngine(modelsDirectory: root)
        #expect(await engine.isAvailable() == KokoroModelCache.isG2PInstalled())
    }

    /// Supertonic-3's build and its file list have to describe the same thing. The bug this guards
    /// is specific and was live in the consumer before this migration: fetch the fp16-dynamic set,
    /// then construct a manager on FluidAudio's ANE-bucketed default, and "downloaded" is followed
    /// by a second download nobody asked for.
    @Test func supertonicsRequiredFilesDescribeTheBucketedBuildItActuallyLoads() {
        let fp16 = ModelNames.Supertonic3.requiredFiles(veVariant: nil)
        let bucketed = Supertonic3ModelCache.requiredFiles

        #expect(bucketed != fp16, "the two builds must not resolve to the same file set")
        #expect(bucketed == ModelNames.Supertonic3.requiredFiles(veVariant: Supertonic3ModelCache.downloadVariant))
        for bucket in ModelNames.Supertonic3.aneBuckets {
            let file = ModelNames.Supertonic3.vectorEstimatorFile(
                precisionSuffix: Supertonic3Quantization.int4.rawValue, bucket: bucket)
            #expect(bucketed.contains(file), "missing the L\(bucket) VectorEstimator")
        }
    }

    // MARK: - Capabilities

    /// `streamingAudioOut` is a statement about the backend, not a house style: PocketTTS yields
    /// 80 ms frames as it generates them, the other two return after the last stage.
    @Test func onlyPocketTTSStreamsAndEachPublishesItsOwnRate() {
        let pocket = PocketTTSEngine(directory: URL(filePath: "/tmp/fixture")).capabilities
        let kokoro = KokoroTTSEngine(modelsDirectory: URL(filePath: "/tmp/fixture")).capabilities
        let supertonic = Supertonic3TTSEngine(
            modelsDirectory: URL(filePath: "/tmp/fixture"), language: "en"
        ).capabilities

        #expect(pocket.streamingAudioOut)
        #expect(kokoro.streamingAudioOut == false)
        #expect(supertonic.streamingAudioOut == false)
        #expect(pocket.outputSampleRate == Double(PocketTtsConstants.audioSampleRate))
        #expect(kokoro.outputSampleRate == Double(KokoroAneConstants.sampleRate))
        #expect(supertonic.outputSampleRate == Double(Supertonic3Constants.sampleRate))
        #expect(supertonic.outputSampleRate != pocket.outputSampleRate)
    }

    /// Only Supertonic-3 has a roster FluidAudio publishes, so only Supertonic-3 publishes one. The
    /// other two accept names that exist on disk or in an account's cloned blobs — a closed list
    /// there would invite a consumer to reject a legitimate voice (T3).
    @Test func onlySupertonicPublishesAClosedVoiceRoster() {
        #expect(Supertonic3TTSEngine.voices.map(\.id) == Supertonic3Voice.allCases.map(\.rawValue))
        #expect(Supertonic3TTSEngine.voices.count == 10)
        #expect(
            Supertonic3TTSEngine(modelsDirectory: URL(filePath: "/tmp/f"), language: "en")
                .capabilities.voices.count == 10)

        #expect(PocketTTSEngine(directory: URL(filePath: "/tmp/f")).capabilities.voices.isEmpty)
        #expect(KokoroTTSEngine(modelsDirectory: URL(filePath: "/tmp/f")).capabilities.voices.isEmpty)
    }

    /// The language authority is FluidAudio's own list, so it cannot drift from what the unicode
    /// processor accepts several stages into synthesis.
    @Test func supertonicPublishesFluidAudiosOwnLanguageList() {
        #expect(Supertonic3TTSEngine.languages == Supertonic3Constants.availableLanguages)
        #expect(Supertonic3TTSEngine.languages.contains("en"))
        #expect(Supertonic3TTSEngine.languages.contains("uk"))
        #expect(Supertonic3TTSEngine.languages.contains("zz") == false)
    }

    // MARK: - Gates that run before anything is read from disk

    @Test(arguments: ["", "   ", "\n\t"])
    func noOnDeviceAdapterSpendsAModelPassOnNothingToSay(text: String) async throws {
        let root = URL(filePath: "/tmp/fixture-does-not-exist")
        let engines: [(String, any TTSEngine)] = [
            ("PocketTTS", PocketTTSEngine(directory: root)),
            ("Kokoro", KokoroTTSEngine(modelsDirectory: root)),
            ("Supertonic-3", Supertonic3TTSEngine(modelsDirectory: root, language: "en")),
        ]
        for (name, engine) in engines {
            let failure = try await failure(of: engine, text: text)
            #expect(failure.code == "tts-empty-text", "\(name) answered \(failure.code)")
            #expect(failure.module == .tts)
        }
    }

    /// The two directory-backed adapters name the missing model — with the path the loader would
    /// have read and the files it wanted — rather than starting a several-hundred-megabyte download
    /// behind a user who asked for one sentence.
    @Test func amissingModelIsNamedRatherThanDownloaded() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let pocket = try await failure(of: PocketTTSEngine(directory: root), text: "hello")
        #expect(pocket.code == "pockettts-model-missing")
        #expect(pocket.message.contains(PocketTTSModelCache.resolvedModelDirectory(for: root).path))

        let kokoro = try await failure(of: KokoroTTSEngine(modelsDirectory: root), text: "hello")
        #expect(kokoro.code == "kokoro-model-missing")
        #expect(kokoro.message.contains(KokoroModelCache.resolvedModelDirectory(for: root).path))

        let supertonic = try await failure(
            of: Supertonic3TTSEngine(modelsDirectory: root, voice: "M1", language: "en"), text: "hello")
        #expect(supertonic.code == "supertonic-model-missing")
        #expect(supertonic.message.contains(Supertonic3ModelCache.resolvedModelDirectory(for: root).path))
    }

    /// Kokoro's precondition, end to end — and it runs only where it can conclude anything: with the
    /// G2P assets already in FluidAudio's shared cache the load would proceed past this guard and
    /// fail on the placeholder model files instead. ``kokoroAvailabilityRequiresTheG2PAssetsAsWellAsTheModel``
    /// covers the same precondition unconditionally.
    @Test(.enabled(if: KokoroModelCache.isG2PInstalled() == false))
    func kokoroNamesTheG2PPreconditionSeparatelyFromTheModel() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try place(KokoroModelCache.requiredFiles, in: KokoroModelCache.resolvedModelDirectory(for: root))

        let failure = try await failure(of: KokoroTTSEngine(modelsDirectory: root), text: "hello")
        #expect(failure.code == "kokoro-g2p-missing")
        // The fix is a download, and the message has to say *which* files and *where* — they are not
        // in the folder the consumer downloaded the model into.
        for file in KokoroModelCache.requiredG2PFiles { #expect(failure.message.contains(file)) }
        #expect(failure.message.contains(KokoroModelCache.g2pDirectory?.path ?? "!"))
    }

    /// Supertonic-3 is the one backend with no auto-detect, so an unsupported code is named up front
    /// — before a model is loaded — rather than several stages into synthesis where FluidAudio
    /// checks it.
    @Test func supertonicNamesAnUnsupportedLanguageBeforeLoadingAnything() async throws {
        let engine = Supertonic3TTSEngine(
            modelsDirectory: URL(filePath: "/tmp/fixture-does-not-exist"), voice: "M1", language: "xx")

        let failure = try await failure(of: engine, text: "hello")
        #expect(failure.code == "tts-unsupported-language")
        #expect(failure.message.contains("xx"))
        #expect(failure.message.contains("en"))
    }

    /// A style name that is not one of the ten fails client-side with the roster in the message —
    /// it could otherwise only surface as a missing file with a path nobody chose.
    @Test func supertonicNamesAnUnknownStyleWithTheRosterItAccepts() async throws {
        let engine = Supertonic3TTSEngine(
            modelsDirectory: URL(filePath: "/tmp/fixture-does-not-exist"), voice: "marin", language: "en")

        let failure = try await failure(of: engine, text: "hello")
        #expect(failure.code == "tts-no-voice")
        #expect(failure.message.contains("marin"))
        #expect(failure.message.contains("M1"))
    }

    /// The style is read, never fetched: L7 keeps downloading with the consumer, so a style the
    /// consumer's downloader did not leave behind is a named failure rather than a quiet round trip.
    /// Missing and unreadable are separate answers because a re-download fixes one and nothing fixes
    /// the other.
    ///
    /// Driven through the style loader directly rather than through `synthesize`: the model load
    /// runs first (deliberately — see ``amissingModelIsNamedRatherThanDownloaded``), so a stream on
    /// a machine with no 238 MB bundle can never reach this code.
    @Test func supertonicReadsItsVoiceStyleFromDiskAndNamesAMissingOne() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = Supertonic3ModelCache.resolvedModelDirectory(for: root)

        let missing = failureOfStyleLoad(voice: .m1, modelsDirectory: root)
        #expect(missing?.code == "supertonic-voice-style-missing")
        #expect(missing?.message.contains(Supertonic3Voice.m1.rawValue) == true)

        try place([Supertonic3Voice.m1.fileName], in: directory, contents: Data("not json".utf8))
        let unreadable = failureOfStyleLoad(voice: .m1, modelsDirectory: root)
        #expect(unreadable?.code == "supertonic-voice-style-unreadable")
    }

    /// The style path is derived from the same function the loader reads from, so a consumer's
    /// directory and the style's directory cannot disagree.
    @Test func aStylePathSitsInsideTheDirectoryTheLoaderReads() {
        let root = URL(filePath: "/tmp/fixture")
        let url = Supertonic3TTSEngine.styleURL(voice: .f3, modelsDirectory: root)

        #expect(
            url
                == Supertonic3ModelCache.resolvedModelDirectory(for: root)
                .appending(path: Supertonic3Voice.f3.fileName))
    }

    /// Voice names are matched the way FluidAudio matches them (case-insensitively), and a request's
    /// own voice wins over the one the adapter was built with — checked at the gate, which is the
    /// only part that runs before a model exists.
    @Test func supertonicTakesTheRequestsVoiceCaseInsensitively() {
        #expect(Supertonic3Voice(name: "f3") == .f3)
        #expect(Supertonic3Voice(name: "M1") == .m1)
        #expect(Supertonic3Voice(name: "marin") == nil)
        #expect(
            TTSRequestStream.voice(
                requested: "f3", configured: "M1", providerDefault: Supertonic3TTSEngine.defaultVoice)
                == "f3")
    }

    // MARK: - Cancellation

    /// `cancel(_:)` is contracted to terminate the request's stream. These adapters are values, so
    /// the in-flight table is what makes that possible at all — and a cancel that lands before the
    /// first `await` must still be honored, which is the barge-in shape.
    @Test func cancelBeforeTheFirstAwaitEndsTheStreamWithoutSynthesizing() async throws {
        let root = URL(filePath: "/tmp/fixture-does-not-exist")
        let engines: [(String, any TTSEngine)] = [
            ("PocketTTS", PocketTTSEngine(directory: root)),
            ("Kokoro", KokoroTTSEngine(modelsDirectory: root)),
            ("Supertonic-3", Supertonic3TTSEngine(modelsDirectory: root, language: "en")),
        ]

        for (name, engine) in engines {
            let id = TTSRequestID(rawValue: UUID().uuidString)
            let stream = engine.synthesize(TTSRequest(id: id, text: "hello"))
            await engine.cancel(id)

            // No chunk, and — the part that matters — no thrown failure either: a cancelled request
            // is a withdrawn one, not a broken one, so the missing model above is never reported.
            var chunks: [TTSChunk] = []
            for try await chunk in stream { chunks.append(chunk) }
            #expect(chunks.isEmpty, "\(name) yielded audio for a cancelled request")
        }
    }

    /// Cancelling a second time, or an id that never ran, changes nothing — a cancel racing a
    /// natural finish is normal.
    @Test func cancelIsIdempotentAndUnknownIDsAreHarmless() async {
        let engine = KokoroTTSEngine(modelsDirectory: URL(filePath: "/tmp/fixture-does-not-exist"))
        let id = TTSRequestID(rawValue: UUID().uuidString)

        await engine.cancel(id)
        await engine.cancel(id)
    }

    /// Evicting a cache that never loaded anything is safe — a consumer calls `unload()` on a model
    /// switch without knowing whether the previous one was ever resident.
    @Test func unloadingAnEmptyCacheIsANoOp() async {
        await PocketTTSModelCache().unload()
        await KokoroModelCache().unload()
        await Supertonic3ModelCache().unload()
    }

    // MARK: - Helpers

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "tts-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Places placeholder files under `directory`, creating intermediate folders. The bytes are
    /// irrelevant — every check under test is an existence check.
    private func place(
        _ names: some Sequence<String>, in directory: URL, contents: Data = Data()
    ) throws {
        for name in names {
            let url = directory.appending(path: name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url)
        }
    }

    /// The failure a style load raised, or `nil` when it succeeded.
    private func failureOfStyleLoad(voice: Supertonic3Voice, modelsDirectory: URL) -> EngineFailure? {
        do {
            _ = try Supertonic3TTSEngine.loadStyle(voice: voice, modelsDirectory: modelsDirectory)
            Issue.record("expected the style load to fail")
            return nil
        } catch {
            return error
        }
    }

    /// Runs `engine` to its first failure. Fails the test if it produced audio instead.
    private func failure(
        of engine: any TTSEngine, text: String, voice: String? = nil
    ) async throws -> EngineFailure {
        let request = TTSRequest(id: TTSRequestID(rawValue: UUID().uuidString), text: text, voice: voice)
        do {
            for try await chunk in engine.synthesize(request) {
                Issue.record("expected a failure, got \(chunk.samples.count) samples")
            }
            throw NoFailure()
        } catch let failure as EngineFailure {
            return failure
        }
    }

    private struct NoFailure: Error {}
}
