import FluidAudio
import Foundation
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// On-device speech synthesis through PocketTTS (CoreML, via FluidAudio).
///
/// A cheap per-request value (M1, T5) over the shared ``PocketTTSModelCache``, same shape as
/// ``ParakeetSTTEngine``: voice and cloned-voice data are construction data, residency belongs to
/// the cache, and model files come from ``PocketTTSProvisioner``.
///
/// **The one on-device backend that streams.** `synthesizeStreaming` yields an 80 ms frame
/// (`PocketTtsConstants.samplesPerFrame`, 1 920 samples at 24 kHz) as each is generated, so
/// `capabilities.streamingAudioOut` is `true` and a consumer starts playing on the first frame
/// rather than after the whole utterance. That matters most here: this is the slowest of the three
/// (autoregressive token generation over the largest bundle), so it is where waiting for the last
/// frame costs the most, and where a barge-in during synthesis has the most to interrupt.
///
/// **Level.** Frames arrive at the model's own level. FluidAudio's `Data`-returning
/// `synthesize(text:voice:)` peak-normalizes to 0 dBFS on its way through `AudioWAV.data`
/// (`AudioConverter.swift:467-471` at the pinned 0.15.5); the streaming path cannot, since the peak
/// of an utterance is not known until it ends. Native level is also the right answer for this
/// package: ``TTSChunk`` carries what the engine produced, and an adapter that silently multiplied a
/// quiet utterance by three would be lying to whatever mixes it — the AEC graph included.
public struct PocketTTSEngine: TTSEngine {

    public let id = ModuleID(rawValue: "pockettts")

    /// `voices` is empty, and correct: PocketTTS accepts any voice whose `.safetensors` is in the
    /// pack (fetched on demand), plus cloned voice data that exists only on this machine. There is
    /// no closed roster to publish, so — as with ElevenLabs — the consumer owns the list (T3).
    public let capabilities = TTSCapabilities(
        voices: [], streamingAudioOut: true,
        outputSampleRate: Double(PocketTtsConstants.audioSampleRate),
        supportsVoiceInstructions: Self.supportsVoiceInstructions,
        inputCharacterLimit: 0,
        defaultVoice: Self.defaultVoice)

    /// FluidAudio's own default voice.
    public static let defaultVoice = PocketTtsConstants.defaultVoice

    /// No style slot: PocketTTS conditions on a voice, not on a delivery note (T9).
    public static let supportsVoiceInstructions = false

    private let directory: URL
    private let voice: String
    private let clonedVoiceFile: URL?
    private let cache: PocketTTSModelCache
    private let inFlight = TTSRequestStream.InFlight()

    /// - Parameters:
    ///   - directory: the directory handed to `PocketTtsManager`. Note that FluidAudio does not read
    ///     it directly — see ``PocketTTSModelCache/resolvedModelDirectory(for:)``.
    ///   - voice: a voice name from the pack. Empty falls back to ``defaultVoice``; a request that
    ///     names its own voice wins over this one. Ignored entirely when `clonedVoiceFile` is set.
    ///   - clonedVoiceFile: conditioning data written by `PocketTtsManager.cloneVoiceToFile`. Cloning
    ///     itself stays with the consumer (T4) — this is the other half: speaking *with* what it
    ///     produced. Loaded per request rather than cached, which is what keeps a renamed or deleted
    ///     voice from being served out of stale memory.
    ///   - cache: where the model lives. Defaults to the process-wide one.
    public init(
        directory: URL, voice: String = defaultVoice, clonedVoiceFile: URL? = nil,
        cache: PocketTTSModelCache = .shared
    ) {
        self.directory = directory
        self.voice = voice
        self.clonedVoiceFile = clonedVoiceFile
        self.cache = cache
    }

    public func isAvailable() async -> Bool {
        PocketTTSModelCache.isInstalled(in: directory)
    }

    public func prepare() async throws(EngineFailure) {
        try await cache.load(directory: directory)
    }

    public func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        TTSRequestStream.stream(id: request.id, inFlight: inFlight) { continuation in
            try await run(request, into: continuation)
        }
    }

    public func cancel(_ id: TTSRequestID) async { inFlight.cancel(id) }

    private func run(
        _ request: TTSRequest, into output: AsyncThrowingStream<TTSChunk, Error>.Continuation
    ) async throws {
        let text = try TTSRequestStream.nonEmpty(request.text, source: "PocketTTS")
        let voice = TTSRequestStream.voice(
            requested: request.voice, configured: voice, providerDefault: Self.defaultVoice)

        try await cache.withManager(directory: directory) { manager in
            try await stream(text, voice: voice, with: manager, into: output)
        }
    }

    private func stream(
        _ text: String, voice: String, with manager: PocketTtsManager,
        into output: AsyncThrowingStream<TTSChunk, Error>.Continuation
    ) async throws {
        let frames: AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error>
        do {
            if let clonedVoiceFile {
                // `loadClonedVoice` is `nonisolated` and synchronous — a ~500 KB float blob read off
                // disk, which is why it is per request rather than held.
                let voiceData = try manager.loadClonedVoice(from: clonedVoiceFile)
                frames = try await manager.synthesizeStreaming(text: text, voiceData: voiceData)
            } else {
                frames = try await manager.synthesizeStreaming(text: text, voice: voice)
            }
        } catch {
            if error is CancellationError { throw CancellationError() }
            throw Self.synthesisFailure(error, voice: voice, cloned: clonedVoiceFile != nil)
        }

        let sampleRate = Double(PocketTtsConstants.audioSampleRate)
        var yieldedAny = false
        do {
            for try await frame in frames {
                // The frame loop is where cancellation actually lands: FluidAudio's generator is
                // cooperative (`Task.isCancelled` between steps, no `checkCancellation`), so a
                // withdrawn request stops here at the next frame rather than at the next `try`.
                try Task.checkCancellation()
                guard frame.samples.isEmpty == false else { continue }
                yieldedAny = true
                output.yield(TTSChunk(samples: frame.samples, sampleRate: sampleRate))
            }
            try Task.checkCancellation()
            guard yieldedAny else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-empty-audio",
                    message: "PocketTTS produced no audio for the requested text")
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if let failure = error as? EngineFailure { throw failure }
            throw Self.synthesisFailure(error, voice: voice, cloned: clonedVoiceFile != nil)
        }
    }

    private static func synthesisFailure(
        _ error: any Error, voice: String, cloned: Bool
    ) -> EngineFailure {
        EngineFailure(
            module: .tts, kind: .recoverable, code: "pockettts-synthesis-failed",
            message: "PocketTTS failed to synthesize with "
                + (cloned ? "the supplied cloned voice" : "voice \"\(voice)\""),
            underlying: "\(error)")
    }
}
