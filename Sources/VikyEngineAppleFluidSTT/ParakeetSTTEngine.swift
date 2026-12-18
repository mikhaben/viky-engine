import FluidAudio
import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// On-device transcription through NVIDIA Parakeet TDT v3 (CoreML, via FluidAudio).
///
/// A cheap per-take value (M1) over the shared ``ParakeetModelCache``, same shape as
/// ``WhisperKitSTTEngine``. Takes the samples API directly — no temp file, no resampling detour —
/// so the engine's Float32 interchange format reaches the model unchanged. Model files come from
/// ``ParakeetProvisioner``; this adapter only loads them.
public struct ParakeetSTTEngine: STTEngine {

    public let id = ModuleID(rawValue: "parakeet")

    /// Batch, like WhisperKit. Unlike WhisperKit the language list is finite and worth publishing:
    /// v3's token filter is script-aware over exactly these codes.
    public let capabilities: STTCapabilities

    /// The language authority for this engine (L3). Derived from FluidAudio's own `Language` enum,
    /// so it cannot drift from what the wire accepts.
    public static let languageSupport = STTLanguageSupport.parakeet

    private let modelsDirectory: URL
    private let hints: STTHintStore
    private let cache: ParakeetModelCache
    private let warmup: Bool
    private let streaming: Bool

    /// Cadence previews stop once the uncommitted window passes this many seconds. Receipt: preview
    /// cost grows linearly with window length (~30x one batch decode by 60s, measured in the
    /// 2026-08-21 audit); 60s caps worst-case preview work near 2x a batch decode. The final batch
    /// transcription is unaffected.
    public static let previewBudgetSeconds: Double = 60

    /// Trailing silence appended to the samples of **every** batch decode. A hard cut at the end of
    /// the audio reads to the model as a mid-utterance boundary and the last word is dropped
    /// (RealtimeSTT@f27ef8e); the streaming windows already carried this pad, and the streaming tail
    /// — a cut at key-up by construction — is the case that receipt describes most directly.
    package static let trailingSilenceSeconds: Double = 1.0

    /// The uncommitted streaming window locks its agreed prefix at this length even with no
    /// sentence ender in it. Unpunctuated dictation never reaches ``WordAgreement``'s ender rule,
    /// so without a hard max nothing locks and the live transcript reflows until
    /// ``previewBudgetSeconds`` stops decoding. Low confidence, audit me: 20 s is
    /// WhisperLiveKit's `simul_hard_max_s` (@67459c8) for a different workload.
    package static let hardMaxCommitSeconds: Double = 20

    /// The samples plus ``trailingSilenceSeconds`` of zeros. Applied exactly once per decode: the
    /// callers pad, ``realDecode(_:language:)`` never does.
    private static func padded(_ samples: [Float], rate: Double) -> [Float] {
        samples + repeatElement(Float(0), count: Int(trailingSilenceSeconds * rate))
    }

    /// The inverse: what the take itself measured. Every decode arrives padded, so a message about
    /// the input has to take the second of silence back off or it overstates the take.
    private static func unpaddedCount(_ count: Int, rate: Double) -> Int {
        max(0, count - Int(trailingSilenceSeconds * rate))
    }

    /// Decode seam (Phase 6). Nil means the real decoder (``realDecode(_:language:)``); tests
    /// inject a scripted decoder so the streaming loop is exercised without a model.
    private let decodeOverride: (@Sendable (STTAudioSource, Language?) async throws -> ASRResult)?

    /// The seam every decode goes through. The language is passed explicitly because FluidAudio's
    /// streaming decoder otherwise silently falls back to its automatic language choice.
    package func decode(_ audio: STTAudioSource, language: Language?) async throws -> ASRResult {
        let use = try STTModelAccess.beginOperation(in: ParakeetModelCache.resolvedModelDirectory(for: modelsDirectory))
        defer { use.finish() }
        if let decodeOverride { return try await decodeOverride(audio, language) }
        return try await realDecode(audio, language: language)
    }

