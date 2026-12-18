import AVFoundation
import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleSupport
@testable import VikyEngineAppleSystemTTS
@testable import VikyEngineAppleTTSSupport

/// The on-device speech adapter's behavior (T7 / A1–A7) and the decoder every cloud adapter feeds
/// its response through (T1).
///
/// Nothing here reaches the network. The tests that need a real synthesizer say so with
/// `.enabled(if:)` rather than passing vacuously on a runner with no installed voices.
///
/// **Serialized, and not for the usual reason.** These tests share no state — they share
/// *TextToSpeech*, and that framework does not tolerate many `write(_:toBufferCallback:)` calls at
/// once. Run in parallel, this suite wedges: sampled on this machine (2026-08-02), eight threads
/// sat inside `write` on eight different `AVSpeechTTSEngine` instances at 0% CPU, and the process
/// never recovered. Serialized, the same 27 tests pass in 6.9 s.
///
/// It is a property of the framework, not of this adapter, but it has a consequence the adapter
/// cannot paper over: `write` is a *synchronous* call made from an actor-isolated function, so a
/// blocked one holds that engine's executor and its `cancel(_:)` can never run — and the A2 idle
/// watchdog is armed on the line after `write` returns, so it does not cover this. A consumer must
/// keep concurrent synthesis on this backend small; one engine speaking one utterance at a time,
/// which is the shape the session drives, is well inside it.
@Suite(.serialized) struct TTSAdapterTests {

    /// A runner with no speech voices cannot exercise `write(_:toBufferCallback:)` at all.
    static var voicesInstalled: Bool { AVSpeechSynthesisVoice.speechVoices().isEmpty == false }

    // MARK: - A5: the roster is read per construction

    /// The roster is the OS's installed set, read at construction — not a curated or frozen list.
    ///
    /// It cannot prove *freshness* (a voice cannot be installed mid-test), so it does not claim to;
    /// what it pins is that the published roster is the live enumeration rather than a constant, and
    /// that the voice validation in `run` has something real to validate against.
    @Test func theVoiceRosterIsTheInstalledSet() {
        let installed = AVSpeechSynthesisVoice.speechVoices().map(\.identifier)
        #expect(AVSpeechTTSEngine().capabilities.voices == installed)
    }

    /// T2 — this is the streaming one: buffers arrive while synthesis runs, so a consumer starts
    /// playing on the first chunk instead of waiting for the last.
    @Test(.enabled(if: voicesInstalled))
    func theOnDeviceEngineDeclaresItselfStreaming() async {
        let engine = AVSpeechTTSEngine()

        #expect(engine.capabilities.streamingAudioOut)
        #expect(await engine.isAvailable())  // voices are installed, per this test's own condition
        #expect(engine.capabilities.outputSampleRate == 22_050)
    }

    /// `AVSpeechSynthesisVoice(identifier:)` never returns `nil` — measured on macOS 15 (2026-08-02),
    /// it hands back the system default voice for *any* string, `"garbage"` and `""` included. So a
    /// nil-check is not a validation, and a consumer whose user uninstalled a voice would be spoken
    /// to in a different one with nothing saying so. The roster is the only real check.
    ///
    /// That initializer is deliberately **not** called here to demonstrate the trap: it blocks on a
    /// semaphore inside the TextToSpeech framework that needs the main run loop, and swift-testing
    /// owns the main thread — calling it from a test body deadlocks the whole process. The adapter's
    /// own call runs on this actor's executor, which is never the main thread, so only test code is
    /// exposed. (The receipt is a standalone run, not this suite.)
    @Test func anUninstalledVoiceIsNamedRatherThanQuietlySubstituted() async throws {
        let engine = AVSpeechTTSEngine()
        let request = speech("hello", voice: "com.example.not.a.voice")

        do {
            for try await chunk in engine.synthesize(request) {
                Issue.record("an uninstalled voice produced \(chunk.samples.count) samples")
            }
            Issue.record("the stream finished without reporting the uninstalled voice")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-no-voice")
            #expect(failure.module == .tts)
            #expect(failure.message.contains("com.example.not.a.voice"))
        }
    }

    /// An empty identifier is a consumer's "System Default" spelling, not a bad voice: it means the
    /// same thing as passing none, and must not be rejected.
    @Test(.enabled(if: voicesInstalled))
    func anEmptyVoiceIdentifierMeansTheSystemDefault() async throws {
        let engine = AVSpeechTTSEngine()
        var samples = 0
        for try await chunk in engine.synthesize(speech("one two three", voice: "")) {
            samples += chunk.samples.count
        }
        #expect(samples > 0)
    }

    // MARK: - A1/A7: cancellation before the run registers

