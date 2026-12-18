import FluidAudio
import Foundation
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// On-device speech synthesis through Supertonic-3 (CoreML, via FluidAudio).
///
/// A cheap per-request value (M1, T5) over the shared ``Supertonic3ModelCache``. Whole-utterance:
/// the four stages run to completion and hand back one buffer, so `capabilities.streamingAudioOut`
/// is `false`.
///
/// The one backend here that needs **no audio round trip at all**: `synthesize` returns bare
/// `[Float]` samples, which is already this engine's interchange format. Nothing is encoded and
/// nothing is decoded — the consumer's WAV writer and this package's decoder are both bypassed.
///
/// Two things this adapter has to say out loud, because both are FluidAudio properties a caller
/// cannot see from the signature:
///
/// - **Language is required and unvalidated at the call site.** `synthesize(text:language:style:)`
///   takes a raw `String` and only rejects it several stages in, inside the unicode processor. This
///   adapter validates against ``languages`` up front, so an unsupported code is named before a
///   model is loaded rather than after.
/// - **Synthesis cannot be interrupted.** There is no cancellation check anywhere in the Supertonic-3
///   tree at the pinned 0.15.5 — not in the chunk loop, not in the eight-step denoiser. `cancel(_:)`
///   therefore ends the *stream* promptly (the consumer stops waiting immediately), but the CoreML
///   work runs to completion in the background. That is a real cost on a long utterance and the
///   reason it is documented rather than hidden behind a `Task.checkCancellation` that would suggest
///   otherwise.
public struct Supertonic3TTSEngine: TTSEngine {

    public let id = ModuleID(rawValue: "supertonic3")

    /// The ten built-in styles, wire truth: FluidAudio publishes them as an enum, so unlike the
    /// other two on-device backends there *is* a closed roster to publish (T3). The ids say nothing
    /// on their own, which is why the note carries the gender the id encodes; what a consumer calls
    /// them stays the consumer's business.
    public static let voices: [TTSVoiceOption] = Supertonic3Voice.allCases.map { voice in
        TTSVoiceOption(
            id: voice.rawValue,
            displayName: voice.rawValue,
            note: voice.rawValue.hasPrefix("F") ? "Female" : "Male")
    }

    /// FluidAudio's own default style.
    public static let defaultVoice = Supertonic3Voice.default.rawValue

    /// The language codes this backend decodes under — FluidAudio's own list, so it cannot drift
    /// from what the unicode processor accepts. `"na"` is its language-agnostic/numeric code.
    public static let languages: [String] = Supertonic3Constants.availableLanguages

    /// No style slot (T9).
    public static let supportsVoiceInstructions = false

    public let capabilities: TTSCapabilities

    private let modelsDirectory: URL
    private let voice: String
    private let language: String
    private let cache: Supertonic3ModelCache
    private let inFlight = TTSRequestStream.InFlight()

    /// - Parameters:
    ///   - modelsDirectory: the directory handed to `Supertonic3Manager`. FluidAudio appends the
    ///     repo's own folder — see ``Supertonic3ModelCache/resolvedModelDirectory(for:)``.
    ///   - voice: one of ``voices``, matched case-insensitively. Empty falls back to
    ///     ``defaultVoice``; a request that names its own voice wins over this one.
    ///   - language: one of ``languages``. Construction data (T5) rather than a request field
    ///     because it is known wherever the decision to speak is made, and because there is no
    ///     auto-detect to fall back to — this backend has none. Which code a consumer picks, and
    ///     what it falls back to when a user's preference is not in the list, is consumer policy.
    ///   - cache: where the model lives. Defaults to the process-wide one.
    public init(
        modelsDirectory: URL, voice: String = defaultVoice, language: String,
        cache: Supertonic3ModelCache = .shared
    ) {
        self.modelsDirectory = modelsDirectory
        self.voice = voice
        self.language = language
        self.cache = cache
        capabilities = TTSCapabilities(
            // The closed set, and here it genuinely is closed: `Supertonic3Voice(name:)` is the only
            // way to a style file, so anything else fails client-side rather than on a wire.
            voices: Self.voices.map(\.id),
            streamingAudioOut: false,
            outputSampleRate: Double(Supertonic3Constants.sampleRate),
            supportsVoiceInstructions: Self.supportsVoiceInstructions,
            inputCharacterLimit: 0,
            defaultVoice: Self.defaultVoice)
    }