    /// - Parameters:
    ///   - modelsDirectory: the directory handed to FluidAudio. Note that FluidAudio does not read
    ///     it directly — see ``ParakeetModelCache/resolvedModelDirectory(for:)``.
    ///   - hints: **this take's** hint store, read at transcribe-time. Parakeet takes no decoding
    ///     prompt, so only `language` is used.
    ///   - cache: where the model lives. Defaults to the process-wide one.
    ///   - warmup: when `true` (default) and `streaming` is `false`, ``prepare()`` decodes a bundled
    ///     warmup clip to fail-closed if the resident model produces no output.
    ///   - streaming: opt-in streaming (Phase 6). When `true`, warmup is skipped — a streaming
    ///     session warms itself on the first frame — and ``capabilities`` advertises `streaming`.
    ///   - decode: override the decoder (test seam only).
    public init(
        modelsDirectory: URL, hints: STTHintStore = STTHintStore(), cache: ParakeetModelCache = .shared,
        warmup: Bool = true, streaming: Bool = false,
        decode: (@Sendable (STTAudioSource, Language?) async throws -> ASRResult)? = nil
    ) {
        self.modelsDirectory = modelsDirectory
        self.hints = hints
        self.cache = cache
        self.warmup = warmup
        self.streaming = streaming
        self.capabilities = STTCapabilities(
            streaming: streaming, languages: STTLanguageSupport.parakeet.capabilityList,
            wantsSampleRate: Double(ASRConstants.sampleRate))
        self.decodeOverride = decode
    }

    public func isAvailable() async -> Bool {
        ParakeetModelCache.isInstalled(in: modelsDirectory)
    }

    public func loadModel() async throws(EngineFailure) {
        try await cache.load(modelsDirectory: modelsDirectory)
    }

    public func prepare() async throws(EngineFailure) {
        try await loadModel()
        guard warmup, streaming == false else { return }
        try await warmupIfBundled()
    }

