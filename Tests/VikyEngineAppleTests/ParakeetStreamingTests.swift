import FluidAudio
import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleFluidSTT
@testable import VikyEngineAppleSTTSupport

/// Phase 6's streaming loop, driven through the decode seam with a scripted decoder — no model, no
/// audio hardware. The scripted passes follow the audited FluidAudio 0.15.5 token convention: a
/// word-start token carries a leading space.
private actor DecodeCallCounter {
    private(set) var calls = 0

    func record() { calls += 1 }
}

/// Records the sample count of every decode, in order, so a test can pin what the loop hands the
/// model rather than only what it returns.
private actor DecodeSampleCounts {
    private(set) var counts: [Int] = []

    func record(_ audio: STTAudioSource) {
        guard case .samples(let samples, _) = audio else { return }
        counts.append(samples.count)
    }
}

private actor CumulativeDecoder {
    private var calls = 0

    func decode(_ audio: STTAudioSource) -> ASRResult {
        calls += 1
        let first = ["one.", "two.", "three.", "four.", "five.", "six.", "tail"]
        let second = ["five.", "six.", "seven.", "eight.", "nine.", "ten.", "tail"]
        let words = calls <= 3 ? first : second
        let timings = words.enumerated().map { index, word in
            TokenTiming(
                token: " \(word)", tokenId: index,
                startTime: Double(index) * 0.5, endTime: Double(index) * 0.5 + 0.4,
                confidence: 0.9)
        }
        let count: Int
        if case .samples(let samples, _) = audio { count = samples.count } else { count = 0 }
        return ASRResult(
            text: words.joined(separator: " "), confidence: 0.9,
            duration: Double(count) / 16_000, processingTime: 0.01, tokenTimings: timings)
    }
}

@Suite("ParakeetStreaming")
struct ParakeetStreamingTests {

    /// The first three windows share six committed words but add different unstable tails. The
    /// final decode sees only the one-second tail after the engine trims the locked prefix, so this
    /// script catches a finalizer that decodes the tail and then appends the locked text twice. The
    /// tail is the fourth call: with every decode padded, the trimmed tail and the first window are
    /// the same length, so call order is what separates them.
    private actor ScriptedDecoder {
        private(set) var calls = 0
        private(set) var languageCodes: [String?] = []
        private(set) var sampleCounts: [Int] = []

        func decode(_ audio: STTAudioSource, language: Language?) -> ASRResult {
            calls += 1
            languageCodes.append(language?.rawValue)
            let sampleCount: Int
            if case .samples(let samples, _) = audio {
                sampleCount = samples.count
            } else {
                sampleCount = 0
            }
            sampleCounts.append(sampleCount)
            let words: [String]
            if calls > 3 {
                words = ["five.", "six."]
            } else {
                words = ["one.", "two.", "three.", "four.", "five.", "six.", "tail\(calls)."]
            }
            let timings = words.enumerated().map { index, word in
                TokenTiming(
                    token: " \(word)", tokenId: index,
                    startTime: Double(index) * 0.5, endTime: Double(index) * 0.5 + 0.4,
                    confidence: 0.9)
            }
            return ASRResult(
                text: words.joined(separator: " "), confidence: 0.9,
                duration: Double(sampleCount) / 16_000, processingTime: 0.01, tokenTimings: timings)
        }
    }

