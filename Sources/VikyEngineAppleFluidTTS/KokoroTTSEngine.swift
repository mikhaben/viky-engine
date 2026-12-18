import FluidAudio
import Foundation
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// On-device speech synthesis through Kokoro 82M's seven-stage ANE chain (CoreML, via FluidAudio).
///
/// A cheap per-request value (M1, T5) over the shared ``KokoroModelCache``. Whole-utterance:
/// `synthesizeDetailed` returns after the last stage, so `capabilities.streamingAudioOut` is `false`
/// and a consumer configures its output graph once, on the one chunk.
///
/// Takes `synthesizeDetailed` rather than the `Data`-returning `synthesize`, which deletes a round
/// trip the audio does not need: that convenience encodes the same samples to 16-bit RIFF for the
/// caller to decode straight back. It also skips the peak normalization that encode applies
/// (`AudioWAV.data(from:sampleRate:normalize:)` defaults `normalize: true`,
/// `AudioConverter.swift:483-487` at the pinned 0.15.7), so chunks arrive at the model's own level —
/// which is what ``TTSChunk`` promises and what an AEC graph has to be given.
///
/// **English only in v1** — see ``KokoroModelCache``.
public struct KokoroTTSEngine: TTSEngine {

    public let id = ModuleID(rawValue: "kokoro")

    /// `voices` is empty, and correct: Kokoro's voices are `.bin` packs sitting in the downloaded
    /// bundle, fetched on demand, with no constant listing them anywhere in FluidAudio. What is on
    /// disk is the roster, and reading a directory is the consumer's business, not a capability
    /// this package can publish honestly (T3).
    public let capabilities = TTSCapabilities(
        voices: [], streamingAudioOut: false,
        outputSampleRate: Double(KokoroAneConstants.sampleRate),
        supportsVoiceInstructions: Self.supportsVoiceInstructions,
        inputCharacterLimit: 0,
        defaultVoice: Self.defaultVoice)

    /// FluidAudio's own default voice for the English variant.
    public static let defaultVoice = KokoroAneConstants.defaultVoice

    /// No style slot (T9).
    public static let supportsVoiceInstructions = false

    private let modelsDirectory: URL
    private let voice: String
    private let cache: KokoroModelCache
    private let inFlight = TTSRequestStream.InFlight()

    /// - Parameters:
    ///   - modelsDirectory: the directory handed to `KokoroAneManager`. FluidAudio appends the
    ///     repo's own folder — see ``KokoroModelCache/resolvedModelDirectory(for:)``.
    ///   - voice: a voice pack name (`af_heart`). Empty falls back to ``defaultVoice``; a request
    ///     that names its own voice wins over this one.
    ///   - cache: where the model lives. Defaults to the process-wide one.
    public init(modelsDirectory: URL, voice: String = defaultVoice, cache: KokoroModelCache = .shared) {
        self.modelsDirectory = modelsDirectory
        self.voice = voice
        self.cache = cache
    }

    /// Both halves, because both are hard preconditions and the model set alone is not enough to
    /// speak a word of English — see ``KokoroModelCache/isG2PInstalled()``.
    public func isAvailable() async -> Bool {
        KokoroModelCache.isInstalled(in: modelsDirectory) && KokoroModelCache.isG2PInstalled()
    }

    public func prepare() async throws(EngineFailure) {
        try await cache.load(modelsDirectory: modelsDirectory)
    }

    public func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        TTSRequestStream.wholeSynthesis(id: request.id, inFlight: inFlight) { try await run(request) }
    }

    public func cancel(_ id: TTSRequestID) async { inFlight.cancel(id) }

    private func run(_ request: TTSRequest) async throws -> TTSChunk {
        let text = try TTSRequestStream.nonEmpty(request.text, source: "Kokoro")
        let voice = TTSRequestStream.voice(
            requested: request.voice, configured: voice, providerDefault: Self.defaultVoice)

        let manager = try await cache.manager(modelsDirectory: modelsDirectory)
        try Task.checkCancellation()

        let result: KokoroAneSynthesisResult
        do {
            result = try await manager.synthesizeDetailed(text: text, voice: voice)
        } catch {
            // FluidAudio checks cancellation between all seven stages and rethrows it rather than
            // burying it, so this branch is reachable and must not be reported as a broken model.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "kokoro-synthesis-failed",
                message: "Kokoro failed to synthesize with voice \"\(voice)\"",
                underlying: "\(error)")
        }

        // A model that produced no audio is a failure, not a successful silent utterance: an empty
        // chunk travels to a consumer as speech that plays nothing, which reads as broken playback
        // rather than a bad synthesis.
        guard result.samples.isEmpty == false else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-empty-audio",
                message: "Kokoro returned no audio for \(text.count) characters with voice \"\(voice)\"")
        }
        // The result's own rate, not the capability's: `outputSampleRate` is the pre-flight hint and
        // this is what actually came out.
        return TTSChunk(samples: result.samples, sampleRate: Double(result.sampleRate))
    }
}