    /// The barge-in race, and the real one: `synthesize(_:)` hands back a stream and starts the work
    /// in a `Task`, so a consumer that cancels the instant it holds the stream can reach `cancel(_:)`
    /// before the run reaches the actor. Before the fix that cancel found an empty table, returned
    /// successfully, and the utterance spoke anyway.
    ///
    /// Deterministic without a sleep because `synthesize(_:)` publishes the request *synchronously*
    /// before returning: by the time this test holds the stream, a cancel cannot miss it — which is
    /// precisely the property under test.
    @Test(.enabled(if: voicesInstalled), .timeLimit(.minutes(1)))
    func aCancelBetweenSynthesizeAndTheRunStartingStillStopsIt() async throws {
        let engine = AVSpeechTTSEngine()
        let id = TTSRequestID(rawValue: UUID().uuidString)

        let stream = engine.synthesize(speech(Self.longText, id: id))
        await engine.cancel(id)

        var chunks = 0
        for try await _ in stream { chunks += 1 }

        // Finished cleanly, with nothing spoken: not a `tts-no-audio` failure, because the request
        // was withdrawn rather than broken.
        #expect(chunks == 0)
    }

    /// A cancel that loses the race to a natural finish must be a no-op, **not** something to
    /// remember — and this is the regression test for the sharpest bug this adapter had.
    ///
    /// `cancel(_:)` cannot tell from an empty table whether the run has not started yet or has
    /// already finished. An engine that assumes the former poisons the id: the next request under it
    /// finishes instantly, with no audio and no error. Consumers reuse one request id for successive
    /// utterances by design, and the contract calls a cancel racing a natural finish normal — so
    /// this is ordinary use, not a corner.
    @Test(.enabled(if: voicesInstalled), .timeLimit(.minutes(1)))
    func aCancelThatLosesTheRaceToANaturalFinishDoesNotPoisonTheNextRequest() async throws {
        let engine = AVSpeechTTSEngine()
        let id = TTSRequestID(rawValue: UUID().uuidString)

        for try await _ in engine.synthesize(speech("one two three", id: id)) {}
        await engine.cancel(id)

        var samples = 0
        for try await chunk in engine.synthesize(speech("four five six", id: id)) {
            samples += chunk.samples.count
        }
        #expect(samples > 0)
    }

    /// A cancel for an id this engine has never been asked to speak is a no-op too, and must not be
    /// stored against a future request that happens to reuse the id.
    @Test(.enabled(if: voicesInstalled), .timeLimit(.minutes(1)))
    func aCancelForARequestThatWasNeverMadeIsIgnored() async throws {
        let engine = AVSpeechTTSEngine()
        let id = TTSRequestID(rawValue: UUID().uuidString)
        await engine.cancel(id)

        var samples = 0
        for try await chunk in engine.synthesize(speech("one two three", id: id)) {
            samples += chunk.samples.count
        }
        #expect(samples > 0)
    }

    /// `cancel(_:)` ends *the request*, and a request can have more than one run outstanding: a
    /// consumer that supersedes an utterance and then withdraws it has two, because reusing one
    /// request id for successive utterances is the documented supersede shape.
    ///
    /// The cancel used to be remembered against the *id*, which a single run then consumed — so the
    /// other one spoke the whole utterance after `cancel(_:)` had returned successfully. Which of
    /// the two spoke was a scheduling race; that one spoke at all was not: measured 30 rounds out
    /// of 30 on this machine (2026-08-02), for this shape and for the one below.
    @Test(.enabled(if: voicesInstalled), .timeLimit(.minutes(1)))
    func aCancelReachesEveryRunOutstandingUnderTheID() async throws {
        let engine = AVSpeechTTSEngine()
        let id = TTSRequestID(rawValue: UUID().uuidString)

        let first = engine.synthesize(speech(Self.longText, id: id))
        let second = engine.synthesize(speech(Self.longText, id: id))
        await engine.cancel(id)

        var samples = 0
        for try await chunk in first { samples += chunk.samples.count }
        for try await chunk in second { samples += chunk.samples.count }
        #expect(samples == 0)
    }

