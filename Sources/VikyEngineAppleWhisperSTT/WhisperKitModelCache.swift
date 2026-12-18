import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore
import WhisperKit
import os

/// Decode-path telemetry. The one thing worth a line here is the prompt-free retry: it is the only
/// place a take is decoded twice, and without a record a doubled decode time looks like a slow model.
private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "stt-whisperkit")

/// Owns the resident WhisperKit model and runs transcription against it (M1).
///
/// Residency lives here, not in the adapter: an adapter is a cheap per-take value, and a ~1 GB
/// CoreML model that is reloaded per take would cost seconds of every turn. Single-entry and
/// folder-keyed — switching variants evicts the previous one instead of keeping both resident.
///
/// Isolation: `WhisperKit` is a non-`Sendable` class, so every *use* of it happens on this actor
/// and the instance never reaches another isolation domain. It travels from ``SingleEntryCache`` in
/// a box because a `Task`'s `Success` must be `Sendable` even when the task never leaves an actor;
/// that cache stores and returns the box without ever dereferencing it.
///
/// Reentrancy, resolved (E3): being an actor is not enough. Every `await` inside an actor method is
/// a suspension the next caller can enter through, so two transcriptions against one resident model
/// would interleave — on a non-`Sendable` class with mutable decoder state. One `EngineSession` runs
/// one turn at a time, but this cache is a process-wide singleton and the consumer's retranscribe
/// path lets a user start a second transcription from the library while a live take is in flight.
/// ``serialized(_:)`` queues them instead: correctness over overlap, and the wait is bounded by one
/// decode.
public actor WhisperKitModelCache {

    /// The process-wide cache. Consumers that want their own residency (a test, a second engine)
    /// can construct one.
    public static let shared = WhisperKitModelCache()

    private let entries = SingleEntryCache<KitBox>()

    /// The last transcription enqueued here, awaited by the next one. See ``serialized(_:)``.
    private var inference: Task<Void, Never>?

    public init() {}

    // MARK: - Residency

    /// Loads the model in `modelFolder`, or joins the load already in flight for it.
    ///
    /// Idempotent, and worth calling early: the consumer's record-start prewarm (M11) is what keeps
    /// the cold-load cost from landing on top of the first take.
    /// `tokenizerFolder` is where WhisperKit reads (and on first use, fetches) the tokenizer.
    /// Passing it is not optional hygiene for a GUI app: left `nil`, WhisperKit falls back to its
    /// own hub cache under `~/Documents`, and the very first tokenizer read then blocks inside
    /// `open()` on the Documents-folder consent dialog — a take wedged for as long as the dialog
    /// waits. Consumers point it inside their own data directory.
    public func load(modelFolder: URL, tokenizerFolder: URL? = nil) async throws(EngineFailure) {
        try await withModelLoadErrorMapping(
            cancelled: ModelLoadErrorMapping.cancelled(
                module: .stt, engineName: "whisperkit", directory: modelFolder),
            failure: {
                ModelLoadErrorMapping.loadFailure(
                    module: .stt, engineName: "whisperkit", directory: modelFolder, error: $0)
            },
            { _ = try await self.kit(in: modelFolder, tokenizerFolder: tokenizerFolder) }
        )
    }

    /// Evicts the resident model.
    public func unload() async {
        await entries.unload()
    }

    /// Whether `modelFolder` holds a model this engine can actually load — **all three** compiled
    /// bundles (W3).
    ///
    /// One `.mlmodelc` is not a model. WhisperKit's own loader resolves `MelSpectrogram`,
    /// `AudioEncoder` and `TextDecoder` and throws `modelsUnavailable` if any is missing
    /// (`WhisperKit.swift:372-380` at the pinned 1.0.0), so a folder holding two of the three is
    /// exactly the half-written download this check exists to catch. Both on-disk spellings are
    /// accepted, mirroring `ModelUtilities.detectModelURL`: a compiled `.mlmodelc`, or the
    /// uncompiled `.mlpackage` payload.
    public nonisolated static func isInstalled(in modelFolder: URL) -> Bool {
        ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy { name in
            let compiled = modelFolder.appending(path: "\(name).mlmodelc")
            let package = modelFolder.appending(path: "\(name).mlpackage/Data/com.apple.CoreML/model.mlmodel")
            return FileManager.default.fileExists(atPath: compiled.path)
                || FileManager.default.fileExists(atPath: package.path)
        }
    }

    // MARK: - Transcription

    /// Transcribes one take against the model in `modelFolder`.
    ///
    /// Internal: the public seam is ``WhisperKitSTTEngine``. Everything that touches the
    /// non-`Sendable` kit — including the tokenizer — has to happen here.
    ///
    /// The *load* is deliberately outside the serialization: concurrent takes on one folder already
    /// join a single load through ``SingleEntryCache``, and making a prewarm wait behind a live
    /// decode would put the cold-load cost back where M11 took it out of.
    func transcribe(
        modelFolder: URL, tokenizerFolder: URL?, samples: [Float], hints: STTHints
    ) async throws -> STTResult {
        try await decodeResident(
            modelFolder: modelFolder, tokenizerFolder: tokenizerFolder, samples: samples, hints: hints)
    }

    /// Runs the same serialized inference path as a take, but is called by `prepare()` for the
    /// bounded warmup clip. Keeping this on the cache prevents a warmup from touching WhisperKit
    /// outside the single-entry actor that owns the resident decoder.
    func warmup(
        modelFolder: URL, tokenizerFolder: URL?, samples: [Float], hints: STTHints
    ) async throws -> STTResult {
        try await decodeResident(
            modelFolder: modelFolder, tokenizerFolder: tokenizerFolder, samples: samples, hints: hints)
    }

    private func decodeResident(
        modelFolder: URL, tokenizerFolder: URL?, samples: [Float], hints: STTHints
    ) async throws -> STTResult {
        let use = try STTModelAccess.beginOperation(in: modelFolder)
        defer { use.finish() }
        let box = try await kit(in: modelFolder, tokenizerFolder: tokenizerFolder)
        // W5: the load above can take seconds. A turn cancelled while the model was loading must
        // not then queue a full transcription nobody is waiting for.
        try Task.checkCancellation()
        return try await serialized(modelFolder: modelFolder) {
            try await self.decode(box, samples: samples, hints: hints)
        }
    }

    func decodeNatively(
        modelFolder: URL, tokenizerFolder: URL?, samples: [Float], language: String?, prompt: String?
    ) async throws -> NativeDecodeResult {
        let use = try STTModelAccess.beginOperation(in: modelFolder)
        defer { use.finish() }
        let box = try await kit(in: modelFolder, tokenizerFolder: tokenizerFolder)
        try Task.checkCancellation()
        return try await serialized(modelFolder: modelFolder) {
            try await self.decodeOnce(box, samples: samples, language: language, prompt: prompt)
        }
    }

    private func decodeOnce(
        _ box: KitBox, samples: [Float], language: String?, prompt: String?
    ) async throws -> NativeDecodeResult {
        let kit = box.kit
        let options = Self.decodingOptions(for: kit, language: language, prompt: prompt)
        let results = try await transcribe(kit, samples: samples, options: options)
        return NativeDecodeResult(
            text: Self.joinedText(of: results),
            language: results.first?.language,
            textlessSpans: kit.tokenizer.map {
                Self.textlessSpans(in: results, specialTokenBegin: $0.specialTokens.specialTokenBegin)
            })
    }

    static func textlessSpans(
        in results: [TranscriptionResult], specialTokenBegin: Int
    ) -> [NativeTimeSpan] {
        results.flatMap(\.segments)
            .filter { isControlOnly($0, specialTokenBegin: specialTokenBegin) }
            .map { NativeTimeSpan(startSeconds: Double($0.start), endSeconds: Double($0.end)) }
    }

    /// Runs `work` after every transcription already queued on this cache has finished (E3).
    ///
    /// Cancelling the caller cancels its own queued work; it does not cancel the predecessor, whose
    /// take belongs to somebody else. A caller cancelled *while still queued* therefore waits out
    /// the decode ahead of it and then throws — bounded, and the alternative is abandoning a
    /// position in a queue that has no way to fill the hole.
    func serialized<T: Sendable>(modelFolder: URL? = nil, _ work: @escaping @Sendable () async throws -> T) async throws
        -> T
    {
        try Task.checkCancellation()
        let use = try modelFolder.map { try STTModelAccess.beginOperation(in: $0) }
        defer { use?.finish() }
        let predecessor = inference
        let (completion, signal) = AsyncStream<Void>.makeStream()
        inference = Task { for await _ in completion {} }
        defer { signal.finish() }
        await predecessor?.value
        try Task.checkCancellation()
        return try await work()
    }

    /// One decode against an already-resident kit. Runs inside ``serialized(_:)``, so it has the
    /// model's mutable decoder state to itself for its whole duration.
    private func decode(_ box: KitBox, samples: [Float], hints: STTHints) async throws -> STTResult {
        let kit = box.kit
        let prompt = STTPromptComposer.compose(hints, includingTerms: true, characterLimit: nil)
        var options = Self.decodingOptions(for: kit, language: hints.language, prompt: prompt)

        var results = try await transcribe(kit, samples: samples, options: options)
        // Whether the results being delivered came from the prompted decode — the echo guard below
        // only means anything for those.
        var deliveredFromPrompt = options.promptTokens != nil

        // W6 — a prompted decode can come back with a whole 30 s window decoded to control tokens
        // only: WhisperKit 1.x loses one window when `promptTokens` is set (which window differs
        // between 1.0.0 and 1.1.0), and that window's speech is simply absent from the transcript.
        // The same audio decodes in full without the prompt, so the take is decoded once more with
        // no prompt and that result is delivered — the bias is worth less than the lost half-minute.
        let dead =
            kit.tokenizer.map {
                deliveredFromPrompt
                    ? Self.lostSpeechWindowCount(
                        results,
                        specialTokenBegin: $0.specialTokens.specialTokenBegin,
                        samples: samples,
                        sampleRate: Self.sampleRate,
                        silenceFloorDBFS: Self.silenceFloorDBFS)
                    : 0
            } ?? 0
        if dead > 0 {
            log.notice(
                "whisperkit.prompt-retry windows=\(dead, privacy: .public) samples=\(samples.count, privacy: .public)"
            )
            try Task.checkCancellation()
            options.promptTokens = nil
            results = try await transcribe(kit, samples: samples, options: options)
            deliveredFromPrompt = false
        }

        // Segment texts carry their own leading space; trimming before the join is what keeps a
        // multi-window take from coming back double-spaced.
        let text = Self.joinedText(of: results)
        // Echo guard: a transcript that is just the vocabulary prompt (or mostly
        // glossary terms) is Whisper reading the primer back, not speech. Treat
        // it as no take. A prompt-free retry has no prompt to echo, so it is exempt.
        if deliveredFromPrompt, let prompt,
            PromptEchoFilter.isEcho(transcript: text, composedPrompt: prompt, terms: hints.terms)
        {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "stt-prompt-echo",
                message: "transcript matched the vocabulary prompt; treating as no speech")
        }
        return STTResult(text: text, state: .final, language: results.first?.language ?? hints.language)
    }

    private static func decodingOptions(
        for kit: WhisperKit, language: String?, prompt: String?
    ) -> DecodingOptions {
        var options = DecodingOptions()
        options.language = language
        // Auto-detect has to be asked for explicitly: `DecodingOptions`' defaults (usePrefillPrompt
        // true, detectLanguage false) otherwise prefill the decoder with English and silently
        // mis-transcribe every other language.
        if language == nil { options.detectLanguage = true }

        // W1 — the same encode-then-filter pattern as argmax's own CLI and OpenAI-compatible server
        // (`TranscribeCLI.swift:135`, `OpenAIHandler.swift:218` at the pinned 1.0.0): a leading space
        // plus dropping every token at or above `specialTokenBegin`, so the prompt cannot collide
        // with the decoder's control tokens. `promptTokens` are prepended to the prefill and bias —
        // never force — the decode.
        //
        // No character cap: WhisperKit trims `promptTokens.suffix(maxPromptLen)` itself
        // (`TextDecoder.swift:200`), keeping the tail — the same head-drop policy the composer
        // applies for the cloud providers that hard-reject instead.
        if let prompt, let tokenizer = kit.tokenizer {
            options.promptTokens = tokenizer.encode(text: " " + prompt)
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        return options
    }

    private static func joinedText(of results: [TranscriptionResult]) -> String {
        results
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }
            .joined(separator: " ")
    }

    /// One `kit.transcribe` call with the failure mapping both decodes share.
    private func transcribe(
        _ kit: WhisperKit, samples: [Float], options: DecodingOptions
    ) async throws -> [TranscriptionResult] {
        do {
            return try await kit.transcribe(audioArray: samples, decodeOptions: options)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "whisperkit-transcribe-failed",
                message: "WhisperKit failed to transcribe \(samples.count) samples",
                underlying: "\(error)")
        }
    }

    /// The audio the decoder is handed, and the floor a window is measured against — the same
    /// −45 dBFS the session's take gate uses, so "this window held speech" means the same thing on
    /// both sides of the engine.
    package static let sampleRate = 16_000
    package static let silenceFloorDBFS = Double(SessionPolicy().silenceFloorDBFS)

    /// How many windows of `results` lost their speech — the shape of the window a prompted decode
    /// drops (W6), and the count the retry decision is made on.
    ///
    /// Two conditions, and the second one is the point. A window that decoded to control tokens
    /// only transcribed *nothing*: timestamp tokens sit above `specialTokenBegin` too, so "every
    /// token is special" is exactly "no text here" (the segment's `text` is no use — it spells the
    /// control tokens out and is never empty). But a take can hold a window that is genuinely
    /// silent — a pause to think, hold-mode overshoot — and that window decodes to control tokens
    /// for the honest reason. Retrying on it costs the whole take its vocabulary bias and doubles
    /// the decode, on a take that has real speech in its *other* windows. So the window only counts
    /// when the audio it spans is actually above the silence floor.
    ///
    /// A span that cannot be measured — no timings on the segment, or a range outside the samples —
    /// counts, deliberately: the cost of a needless retry is one extra decode, the cost of a missed
    /// one is half a minute of the user's speech.
    package static func lostSpeechWindowCount(
        _ results: [TranscriptionResult],
        specialTokenBegin: Int,
        samples: [Float],
        sampleRate: Int,
        silenceFloorDBFS: Double
    ) -> Int {
        let floor = Float(pow(10.0, silenceFloorDBFS / 20.0))
        return results.reduce(into: 0) { total, result in
            total += result.segments.count { segment in
                guard isControlOnly(segment, specialTokenBegin: specialTokenBegin) else { return false }
                guard
                    let peak = peakAmplitude(
                        of: samples, fromSeconds: segment.start, toSeconds: segment.end,
                        sampleRate: sampleRate)
                else { return true }
                return peak >= floor
            }
        }
    }

    /// Peak amplitude over `[start, end)` seconds of the take, or `nil` when that span is not
    /// measurable. Segment times are seconds into the whole take, which is the same clock `samples`
    /// is indexed on.
    package static func peakAmplitude(
        of samples: [Float], fromSeconds start: Float, toSeconds end: Float, sampleRate: Int
    ) -> Float? {
        guard end > start, sampleRate > 0, !samples.isEmpty else { return nil }
        let first = max(0, Int((Double(start) * Double(sampleRate)).rounded(.down)))
        let last = min(samples.count, Int((Double(end) * Double(sampleRate)).rounded(.up)))
        guard first < last else { return nil }
        var peak: Float = 0
        for sample in samples[first..<last] { peak = max(peak, abs(sample)) }
        return peak
    }

    private static func isControlOnly(
        _ segment: TranscriptionSegment, specialTokenBegin: Int
    ) -> Bool {
        segment.tokens.isEmpty || segment.tokens.allSatisfy { $0 >= specialTokenBegin }
    }

    // MARK: - Loading

    private func kit(in modelFolder: URL, tokenizerFolder: URL?) async throws -> KitBox {
        let folder = modelFolder
        return try await withModelLoadErrorMapping(
            directory: folder, module: .stt, engineName: "whisperkit"
        ) {
            guard Self.isInstalled(in: folder) else {
                throw ModelLoadErrorMapping.missing(
                    module: .stt, engineName: "whisperkit", directory: folder)
            }
            let cacheKey = "\(folder.path)|\(tokenizerFolder?.path ?? "")"
            return try await entries.value(for: cacheKey, operationDirectory: folder) {
                let config = WhisperKitConfig(
                    modelFolder: folder.path, tokenizerFolder: tokenizerFolder,
                    verbose: false, logLevel: .error, load: true, download: false)
                return KitBox(try await WhisperKit(config))
            }
        }
    }

}

/// Carries a non-`Sendable` `WhisperKit` through ``SingleEntryCache``.
///
/// `Task<Success, _>.value` requires `Success: Sendable` even when the task never leaves one actor,
/// which is the entire reason this exists. Safe as `@unchecked`: the cache that stores it never
/// dereferences it, and every call into the `WhisperKit` inside happens on ``WhisperKitModelCache``
/// — one isolation domain, start to finish.
final class KitBox: @unchecked Sendable {
    let kit: WhisperKit
    init(_ kit: WhisperKit) { self.kit = kit }
}