    @Test("preview until the third agreeing pass, then a lock at the third-from-last ender, then a final")
    func previewLockFinalPromotion() async throws {
        let script = ScriptedDecoder()
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            hints: STTHintStore(STTHints(language: "en")),
            streaming: true,
            decode: { audio, language in await script.decode(audio, language: language) })

        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))

        // Three cadence-sized chunks: one decode each; the third converges the agreement window.
        let second = [Float](repeating: 0, count: 16_000)
        feed.yield(second)
        feed.yield(second)
        feed.yield(second)
        feed.finish()

        var collected: [STTResult] = []
        for try await result in results { collected.append(result) }

        // Two previews, one lock, one final — a promotion that never locks, or a cadence that
        // decodes on every chunk regardless of size, changes this shape.
        #expect(collected.map(\.state) == [.preview, .preview, .locked, .final])
        // The lock is the committed prefix: through the third-from-last sentence ender, never the
        // unstable tail.
        #expect(collected[2].text == "one. two. three. four.")
        // The final is the whole utterance, not just the uncommitted remainder.
        #expect(collected[3].text == "one. two. three. four. five. six.")
        // Three cadence decodes plus the final full decode.
        #expect(await script.calls == 4)
        #expect(await script.languageCodes == ["en", "en", "en", "en"])
        // The 1 s, 2 s and 3 s windows, then the 1 s remainder left after the lock trimmed two
        // seconds off the buffer — each carrying one second of trailing silence.
        #expect(await script.sampleCounts == [32_000, 48_000, 64_000, 32_000])
    }

    /// R9 — the streaming tail is a hard cut at key-up, so it needs the same trailing pad the
    /// cadence windows have always had. No token timings here means nothing ever locks, so the tail
    /// is the whole buffer and its padded length is unambiguous.
    @Test("the final tail decode carries the same trailing silence as every window")
    func tailDecodeIsPadded() async throws {
        let counts = DecodeSampleCounts()
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            streaming: true,
            decode: { audio, _ in
                await counts.record(audio)
                return ASRResult(
                    text: "uncommitted", confidence: 0.9, duration: 1, processingTime: 0.01)
            })

        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        let second = [Float](repeating: 0, count: 16_000)
        for _ in 0..<3 { feed.yield(second) }
        feed.finish()
        for try await _ in results {}

        // Three windows of 1, 2 and 3 seconds, then the untrimmed 3 s tail: every one padded once.
        #expect(await counts.counts == [32_000, 48_000, 64_000, 64_000])
    }

    @Test("locked streaming results keep the cumulative prefix")
    func lockedResultsAreCumulative() async throws {
        let script = CumulativeDecoder()
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            streaming: true,
            decode: { audio, _ in await script.decode(audio) })
        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        let second = [Float](repeating: 0, count: 16_000)
        for _ in 0..<6 { feed.yield(second) }
        feed.finish()

        var locked: [String] = []
        for try await result in results where result.state == .locked { locked.append(result.text) }
        #expect(locked.count == 2)
        #expect(locked[1].hasPrefix(locked[0]))
    }

    /// Five ender-terminated words — the tightest shape the commit boundary can take, where the
    /// locked prefix runs to within two words of the pass. The buffer is trimmed to the commit's
    /// `throughSeconds`, so a frontier that pointed at a word the lock already delivered would
    /// decode that word again into the tail and put it in the transcript twice.
    @Test("a commit that runs to the end of the pass delivers no word twice")
    func aTightCommitBoundaryDoesNotDuplicateAWord() async throws {
        let script = TightBoundaryDecoder()
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            streaming: true,
            decode: { audio, _ in await script.decode(audio) })

        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        let second = [Float](repeating: 0, count: 16_000)
        for _ in 0..<3 { feed.yield(second) }
        feed.finish()

        var collected: [STTResult] = []
        for try await result in results { collected.append(result) }

        let locked = try #require(collected.first { $0.state == .locked })
        #expect(locked.text == "one. two. three.")
        // The frontier is "four."'s start, so the tail decodes from there — the lock's last word
        // ("three.") is behind the trim and cannot come back.
        #expect(await script.tailStartSeconds == 1.5)

        let final = try #require(collected.last)
        #expect(final.state == .final)
        #expect(final.text == "one. two. three. four. five.")
        let words = final.text.split(separator: " ").map(String.init)
        #expect(words.count == Set(words).count, "a word was delivered twice: \(final.text)")
    }

    /// Five words, every one an ender, identical on every cadence pass; the tail decode returns
    /// only what the lock left behind. `tailStartSeconds` records where the trimmed buffer began,
    /// which is the frontier the agreement reported.
    private actor TightBoundaryDecoder {
        private(set) var calls = 0
        private(set) var tailStartSeconds: Double?

        func decode(_ audio: STTAudioSource) -> ASRResult {
            calls += 1
            let sampleCount: Int
            if case .samples(let samples, _) = audio { sampleCount = samples.count } else { sampleCount = 0 }
            let words: [String]
            if calls > 3 {
                // The window fed three 1 s chunks and 1 s of trailing pad; whatever is left after
                // the trim says where the frontier landed.
                tailStartSeconds = 4.0 - Double(sampleCount) / 16_000
                words = ["four.", "five."]
            } else {
                words = ["one.", "two.", "three.", "four.", "five."]
            }
            let timings = words.enumerated().map { index, word in
                TokenTiming(
                    token: " \(word)", tokenId: index,
                    startTime: Double(index) * 0.5, endTime: Double(index) * 0.5 + 0.4,
                    confidence: 0.9)
            }
            return ASRResult(
                text: words.joined(separator: " "), confidence: 0.9,
                duration: Double(sampleCount) / 16_000, processingTime: 0.01, tokenTimings: timings)
        }
    }

    @Test("vocabulary beyond the correction cap is named at the Parakeet boundary")
    func vocabularyCapIsReported() async throws {
        let terms = (0..<201).map { "term\($0)" }
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            hints: STTHintStore(STTHints(terms: terms)), streaming: true,
            decode: { _, _ in
                ASRResult(text: "unused", confidence: 0.9, duration: 1, processingTime: 0.01)
            })
        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        feed.finish()

        do {
            for try await _ in results {}
            Issue.record("an over-cap vocabulary unexpectedly completed")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-vocabulary-too-large")
            #expect(failure.message.contains("max_terms=200"))
            #expect(failure.message.contains("asked=201"))
        }
    }

    @Test("a provider timing beyond the buffered window cannot trap the stream")
    func commitBeyondBufferEndDoesNotTrap() async throws {
        let words = ["one.", "two.", "three.", "four.", "five.", "tail"]
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            streaming: true,
            decode: { audio, _ in
                let timings = words.enumerated().map { index, word in
                    TokenTiming(
                        token: " \(word)", tokenId: index,
                        startTime: index < 3 ? Double(index) * 0.5 : 100,
                        endTime: 120, confidence: 0.9)
                }
                let sampleCount: Int
                if case .samples(let samples, _) = audio {
                    sampleCount = samples.count
                } else {
                    sampleCount = 0
                }
                return ASRResult(
                    text: words.joined(separator: " "), confidence: 0.9,
                    duration: Double(sampleCount) / 16_000, processingTime: 0.01,
                    tokenTimings: timings)
            })

        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        let second = [Float](repeating: 0, count: 16_000)
        feed.yield(second)
        feed.yield(second)
        feed.yield(second)
        feed.finish()

        var collected: [STTResult] = []
        for try await result in results { collected.append(result) }

        #expect(collected.map(\.state) == [.preview, .preview, .locked, .final])
        #expect(collected.last?.text == "one. two. three.")
    }

    @Test func previewDecodesStopPastBudgetWithoutCommit() async throws {
        let counter = DecodeCallCounter()
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            streaming: true,
            decode: { audio, _ in
                await counter.record()
                let sampleCount: Int
                if case .samples(let samples, _) = audio {
                    sampleCount = samples.count
                } else {
                    sampleCount = 0
                }
                return ASRResult(
                    text: "uncommitted", confidence: 0.9,
                    duration: Double(sampleCount) / 16_000, processingTime: 0.01)
            })

        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        let second = [Float](repeating: 0, count: 16_000)
        for _ in 0..<61 { feed.yield(second) }
        feed.finish()

        var collected: [STTResult] = []
        for try await result in results { collected.append(result) }

        #expect(await counter.calls == 61)
        #expect(collected.dropLast().allSatisfy { $0.state == .preview })
        #expect(collected.last?.state == .final)

    }

    /// A speaker saying one distinct unpunctuated word a second, decoded from wherever the engine's
    /// window starts. The chunk fed for second *i* is filled with the value `i`, so the fake reads
    /// the window's absolute start out of the audio the way the real decoder reads it out of the
    /// signal — which is what makes "no word is delivered twice" a claim about the frontier rather
    /// than about the script.
    private actor TimeStampedDecoder {
        private let words: [String]

        init(words: [String] = (0..<30).map { "w\($0)" }) {
            self.words = words
        }

        func decode(_ audio: STTAudioSource) -> ASRResult {
            guard case .samples(let samples, let rate) = audio, let first = samples.first else {
                return ASRResult(text: "", confidence: 0.9, duration: 0, processingTime: 0.01)
            }
            let windowStart = Double(first)
            let windowEnd = windowStart + Double(samples.count) / rate
            let spoken = words.indices
                .filter { Double($0) >= windowStart && Double($0) < windowEnd }
            let timings = spoken.enumerated().map { index, second in
                let start = Double(second) - windowStart
                return TokenTiming(
                    token: " \(words[second])", tokenId: index,
                    startTime: start, endTime: start + 0.4, confidence: 0.9)
            }
            return ASRResult(
                text: spoken.map { words[$0] }.joined(separator: " "), confidence: 0.9,
                duration: Double(samples.count) / rate, processingTime: 0.01, tokenTimings: timings)
        }
    }

    private func spokenSeconds(_ range: ClosedRange<Int>) -> String {
        range.map { "w\($0)" }.joined(separator: " ")
    }

    /// R12 — unpunctuated dictation never reaches the ender rule, so without the hard max nothing
    /// locks and the live transcript reflows until the preview budget stops the decodes.
    @Test("an unpunctuated take locks its agreed prefix once the window reaches the hard max")
    func hardMaxLocksWithoutASentenceEnder() async throws {
        let script = TimeStampedDecoder()
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            streaming: true,
            decode: { audio, _ in await script.decode(audio) })

        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        for second in 0..<22 { feed.yield([Float](repeating: Float(second), count: 16_000)) }
        feed.finish()

        var collected: [STTResult] = []
        for try await result in results { collected.append(result) }
        let states = collected.map(\.state)

        // One lock, and it arrives on the decode where the uncommitted window first reaches 20 s —
        // the twentieth, after nineteen previews.
        #expect(states.filter { $0 == .locked } == [.locked])
        #expect(states.firstIndex(of: .locked) == 19)
        #expect(states.last == .final)
        // The agreed prefix minus its last word: w18 stays in the window.
        #expect(collected[19].text == spokenSeconds(0...17))
        // The final joins the locked text to the tail decode with no word on both sides of the seam.
        #expect(collected.last?.text == spokenSeconds(0...22))
    }

    @Test("below the hard max the same unpunctuated take only previews")
    func belowTheHardMaxNothingLocks() async throws {
        let script = TimeStampedDecoder()
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            streaming: true,
            decode: { audio, _ in await script.decode(audio) })

        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        for second in 0..<10 { feed.yield([Float](repeating: Float(second), count: 16_000)) }
        feed.finish()

        var states: [STTResultState] = []
        for try await result in results { states.append(result.state) }

        #expect(states.contains(.locked) == false)
        #expect(states.last == .final)
    }

    @Test("nil token timings never commit — previews only, then the final")
    func nilTimingsNeverLock() async throws {
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            streaming: true,
            decode: { _, _ in
                ASRResult(text: "no timings here", confidence: 0.9, duration: 1, processingTime: 0.01)
            })

        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let results = engine.transcribe(.stream(chunks, sampleRate: 16_000))

        let second = [Float](repeating: 0, count: 16_000)
        for _ in 0..<4 { feed.yield(second) }
        feed.finish()

        var states: [STTResultState] = []
        for try await result in results { states.append(result.state) }

        // Four passes with no word evidence must never promote past preview.
        #expect(states == [.preview, .preview, .preview, .preview, .final])
    }

    private func results(
        hints: STTHints, seconds: Int,
        decode: @escaping @Sendable (STTAudioSource, Language?) async throws -> ASRResult
    ) async throws -> [STTResult] {
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory, hints: STTHintStore(hints),
            streaming: true, decode: decode)
        let (chunks, feed) = AsyncStream<[Float]>.makeStream()
        let stream = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        for second in 0..<seconds { feed.yield([Float](repeating: Float(second), count: 16_000)) }
        feed.finish()
        var collected: [STTResult] = []
        for try await result in stream { collected.append(result) }
        return collected
    }

    private func expectEveryLockPrefixesWhatFollows(
        _ results: [STTResult], sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for (index, lock) in results.enumerated() where lock.state == .locked {
            for later in results[(index + 1)...] {
                #expect(later.text.hasPrefix(lock.text), sourceLocation: sourceLocation)
            }
        }
    }

    @Test("a recased glossary term is locked in the casing the final keeps")
    func aRecasedTermIsLockedInItsFinalCasing() async throws {
        let script = ScriptedDecoder()
        let collected = try await results(hints: STTHints(terms: ["ONE"]), seconds: 3) { audio, language in
            await script.decode(audio, language: language)
        }

        #expect(collected.map(\.state) == [.preview, .preview, .locked, .final])
        #expect(collected[2].text == "ONE. two. three. four.")
        #expect(collected[3].text == "ONE. two. three. four. five. six.")
    }

    @Test("previews and locks after a corrected lock keep it as their prefix")
    func updatesAfterACorrectedLockKeepItsText() async throws {
        let script = CumulativeDecoder()
        let collected = try await results(hints: STTHints(terms: ["ONE"]), seconds: 6) { audio, _ in
            await script.decode(audio)
        }

        #expect(
            collected.map(\.state) == [.preview, .preview, .locked, .preview, .preview, .locked, .final])
        #expect(collected[2].text == "ONE. two. three. four.")
        expectEveryLockPrefixesWhatFollows(collected)
    }

    private static func wordsSplittingATermAtTheCommit(ninthWord: String) -> [String] {
        var words = (0..<30).map { "w\($0)" }
        words[9] = ninthWord
        words[17] = "code"
        words[18] = "x"
        return words
    }

    @Test("a term split by the commit stays a preview until the final corrects it")
    func aTermCutByTheCommitIsNotLocked() async throws {
        let words = Self.wordsSplittingATermAtTheCommit(ninthWord: "w9")
        let script = TimeStampedDecoder(words: words)
        let collected = try await results(hints: STTHints(terms: ["Codex"]), seconds: 22) { audio, _ in
            await script.decode(audio)
        }

        #expect(collected.dropLast().allSatisfy { $0.state == .preview })
        #expect(collected.dropLast().last?.text == words[0...22].joined(separator: " "))
        #expect(collected.last?.state == .final)
        #expect(collected.last?.text == (words[0...16] + ["Codex"] + words[19...22]).joined(separator: " "))
    }

    @Test("a lock stops at the last pause no glossary term can cross")
    func aLockStopsBeforeWordsATermCouldStillChange() async throws {
        let words = Self.wordsSplittingATermAtTheCommit(ninthWord: "w9,")
        let script = TimeStampedDecoder(words: words)
        let collected = try await results(hints: STTHints(terms: ["Codex"]), seconds: 22) { audio, _ in
            await script.decode(audio)
        }

        #expect(
            collected.filter { $0.state == .locked }.map(\.text) == [words[0...9].joined(separator: " ")])
        expectEveryLockPrefixesWhatFollows(collected)
        #expect(collected.last?.text == (words[0...16] + ["Codex"] + words[19...22]).joined(separator: " "))
    }

    @Test func hintsRewrittenAfterAStreamingTakeStartsDoNotReachIt() async throws {
        let script = ScriptedDecoder()
        let store = STTHintStore(STTHints(language: "en", terms: ["ONE"]))
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory, hints: store, streaming: true,
            decode: { audio, language in await script.decode(audio, language: language) })
        let (chunks, feed) = AsyncStream<[Float]>.makeStream()

        let stream = engine.transcribe(.stream(chunks, sampleRate: 16_000))
        store.set(STTHints(language: "fr", terms: ["TWO"]))
        for _ in 0..<3 { feed.yield([Float](repeating: 0, count: 16_000)) }
        feed.finish()
        var last: STTResult?
        for try await result in stream { last = result }

        #expect(await script.languageCodes == ["en", "en", "en", "en"])
        #expect(last?.text == "ONE. two. three. four. five. six.")
    }

    @Test func aDecoderThatCancelsItselfThrowsInsteadOfEndingSilently() async {
        await #expect(throws: CancellationError.self) {
            _ = try await results(hints: STTHints(), seconds: 1) { _, _ in throw CancellationError() }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [200, 201])
    func aLiveTakeEndsAtTheStopAtEitherSideOfTheVocabularyCap(_ distinctTerms: Int) async throws {
        let glossary = (0..<150).map { "glossary\($0)" }
        let snippetTriggers = (150..<distinctTerms).map { "snippet trigger \($0)" }
        let engine = ParakeetSTTEngine(
            modelsDirectory: FileManager.default.temporaryDirectory,
            hints: STTHintStore(STTHints(terms: glossary + snippetTriggers + [" GLOSSARY0 "])), streaming: true,
            decode: { _, _ in
                ASRResult(text: "hello there", confidence: 0.9, duration: 1, processingTime: 0.01)
            })
        var policy = SessionPolicy()
        policy.sttTimeoutSeconds = 0
        policy.levelEventInterval = 0
        policy.retainTakeAudio = true
        let session = try EngineSession(modules: EngineModules(audio: NullAudioInput(), stt: engine), policy: policy)
        let events = await session.events()
        let second = [Float](repeating: 0.5, count: 16_000)
        await session.send(.startTurn(origin: .human))
        await session.pushAudio(second)

        var secondsHeard = 0
        var transcripts: [String] = []
        var failures: [String] = []
        for await event in events {
            switch event {
            case .audioLevel:
                secondsHeard += 1
                if secondsHeard < 3 {
                    await session.pushAudio(second)
                } else {
                    await session.send(.stopTurn)
                }
            case .turnCompleted(_, let transcript, _): transcripts.append(transcript.text)
            case .turnFailed(_, let failure, _): failures.append(failure.code)
            default: break
            }
            if event == .sessionState(.idle) { break }
        }

        #expect(transcripts == (distinctTerms == 200 ? ["hello there"] : []))
        #expect(failures == (distinctTerms == 200 ? [] : ["stt-vocabulary-too-large"]))
        #expect(await session.takeAudio(for: 1)?.count == 48_000)
        await session.shutdown()
    }
}