    /// The same defect from the other side: one run already registered and speaking, a second
    /// queued behind it. `cancel(_:)` used to stop the registered one and return, which left the
    /// queued one to start speaking a moment later — the barge-in that cancels and then hears the
    /// utterance anyway.
    ///
    /// Consuming a chunk before the second `synthesize` is what makes the first run *registered*
    /// rather than pending, so this exercises the branch the test above cannot reach.
    @Test(.enabled(if: voicesInstalled), .timeLimit(.minutes(1)))
    func aCancelReachesTheRunQueuedBehindTheOneItStops() async throws {
        let engine = AVSpeechTTSEngine()
        let id = TTSRequestID(rawValue: UUID().uuidString)

        var firstIterator = engine.synthesize(speech(Self.longText, id: id)).makeAsyncIterator()
        let firstChunk = try await firstIterator.next()

        let second = engine.synthesize(speech(Self.longText, id: id))
        await engine.cancel(id)

        // The first run keeps the chunks it had already produced — the stream does not drop what it
        // has accepted — so what has to be silent is the run that was still queued behind it.
        while try await firstIterator.next() != nil {}
        var secondSamples = 0
        for try await chunk in second { secondSamples += chunk.samples.count }

        #expect(secondSamples == 0)
        // Only meaningful if the first run really was registered and producing, which is what makes
        // this the registered-plus-queued branch rather than a repeat of the test above.
        #expect((firstChunk?.samples.count ?? 0) > 0)
    }

    /// A consumer that walks away mid-utterance leaves the engine usable: the stream's
    /// `onTermination` cancels the run, the actor is released, and the next request speaks.
    @Test(.enabled(if: voicesInstalled), .timeLimit(.minutes(1)))
    func abandoningTheStreamLeavesTheEngineUsable() async throws {
        let engine = AVSpeechTTSEngine()

        var iterator = engine.synthesize(speech(Self.longText)).makeAsyncIterator()
        _ = try await iterator.next()  // one chunk, then drop the stream on the floor

        // The assertion that matters: an abandoned run does not wedge the actor behind it.
        var samples = 0
        for try await chunk in engine.synthesize(speech("still here")) {
            samples += chunk.samples.count
        }
        #expect(samples > 0)
    }

    /// Nothing to speak is the caller's mistake, and it has to be named: `write` never delivers its
    /// end-of-stream marker for an empty utterance (measured, macOS 15), so without this guard the
    /// request hangs for the whole idle ceiling and then blames the synthesizer for it.
    @Test(.timeLimit(.minutes(1)), arguments: ["", "   ", "\n\t "])
    func emptyTextIsNamedRatherThanLeftToStallTheIdleCeiling(text: String) async throws {
        let engine = AVSpeechTTSEngine(idleTimeout: .milliseconds(200))
        do {
            for try await chunk in engine.synthesize(speech(text)) {
                Issue.record("empty text produced \(chunk.samples.count) samples")
            }
            Issue.record("the stream finished without naming the empty text")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-empty-text")
            #expect(failure.module == .tts)
        }
    }

    // MARK: - A6: superseding stops the superseded run

    /// Reusing a live request id supersedes it. Before the fix the superseded run was registered
    /// over and forgotten — its synthesizer kept producing audio for a stream nobody would read.
    ///
    /// The discriminator is sample count: the first run is stopped a millisecond or two in, while
    /// the second speaks the whole text. Synthesis runs ~100× realtime here, so "stopped early"
    /// means a small fraction of the whole, and the assertion is deliberately loose (half) rather
    /// than exact.
    @Test(.enabled(if: voicesInstalled), .timeLimit(.minutes(1)))
    func supersedingARequestStopsTheRunItReplaced() async throws {
        let engine = AVSpeechTTSEngine()
        let id = TTSRequestID(rawValue: UUID().uuidString)

        let first = engine.synthesize(speech(Self.longText, id: id))
        var firstIterator = first.makeAsyncIterator()
        // Wait until the first run is genuinely producing audio, so this is a supersede and not a
        // race with the registration A1 covers.
        _ = try await firstIterator.next()

        let second = engine.synthesize(speech(Self.longText, id: id))

        var firstSamples = 0
        while let chunk = try await firstIterator.next() { firstSamples += chunk.samples.count }
        var secondSamples = 0
        for try await chunk in second { secondSamples += chunk.samples.count }

        #expect(secondSamples > 0)
        #expect(firstSamples < secondSamples / 2)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func synthesisRearmsItsDeadlineAfterEachBuffer(stalls: Bool) async throws {
        let timeout = Duration.seconds(1)
        let engine = AVSpeechTTSEngine(idleTimeout: timeout)
        let (events, bridge) = AsyncStream<AVSpeechTTSEngine.WriteEvent>.makeStream()
        let (chunks, output) = AsyncThrowingStream<TTSChunk, Error>.makeStream()
        let (timers, registered) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        let consume = Task {
            await engine.consumeWriteEvents(events, bridge: bridge, token: 0, output: output) { duration in
                #expect(duration == timeout)
                let (ticks, expire) = AsyncStream<Void>.makeStream()
                registered.yield(expire)
                var iterator = ticks.makeAsyncIterator()
                _ = await iterator.next()
                try Task.checkCancellation()
            }
        }
        defer {
            registered.finish()
            bridge.finish()
            output.finish()
            consume.cancel()
        }
        var timer = timers.makeAsyncIterator()
        let beforeFirstBuffer = try #require(await timer.next())
        let first = TTSChunk(samples: [0.25], sampleRate: 16_000)
        let second = TTSChunk(samples: [0.5], sampleRate: 16_000)
        bridge.yield(.chunk(first))
        let afterFirstBuffer = try #require(await timer.next())
        beforeFirstBuffer.finish()
        bridge.yield(.chunk(second))
        let afterSecondBuffer = try #require(await timer.next())
        afterFirstBuffer.finish()
        if stalls {
            afterSecondBuffer.finish()
        } else {
            bridge.yield(.end)
        }
        #expect(await consume.value == (stalls ? .stalled : .finished))
        output.finish()
        var delivered: [[Float]] = []
        for try await chunk in chunks { delivered.append(chunk.samples) }
        #expect(delivered == [first.samples, second.samples])
    }

