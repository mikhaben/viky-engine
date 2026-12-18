import AVFoundation
import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Turns a take's samples into the bytes that go up the wire (L5, M5).
///
/// Upload size is user-uplink time spent *inside* the turn's STT budget, which is why this is the
/// engine's job and not the consumer's: a 10-minute take is ~19 MB as WAV and ~2.3 MB as AAC, and
/// on a domestic uplink that difference is most of the perceived latency.
enum STTUpload {

    /// What to send, and how to label it. The mime type and filename follow the bytes actually
    /// produced — most endpoints sniff the extension, but a strict server 400s on a mismatch.
    struct Payload: Sendable, Equatable {
        var data: Data
        var filename: String
        var mimeType: String
    }

    /// Below either threshold the take ships as WAV: setting up an `AVAudioConverter` and running
    /// an encode pass costs more wall-clock than the bytes it would save. Ported verbatim from
    /// viky-voice's shipped `resolveUploadFile` thresholds (`AppState.swift:532-533`).
    static let compressionFloorSeconds: Double = 5
    static let compressionFloorBytes = 200 * 1024

    /// Prepares the upload and enforces the endpoint's ceiling.
    ///
    /// `nonisolated async`, and load-bearing: encoding a multi-minute take is real CPU work, and
    /// this package sets no default actor isolation, so the encode runs on the generic executor
    /// rather than on whatever actor drove the turn.
    ///
    /// - Parameters:
    ///   - byteCeiling: the descriptor's documented maximum, or `nil` when the endpoint documents
    ///     none (a self-hosted server). Per-provider data, not a flat constant (M5).
    ///   - provider: names the endpoint in the too-large failure — "over the limit" without saying
    ///     whose limit is a bug report nobody can act on.
    ///   - compress: `false` uploads WAV whatever the take's size (E2). This is a user-facing
    ///     setting in viky-voice ("Compress uploads"), and the reason it exists is that a lossy
    ///     re-encode is a transcription-quality choice, not only a bandwidth one — someone
    ///     dictating over a bad mic or in a second language may prefer to spend the seconds. The
    ///     thresholds below are what `true` means; `false` skips the encoder entirely.
    static func prepare(
        samples: [Float], sampleRate: Double, byteCeiling: Int?, provider: String, compress: Bool = true
    ) async throws(EngineFailure) -> Payload {
        let seconds = sampleRate > 0 ? Double(samples.count) / sampleRate : 0
        let wav = WAVCodec.wavData(from: samples, sampleRate: sampleRate)

        var payload = Payload(data: wav, filename: "audio.wav", mimeType: "audio/wav")
        if compress, seconds >= compressionFloorSeconds, wav.count >= compressionFloorBytes {
            // An encoder hiccup must not cost the take: the WAV in hand is a perfectly good upload,
            // just a larger one — the same degrade-to-WAV fallback the upload path has always had.
            if let compressed = try? AACEncoder.m4aData(from: samples, sampleRate: sampleRate) {
                payload = Payload(data: compressed, filename: "audio.m4a", mimeType: "audio/m4a")
            }
        }
        return try checked(payload, seconds: seconds, byteCeiling: byteCeiling, provider: provider)
    }

    /// The take as headerless little-endian 16-bit PCM, for an endpoint that advertises raw PCM as
    /// an input format.
    ///
    /// One provider wants this today — ElevenLabs' `file_format=pcm_s16le_16`, which documents
    /// "16-bit PCM at a 16kHz sample rate, single channel (mono), and little-endian byte order"
    /// and skips its server-side decode for it. That is precisely the engine's own interchange
    /// format, so the bytes go up with neither a container nor a codec in between: no 44-byte WAV
    /// header, no AAC encode pass, and no decode on the far side. The caller is responsible for the
    /// rate actually being 16 kHz — nothing in the bytes says otherwise, so a mismatch would be
    /// transcribed at the wrong speed rather than rejected.
    ///
    /// Synchronous: this is a clamp-and-copy over the samples, not an encode.
    static func pcm16(
        samples: [Float], sampleRate: Double, byteCeiling: Int?, provider: String
    ) throws(EngineFailure) -> Payload {
        let payload = Payload(
            data: WAVCodec.pcm16Data(from: samples), filename: "audio.pcm",
            // The honest label for bytes carrying no container. The endpoint reads `file_format`,
            // not this, but a strict multipart parser still logs what it was handed.
            mimeType: "application/octet-stream")
        let seconds = sampleRate > 0 ? Double(samples.count) / sampleRate : 0
        return try checked(payload, seconds: seconds, byteCeiling: byteCeiling, provider: provider)
    }

    /// Enforces the endpoint's ceiling, naming both numbers.
    private static func checked(
        _ payload: Payload, seconds: Double, byteCeiling: Int?, provider: String
    ) throws(EngineFailure) -> Payload {
        if let byteCeiling, payload.data.count > byteCeiling {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "stt-upload-too-large",
                message: "\(provider) accepts at most \(byteCeiling) bytes per upload; this take is "
                    + "\(payload.data.count) bytes (\(Int(seconds.rounded())) s). Record a shorter take or "
                    + "switch to a provider with a higher ceiling.")
        }
        return payload
    }
}