    public func isAvailable() async -> Bool {
        Supertonic3ModelCache.isInstalled(in: modelsDirectory)
    }

    public func prepare() async throws(EngineFailure) {
        try await cache.load(modelsDirectory: modelsDirectory)
    }

    public func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        TTSRequestStream.wholeSynthesis(id: request.id, inFlight: inFlight) { try await run(request) }
    }

    public func cancel(_ id: TTSRequestID) async { inFlight.cancel(id) }

    private func run(_ request: TTSRequest) async throws -> TTSChunk {
        let text = try TTSRequestStream.nonEmpty(request.text, source: "Supertonic-3")
        let requested = TTSRequestStream.voice(
            requested: request.voice, configured: voice, providerDefault: Self.defaultVoice)
        guard let voice = Supertonic3Voice(name: requested) else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-no-voice",
                message: "Supertonic-3 has no style named \"\(requested)\"; it speaks with one of "
                    + Self.voices.map(\.id).joined(separator: ", "))
        }
        guard Self.languages.contains(language) else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-unsupported-language",
                message: "Supertonic-3 cannot speak \"\(language)\" and has no auto-detect; it covers "
                    + Self.languages.joined(separator: ", "))
        }

        // The model first, the style second, and the order is the point: a consumer with nothing
        // downloaded must be told the *model* is missing, which is the bigger and more actionable
        // fact. Checking the style first would answer a half-megabyte question ahead of a
        // 238-megabyte one.
        let manager = try await cache.manager(modelsDirectory: modelsDirectory)
        try Task.checkCancellation()
        let style = try Self.loadStyle(voice: voice, modelsDirectory: modelsDirectory)

        let result: (samples: [Float], duration: Float)
        do {
            result = try await manager.synthesize(text: text, language: language, style: style)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "supertonic-synthesis-failed",
                message: "Supertonic-3 failed to synthesize \(text.count) characters in \(language) with "
                    + "style \(voice.rawValue)",
                underlying: "\(error)")
        }

        guard result.samples.isEmpty == false else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-empty-audio",
                message: "Supertonic-3 returned no audio for \(text.count) characters in \(language) with "
                    + "style \(voice.rawValue)")
        }
        // The published constant, and the one number here that is not a receipt: the runtime rate
        // comes from the downloaded `tts.json` (`Supertonic3ModelStore` reads `config.ae.sampleRate`)
        // and the manager exposes no accessor for it, so a repo that ever republished at another
        // rate would play back at the wrong speed. Named so the next reader knows it is a gap, not a
        // measurement.
        return TTSChunk(samples: result.samples, sampleRate: Double(Supertonic3Constants.sampleRate))
    }

    // MARK: - Voice styles

    /// Where a built-in style sits, relative to the directory the loader reads.
    static func styleURL(voice: Supertonic3Voice, modelsDirectory: URL) -> URL {
        Supertonic3ModelCache.resolvedModelDirectory(for: modelsDirectory).appending(path: voice.fileName)
    }

    /// Reads a style off disk. **Never fetches one**: the style is its own small download
    /// (`Supertonic3ResourceDownloader.downloadVoiceStyle`) and L7 keeps downloading with the
    /// consumer, so a style the consumer's downloader did not leave behind is a named failure rather
    /// than a quiet round trip in the middle of an utterance.
    ///
    /// Missing and unreadable are separate codes because they send a consumer to different places: a
    /// re-download fixes one and nothing fixes the other. Internal so both are testable without a
    /// 238 MB model on disk.
    static func loadStyle(
        voice: Supertonic3Voice, modelsDirectory: URL
    ) throws(EngineFailure) -> Supertonic3VoiceStyle {
        let url = styleURL(voice: voice, modelsDirectory: modelsDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "supertonic-voice-style-missing",
                message: "the Supertonic-3 style for voice \(voice.rawValue) is not at \(url.path) — the "
                    + "adapter loads files installed by Supertonic3Provisioner. Download Supertonic-3 again to "
                    + "fetch the styles.")
        }
        do {
            return try Supertonic3VoiceStyle.load(from: url)
        } catch {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "supertonic-voice-style-unreadable",
                message: "the Supertonic-3 style file at \(url.path) could not be read",
                underlying: "\(error)")
        }
    }
}