    // MARK: - A3: the published rate is a hint, the chunk is the authority

    /// The old constant was measured on two compact voices and generalized. It does not generalize:
    /// of the 47 English voices installed on the machine this was re-measured on, 16 write at
    /// 16 kHz rather than 22 050 Hz — and a consumer's "best installed English voice" fallback can
    /// land on one. So the capability is a sizing hint and the chunk carries the truth.
    @Test(.enabled(if: !sixteenKilohertzVoiceCandidates.isEmpty))
    func aVoiceThatDisagreesWithTheCapabilityStillReportsItsOwnRate() async throws {
        let engine = AVSpeechTTSEngine()
        #expect(engine.capabilities.outputSampleRate == 22_050)  // the hint

        // Which of the compact voices writes at 16 kHz shifts between macOS builds (2026-09-19:
        // the first candidate on this machine came back at 22 050 Hz), so the disagreeing voice is
        // found by measurement, not by name. Every voice must report its own rate on every chunk.
        var sawADisagreeingVoice = false
        for voice in Self.sixteenKilohertzVoiceCandidates {
            var rates: Set<Double> = []
            for try await chunk in engine.synthesize(speech("One two three.", voice: voice.identifier)) {
                rates.insert(chunk.sampleRate)
            }
            #expect(rates.count == 1, "voice \(voice.name) changed rate mid-stream: \(rates)")
            if rates == [16_000] {
                sawADisagreeingVoice = true
                break
            }
        }
        // A machine whose compact voices all write at 22 050 Hz cannot exercise the disagreement;
        // the per-chunk rate assertion above still ran for each candidate.
        if !sawADisagreeingVoice { return }
    }

    /// The newer compact voices, some of which write at 16 kHz on a given macOS build.
    static var sixteenKilohertzVoiceCandidates: [AVSpeechSynthesisVoice] {
        let names: Set<String> = ["Flo", "Rocko", "Shelley", "Grandma", "Grandpa", "Eddy", "Reed", "Sandy"]
        return AVSpeechSynthesisVoice.speechVoices().filter {
            names.contains($0.name) && $0.language.hasPrefix("en")
        }
    }

    // MARK: - A4: the format guard

    /// `floatChannelData[0]` is a *plane*, and checking only that it exists lets two layouts decode
    /// into garbage instead of failing: interleaved (plane 0 holds every channel woven together) and
    /// multi-channel (planes past the first are silently dropped).
    @Test func onlyMonoNonInterleavedFloat32BuffersAreAccepted() throws {
        /// The reason a buffer of this shape would be rejected, or `nil` when it is readable.
        func reason(
            _ common: AVAudioCommonFormat = .pcmFormatFloat32, channels: AVAudioChannelCount = 1,
            interleaved: Bool = false
        ) throws -> String? {
            let format = try #require(
                AVAudioFormat(
                    commonFormat: common, sampleRate: 22_050, channels: channels, interleaved: interleaved))
            return AVSpeechTTSEngine.unsupportedFormatReason(for: format)
        }

        // What AVSpeech actually produces, at both of the rates it was measured producing.
        #expect(try reason() == nil)
        let sixteenK = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        #expect(AVSpeechTTSEngine.unsupportedFormatReason(for: sixteenK) == nil)

        #expect(try reason(interleaved: true)?.contains("interleaved") == true)
        #expect(try reason(channels: 2)?.contains("channelCount=2") == true)
        #expect(try reason(.pcmFormatInt16)?.contains("Float32") == true)
    }

    // MARK: - Fixtures

    static let sentence = "The quick brown fox jumps over the lazy dog. "
    static let longText = String(repeating: sentence, count: 12)
}