    /// Decodes the bundled warmup clip once, so a broken model install fails the caller's
    /// `prepare()` closed rather than the first real take.
    private func warmupIfBundled() async throws(EngineFailure) {
        let samples = try WarmupClip.samples()
        let result: STTResult
        do {
            result = try await singleShot(.samples(samples, sampleRate: Double(ASRConstants.sampleRate)))
        } catch {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "stt-model-warmup-failed",
                message: "Parakeet warmup decode of \(modelsDirectory.lastPathComponent) failed",
                underlying: "\(error)")
        }
        guard result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "stt-model-warmup-failed",
                message: "Parakeet warmup decode of \(modelsDirectory.lastPathComponent) produced no "
                    + "output; the model install is broken")
        }
    }

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        if streaming, case .stream(let chunks, let sampleRate) = audio {
            return streamLoop(chunks: chunks, sampleRate: sampleRate)
        }
        return STTSingleShot.stream { try await self.singleShot(audio) }
    }

    // MARK: - Single shot

    private func singleShot(_ audio: STTAudioSource) async throws -> STTResult {
        let currentHints = hints.hints
        let language = Self.languageSupport.resolve(currentHints.language).flatMap(Language.init(rawValue:))
        let terms = try Self.validatedVocabularyTerms(currentHints.terms)

        let batch = try STTSingleShot.batchSamples(from: audio, engine: "ParakeetSTTEngine")
        try STTSingleShot.checkSampleRate(
            batch.sampleRate, required: Double(ASRConstants.sampleRate), engine: "Parakeet",
            lead: "requires")
        // Measured on the take itself: the pad below would otherwise lift a take that is genuinely
        // too short over FluidAudio's minimum and hand the decoder a second of silence to transcribe.
        let seconds = Double(batch.samples.count) / batch.sampleRate
        guard seconds >= ASRConstants.minimumAudioDurationSeconds else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "stt-audio-too-short",
                message: "Parakeet needs at least "
                    + "\(ASRConstants.minimumAudioDurationSeconds) s of audio; this take is "
                    + String(format: "%.2f", seconds) + " s.")
        }

        let asr = try await decode(
            .samples(Self.padded(batch.samples, rate: batch.sampleRate), sampleRate: batch.sampleRate),
            language: language)
        return STTResult(
            text: Self.applyVocabularyCorrection(asr.text, terms: terms),
            state: .final, language: language?.rawValue, confidence: asr.confidence)
    }

    /// The real decode: validates rate, loads the resident manager, and runs one fresh-state pass.
    /// Returns FluidAudio's `ASRResult` (with `tokenTimings`) so the streaming loop can assemble
    /// words; single-shot and streaming both go through here.
    private func realDecode(_ audio: STTAudioSource, language: Language?) async throws -> ASRResult {
        let batch = try STTSingleShot.batchSamples(from: audio, engine: "ParakeetSTTEngine")
        let samples = batch.samples
        let sampleRate = batch.sampleRate
        try STTSingleShot.checkSampleRate(
            sampleRate, required: Double(ASRConstants.sampleRate), engine: "Parakeet", lead: "requires")

        let manager = try await cache.manager(modelsDirectory: modelsDirectory)
        try Task.checkCancellation()

        // FluidAudio mutates the decoder state through the run and hands ownership to the caller,
        // so each take gets a fresh one rather than sharing it across concurrent transcriptions.
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)

        do {
            return try await manager.transcribe(samples, decoderState: &decoderState, language: language)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // The one FluidAudio error worth its own code: below ~300 ms of audio the manager
            // refuses outright, and "invalid audio data" reads like corruption when the take was
            // simply too short to run. A consumer routes this to "hold the key a little longer",
            // not to a bug report.
            if case ASRError.invalidAudioData = error {
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "stt-audio-too-short",
                    message: "Parakeet needs at least "
                        + "\(ASRConstants.minimumAudioDurationSeconds) s of audio.")
            }
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "parakeet-transcribe-failed",
                message: "Parakeet failed to transcribe "
                    + "\(Self.unpaddedCount(samples.count, rate: sampleRate)) samples",
                underlying: "\(error)")
        }
    }

    // MARK: - Streaming

    /// Opt-in streaming (Phase 6): consume the live chunk stream, re-decode the accumulated window
    /// at a 1.0 s cadence (from the last committed frontier, padded 1.0 s of silence so the model
    /// does not treat the cut as an utterance end), fold each pass through ``WordAgreement``, and
    /// emit `.preview` until a prefix locks, then a final full decode as `.final`.
    package func streamLoop(chunks: AsyncStream<[Float]>, sampleRate: Double)
        -> AsyncThrowingStream<STTResult, Error>
    {
        let hints = hints.hints
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var buffer: [Float] = []
                    var frontierSamples = 0
                    var lastDecodeAt = 0
                    var agreement = WordAgreement()
                    var lastPreview: STTResult?
                    var transcript = StreamedTranscript(terms: try Self.validatedVocabularyTerms(hints.terms))
                    let cadence = Int(1.0 * sampleRate)
                    let language = Self.languageSupport.resolve(hints.language)
                        .flatMap(Language.init(rawValue:))

                    for try await chunk in chunks {
                        buffer.append(contentsOf: chunk)
                        guard buffer.count - lastDecodeAt >= cadence else { continue }
                        guard Double(buffer.count) / sampleRate <= Self.previewBudgetSeconds else { continue }
                        lastDecodeAt = buffer.count
                        let uncommittedSeconds = Double(buffer.count) / sampleRate

                        let start = min(frontierSamples, buffer.count)
                        let window = Self.padded(Array(buffer[start..<buffer.count]), rate: sampleRate)
                        let asr = try await decode(
                            .samples(window, sampleRate: sampleRate), language: language)
                        let words = Self.assembleWords(from: asr.tokenTimings)
                        var commit = agreement.fold(pass: words)
                        if commit == nil, uncommittedSeconds >= Self.hardMaxCommitSeconds {
                            commit = agreement.forceCommit()
                        }
                        let previewText = transcript.preview(endingWith: asr.text)
                        var lockedText: String?
                        if let commit {
                            lockedText = transcript.lock(adding: commit.text)
                            frontierSamples = max(frontierSamples, Int(commit.throughSeconds * sampleRate))
                            if frontierSamples > 0 {
                                buffer.removeFirst(min(frontierSamples, buffer.count))
                                lastDecodeAt = max(0, lastDecodeAt - frontierSamples)
                                frontierSamples = 0
                            }
                        }
                        if let lockedText {
                            lastPreview = nil
                            continuation.yield(
                                STTResult(
                                    text: lockedText, state: .locked,
                                    language: language?.rawValue, confidence: asr.confidence))
                        } else {
                            let preview = STTResult(
                                text: previewText, state: .preview,
                                language: language?.rawValue, confidence: asr.confidence)
                            lastPreview = preview
                            continuation.yield(preview)
                        }
                    }

                    let whole = buffer
                    let minimumTailSamples = Int(ASRConstants.minimumAudioDurationSeconds * sampleRate)
                    let finalAsr: ASRResult
                    if whole.isEmpty || whole.count < minimumTailSamples {
                        finalAsr = ASRResult(
                            text: "", confidence: lastPreview?.confidence ?? 0,
                            duration: Double(whole.count) / sampleRate, processingTime: 0)
                    } else {
                        finalAsr = try await decode(
                            .samples(Self.padded(whole, rate: sampleRate), sampleRate: sampleRate),
                            language: language)
                    }
                    continuation.yield(
                        STTResult(
                            text: transcript.final(endingWith: finalAsr.text),
                            state: .final, language: language?.rawValue, confidence: finalAsr.confidence))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Assemble words from FluidAudio token timings per the audited 0.15.5 convention: a token
    /// carries a *leading space* on word starts (the library normalizes `▁` away at
    /// `AsrManager.swift:503-505`), so split on leading-space tokens; a word's start is its first
    /// token's time and its confidence is the minimum over its tokens. `nil` timings yield no words
    /// — the caller then emits `.preview` only and never commits (per the plan).
    package static func assembleWords(from timings: [TokenTiming]?) -> [WordAgreement.Word] {
        wordTokens(in: timings ?? []).map(makeWord(from:))
    }

    static func wordTokens(in timings: [TokenTiming]) -> [[TokenTiming]] {
        var words: [[TokenTiming]] = []
        var current: [TokenTiming] = []
        for token in timings {
            if token.token.hasPrefix(" "), current.isEmpty == false {
                words.append(current)
                current = []
            }
            current.append(token)
        }
        if current.isEmpty == false { words.append(current) }
        return words
    }

    static func makeWord(from tokens: [TokenTiming]) -> WordAgreement.Word {
        let text = tokens.map(\.token).joined().trimmingCharacters(in: .whitespaces)
        let start = tokens.first?.startTime ?? 0
        let confidence = tokens.map(\.confidence).min() ?? 0
        return WordAgreement.Word(text: text, startSeconds: start, confidence: confidence)
    }

    private static func validatedVocabularyTerms(_ terms: [String]) throws(EngineFailure) -> [String] {
        let effective = STTPromptComposer.cleanedTerms(terms)
        guard effective.count <= VocabularyCorrector.maxTerms else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "stt-vocabulary-too-large",
                message:
                    "Parakeet vocabulary exceeds max_terms=\(VocabularyCorrector.maxTerms), asked=\(effective.count)")
        }
        return effective
    }

    /// Applies the vocabulary corrector to a final transcript when the take carried
    /// glossary terms. No terms means no correction — WhisperKit-class paths do not
    /// get this pass, so their transcripts are returned verbatim.
    static func applyVocabularyCorrection(_ text: String, terms: [String]) -> String {
        terms.isEmpty ? text : VocabularyCorrector(terms: terms).correct(text)
    }
}