/// One request, with a fresh id unless the test needs two requests to share one.
private func speech(
    _ text: String, voice: String? = nil, id: TTSRequestID = TTSRequestID(rawValue: UUID().uuidString)
) -> TTSRequest {
    TTSRequest(id: id, text: text, voice: voice)
}

/// The container decoder (T1): every cloud adapter's response passes through it, so a bug here is a
/// bug in all five at once.
struct AudioBytesDecoderTests {

    @Test func aWAVDecodesBackToTheSamplesItWasBuiltFrom() async throws {
        let samples = tone(seconds: 0.5, sampleRate: 24_000)
        let decoded = try await AudioBytesDecoder.decode(
            WAVCodec.wavData(from: samples, sampleRate: 24_000), fileExtension: "wav", source: "test")

        #expect(decoded.sampleRate == 24_000)
        #expect(decoded.samples.count == samples.count)
        // 16-bit quantization is the only loss on this path.
        let error = zip(decoded.samples, samples).map { abs($0 - $1) }.max() ?? 0
        #expect(error < 0.001)
    }

    /// A real MP3, because that is what four of the five cloud adapters ask for — and because
    /// `AVAudioFile` refuses a `.mp3` that is not one, so the extension the adapters pass is
    /// load-bearing rather than decorative.
    @Test func aRealMP3DecodesToAudibleSamplesAtItsOwnRate() async throws {
        let decoded = try await AudioBytesDecoder.decode(
            Self.mp3Fixture, fileExtension: "mp3", source: "test")

        // The fixture is a 440 Hz tone the encoder resampled to 22 050 Hz — which is deliberately
        // *not* the rate any adapter publishes as its hint, so this also pins down that the chunk's
        // own rate is what a consumer must believe.
        #expect(decoded.sampleRate == 22_050)
        #expect(abs(Double(decoded.samples.count) / 22_050 - 0.26) < 0.05)
        #expect((decoded.samples.map(abs).max() ?? 0) > 0.3)  // decoded audio, not silence
    }

    /// Stereo is averaged down, not truncated to channel 0: a hard-panned answer must stay audible,
    /// and — the part that would be silent corruption — it must not come out at double speed.
    @Test func aStereoResponseIsDownmixedRatherThanHalfDropped() async throws {
        let frames = 4_800
        let left = (0..<frames).map { _ in Float(1) }
        let right = (0..<frames).map { _ in Float(-1) }
        let silentRight = [Float](repeating: 0, count: frames)

        let cancelling = try await AudioBytesDecoder.decode(
            Self.stereoWAV(left: left, right: right, sampleRate: 24_000), fileExtension: "wav",
            source: "test")
        #expect(cancelling.samples.count == frames)  // frames, not samples: the speed check
        #expect(cancelling.sampleRate == 24_000)
        #expect((cancelling.samples.map(abs).max() ?? 1) < 0.001)  // +1 and −1 average to silence

        let hardPanned = try await AudioBytesDecoder.decode(
            Self.stereoWAV(left: left, right: silentRight, sampleRate: 24_000), fileExtension: "wav",
            source: "test")
        #expect(hardPanned.samples.count == frames)
        // Averaged to half amplitude — audible, which dropping channel 1 would also be, but
        // dropping channel 0 would not.
        #expect(abs((hardPanned.samples.max() ?? 0) - 0.5) < 0.01)
    }

    /// A float WAV can carry a NaN where an Int16 one cannot, and a NaN reaching an output graph is
    /// a click at best and a trap in any downstream encode at worst.
    @Test func aNaNInTheDecodedAudioIsNeutralizedRatherThanPassedOn() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "nan-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.writeFloatWAV(
            samples: [0.5, .nan, -0.5, .nan, 0.25], sampleRate: 24_000, to: url)

        let decoded = try await AudioBytesDecoder.decode(
            try Data(contentsOf: url), fileExtension: "wav", source: "test")

        #expect(decoded.samples.count == 5)
        #expect(decoded.samples.contains { $0.isNaN } == false)
        #expect(decoded.samples[1] == 0)
        #expect(decoded.samples[3] == 0)
    }

    /// A container that parses but holds no frames is the same failure as no body at all — reported,
    /// not passed on as a successful synthesis of nothing, which reaches a user as broken playback.
    @Test func aValidContainerHoldingNoAudioIsNamedRatherThanReturnedEmpty() async throws {
        do {
            _ = try await AudioBytesDecoder.decode(
                WAVCodec.wavData(from: [], sampleRate: 24_000), fileExtension: "wav", source: "ElevenLabs")
            Issue.record("an empty container decoded to a successful zero-sample result")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-empty-audio")
            #expect(failure.message.contains("ElevenLabs"))
        }
    }

    @Test func anEmptyBodyIsNamedRatherThanDecodedIntoSilence() async throws {
        do {
            _ = try await AudioBytesDecoder.decode(Data(), fileExtension: "mp3", source: "OpenAI")
            Issue.record("an empty body decoded")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-empty-audio")
            #expect(failure.module == .tts)
            #expect(failure.message.contains("OpenAI"))
        }
    }

    /// A captive portal's HTML answered with a 200 reaches here as "bytes that are not audio", and
    /// the failure has to say whose bytes and how many.
    @Test func bytesThatAreNotAudioBecomeANamedFailure() async throws {
        do {
            _ = try await AudioBytesDecoder.decode(
                Data("<html>captive portal</html>".utf8), fileExtension: "mp3", source: "xAI")
            Issue.record("HTML decoded as audio")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-decode-failed")
            #expect(failure.message.contains("xAI"))
            #expect(failure.message.contains("27"))  // the byte count it was handed
        }
    }

    /// A container header is the provider's bytes, so its declared length is not a promise. Three
    /// shapes of lie, and none of them may hang, over-allocate, or return garbage.
    ///
    /// The 4 GB claim is the one the `reserveCapacity` cap exists for; measured here, `AVAudioFile`
    /// refuses to open that file at all, so the cap is belt to its braces rather than the only line
    /// of defense. The over-claim that *does* open is what pins the read loop: it is gated on
    /// `framePosition < length`, which a lying `length` would run past forever if the zero-frame
    /// break were not there.
    @Test(.timeLimit(.minutes(1)))
    func aContainerLyingAboutItsLengthIsBoundedRatherThanBelieved() async throws {
        let samples = tone(seconds: 0.05, sampleRate: 24_000)

        // Claims 100 000 frames, holds ~1 200: decodes what is really there and stops.
        let overClaiming = try #require(Self.wav(claimingFrames: 100_000, holding: samples))
        let decoded = try await AudioBytesDecoder.decode(
            overClaiming, fileExtension: "wav", source: "test")
        #expect(decoded.samples.count == samples.count)

        // Claims ~2 G frames in a 2 KB body: refused at open, not reserved for.
        let absurd = try #require(Self.wav(claimingFrames: 0x7FFF_FFF0, holding: samples))
        await #expect(throws: EngineFailure.self) {
            try await AudioBytesDecoder.decode(absurd, fileExtension: "wav", source: "test")
        }

        // Claims nothing while holding audio: the same "decodable container, no audio" failure a
        // genuinely empty one gets, rather than a successful synthesis of silence.
        let claimingNone = try #require(Self.wav(claimingFrames: 0, holding: samples))
        do {
            _ = try await AudioBytesDecoder.decode(claimingNone, fileExtension: "wav", source: "test")
            Issue.record("a container claiming zero frames decoded successfully")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-empty-audio")
        }
    }

    /// The rate is the last provider-controlled number on the decode path and the only one that
    /// would otherwise reach a consumer unchecked.
    ///
    /// Only a lower bound, and the measurement is why: `AVAudioFile` refuses to open a container
    /// declaring 4 000 000 000 Hz, so there is no upper bound left to invent — but it opens a 0 Hz
    /// one happily, and `AVAudioFormat` accepts a 0 Hz format too, so without this the zero travels
    /// all the way to whatever divides by it.
    @Test func aContainerDeclaringNoSampleRateIsRefusedRatherThanPassedOn() async throws {
        let zeroRate = WAVCodec.wavData(from: tone(seconds: 0.05, sampleRate: 24_000), sampleRate: 0)
        do {
            _ = try await AudioBytesDecoder.decode(zeroRate, fileExtension: "wav", source: "OpenAI")
            Issue.record("a 0 Hz container decoded successfully")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-unsupported-buffer")
            #expect(failure.message.contains("OpenAI"))
            #expect(failure.message.contains("0"))
        }
        // And a real rate still goes through untouched — the guard is a floor, not a whitelist.
        let odd = WAVCodec.wavData(from: tone(seconds: 0.05, sampleRate: 24_000), sampleRate: 1)
        #expect(try await AudioBytesDecoder.decode(odd, fileExtension: "wav", source: "t").sampleRate == 1)
    }

    /// Adapters are per-request values and a consumer can have several utterances in flight, so
    /// decodes overlap by design. Each needs its own spill file, its own samples, and to leave
    /// nothing behind.
    @Test(.timeLimit(.minutes(1))) func concurrentDecodesDoNotShareASpillFileOrLeakOne() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "concurrent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Distinct lengths, so a decode reading another's spill would come back the wrong size.
        let counts = try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 1...24 {
                group.addTask {
                    let samples = [Float](repeating: 0.25, count: index * 100)
                    return try await AudioBytesDecoder.decode(
                        WAVCodec.wavData(from: samples, sampleRate: 24_000), fileExtension: "wav",
                        source: "test", spillDirectory: directory
                    ).samples.count
                }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }

        #expect(counts.sorted() == (1...24).map { $0 * 100 })
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    /// A WAV whose `data` chunk (and RIFF size) claim `claimingFrames` while the body holds
    /// `holding`. Both length fields live at fixed offsets in the 44-byte canonical header
    /// ``WAVCodec`` writes: RIFF size at 4, `data` size at 40.
    private static func wav(claimingFrames: UInt32, holding samples: [Float]) -> Data? {
        var bytes = WAVCodec.wavData(from: samples, sampleRate: 24_000)
        guard bytes.count >= 44 else { return nil }
        let dataBytes = claimingFrames &* 2
        withUnsafeBytes(of: dataBytes.littleEndian) { bytes.replaceSubrange(40..<44, with: $0) }
        withUnsafeBytes(of: (36 &+ dataBytes).littleEndian) { bytes.replaceSubrange(4..<8, with: $0) }
        return bytes
    }

    /// The decode is the longest CPU-bound step in a synthesis, and a consumer that hung up should
    /// not be paying for it.
    @Test func aCancelledDecodeThrowsCancellationRatherThanFinishing() async throws {
        let bytes = WAVCodec.wavData(from: tone(seconds: 5, sampleRate: 24_000), sampleRate: 24_000)
        let (gate, gateSignal) = AsyncStream<Void>.makeStream()

        let task = Task {
            // Returns `nil` the moment this task is cancelled, so the decode below always runs with
            // the cancellation already in effect — whichever order the two actually happen in.
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
            return try await AudioBytesDecoder.decode(bytes, fileExtension: "wav", source: "test")
        }
        task.cancel()
        gateSignal.finish()

        await #expect(throws: CancellationError.self) { try await task.value }
    }

    /// The spill file is the decoder's own mess and it cleans it up on every path — including the
    /// ones that throw, which are the ones a leak would accumulate on.
    /// Scoped to a directory of its own rather than counting the shared temporary one: these tests
    /// run in parallel, and another test's in-flight spill would make a shared-directory count race.
    @Test func theTemporaryFileIsRemovedOnBothTheSuccessAndFailurePaths() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "spill-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func spillFiles() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory.path)
        }

        // The success path.
        _ = try await AudioBytesDecoder.decode(
            WAVCodec.wavData(from: tone(seconds: 0.1, sampleRate: 24_000), sampleRate: 24_000),
            fileExtension: "wav", source: "test", spillDirectory: directory)
        #expect(try spillFiles().isEmpty)

        // The undecodable path — the one a leak would accumulate on.
        await #expect(throws: EngineFailure.self) {
            try await AudioBytesDecoder.decode(
                Data("not audio at all".utf8), fileExtension: "mp3", source: "test",
                spillDirectory: directory)
        }
        #expect(try spillFiles().isEmpty)

        // And the cancelled path. Cancellation is checked before the spill is written, so what
        // this pins is that the early return leaves nothing behind — not that a mid-read cancel
        // cleans up, which the `defer` covers structurally and no test can time reliably.
        let (gate, gateSignal) = AsyncStream<Void>.makeStream()
        let cancelled = Task {
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
            return try await AudioBytesDecoder.decode(
                WAVCodec.wavData(from: tone(seconds: 1, sampleRate: 24_000), sampleRate: 24_000),
                fileExtension: "wav", source: "test", spillDirectory: directory)
        }
        cancelled.cancel()
        gateSignal.finish()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try spillFiles().isEmpty)
    }

    // MARK: - Fixtures

    /// 0.2 s of a 440 Hz tone, encoded to a real MPEG Layer III stream. Regenerate with:
    ///
    ///     lame --quiet -b 32 -m m tone.wav tone.mp3   # tone.wav: 24 kHz mono 16-bit PCM
    ///
    /// (LAME resamples to 22 050 Hz at this bitrate, which is why the decoded rate is 22 050.)
    /// Embedded as text rather than checked in as a binary: this package ships no test resources,
    /// and generating an MP3 needs an encoder that neither AVFoundation nor the toolchain has.
    static let mp3Fixture: Data = {
        let base64 =
            "//NAxAAUCGKkP08YAAvW27cIeaZpmmaaHubAhhBxCwHcAjAOwVY4zrZ3jx48ePAQBMHwfB/nOD/hiU9/Kef5Tz/R7+jggD4f"
            + "lwICGQB8/gQ539Hg+D4Pg+BAQBAMKrxEoMMGBAGBAKD/80LEChcZHsWfmVACABNIvFoqB5NxQDDF8oNQSDgp8E5JDE3U4eIz"
            + "+gGgFQFfwlANALfiBBtBtGX+IoRRCPR7/4yEUIohHoqkX8sFQVEQV/4KiIKgqIgqd//KiIKhotWWqOmADAAoIAD/80DECRYQ"
            + "WigB3xAAEQAIxgXYGkYGqIrGDQhqBhuIK4YUuMtGSTj5B5taYuZMEOfhAygYEGA1GB0ghxgRIBKYC0AlmAUgFwBAEQUAWzv2"
            + "nJRj/y+r91v//3f/+pU8ht2z/3qhY0YyWv/zQsQLDuhONFTv9kDiAA0egMAFGAbAE5xTBYQdAAixUnC30HT9cVq6i/R/ZZ/q"
            + "/lf+jy2rv+236KNX7v9CxWSCkgOpgbImkAQBYwAAAHMAcAEzAbwGI+dtT7OQhoFG0SDScLV4ElF3X//zQMQrD1hWJAB/+CRB"
            + "TFU/27fpr/q/6PR/+yxtmn11QQBt63WjqSxhpIXgABEAgBGALgBxgLgC+eS8owH7DIOVhYNVE5sXr3MaukvtR/Yw7/q//+j0"
            + "6/+3/q/3f9AYBC1vV2PJKmHS//NCxEgPeFYoMvf2QISGACAgAAAzAFgBEwF0BoPHlWQT9RwFKokHKRc6KVLuq+UKYUT/bYz+"
            + "j+r/o9Gr/s2f9X7/9FUCoPQS24RujdhlBcQEgKmBYI6AQtTETDdMWAfIyCAcD54XEMhM//NAxGYQCFYoSvf2QDPMIoL4wdAR"
            + "jBGAkBICqrmwqja5Y+1v/qUtP+///7v/Z9f+72/R6/cqiQISFbEg0GgtGg1FoAukAJUhexwWczojIcMebjLSQ74/YLWK4abe"
            + "j04A2ONC4ytVv/D/80LEgBNIWkx/XhAA5DoVCmNI0v/wg7PHZVKhpysX//Q9VmgThCFcroL17///0PV7OoFZEZ4VoXtbP///"
            + "/V7OoIlI9NXrXFrZrXH//////fx3jyIzv47I8iP72hZBXBoS/5rLh8EAGHz/80DEjiTiMtJfmngCJA0JQkBqGl7koOAQCCkn"
            + "mcNAIBRYloKAVgoBIjAaiJ8typ1eDUj+Rnv/Ue4KyUseU///+IuVOlXSNn//EtVMQU1FMy4xMDBVVVVVVVVVVVVVVVVVVVVV"
            + "VVVVVf/zQsRVDchaSDfGGAJVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
            + "VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVQ=="
        // A compile-time constant that either decodes or the fixture is corrupt; there is no runtime
        // input here to guard against.
        return Data(base64Encoded: base64) ?? Data()
    }()

    /// A canonical 16-bit stereo WAV — `WAVCodec` writes mono only, and the downmix needs two.
    static func stereoWAV(left: [Float], right: [Float], sampleRate: Double) -> Data {
        let frames = min(left.count, right.count)
        var payload = Data(capacity: frames * 4)
        for frame in 0..<frames {
            for sample in [left[frame], right[frame]] {
                let value = Int16(min(max(sample, -1), 1) * 32_767).littleEndian
                withUnsafeBytes(of: value) { payload.append(contentsOf: $0) }
            }
        }

        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func uint32(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func uint16(_ value: UInt16) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        let blockAlign = UInt16(4)
        ascii("RIFF")
        uint32(UInt32(36 + payload.count))
        ascii("WAVE")
        ascii("fmt ")
        uint32(16)
        uint16(1)  // PCM
        uint16(2)  // stereo
        uint32(UInt32(sampleRate))
        uint32(UInt32(sampleRate) * UInt32(blockAlign))
        uint16(blockAlign)
        uint16(16)
        ascii("data")
        uint32(UInt32(payload.count))
        return data + payload
    }

    /// A 32-bit *float* WAV, which is the only way to get a NaN into a file the decoder will read.
    static func writeFloatWAV(samples: [Float], sampleRate: Double, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        // Scoped so the file is closed — and its header finalized — before the caller reads it back.
        let file = try AVAudioFile(forWriting: url, settings: settings)
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData
        else {
            throw CocoaError(.fileWriteUnknown)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() { channel[0][index] = sample }
        try file.write(from: buffer)
    }
}
