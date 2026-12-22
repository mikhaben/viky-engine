import AVFoundation
import Foundation
import VikyEngineCore

/// Turns a cloud synthesizer's encoded response into the engine's interchange format: mono Float32
/// samples plus the rate they are at (T1).
///
/// **Why samples and not bytes.** Every cloud TTS endpoint here answers with a container — MP3
/// mostly — and handing those bytes straight to a consumer works exactly once: the moment AEC lands,
/// the engine owns an output graph that mixes and echo-cancels, and a graph cannot mix an MP3. Bytes
/// now would buy a second migration later. Decoding here also makes metering exact (RMS over the
/// real samples, not a synthetic envelope) and deletes the consumer's hand-rolled RIFF writers.
///
/// **Why a temp file.** `AVAudioFile` reads a URL, not a `Data`. The in-memory alternative is
/// `AVAudioConverter` over a manually-parsed frame stream, which means owning an MP3 frame parser —
/// dumb and correct beats clever and subtly wrong on containers we do not control. The cost is one
/// write plus one read of a few hundred KB; if QA ever shows it in the latency budget, this is the
/// one function that has to change.
package enum AudioBytesDecoder {

    /// Decoded audio and the rate it is actually at — which is the endpoint's answer, not a guess:
    /// ``TTSCapabilities/outputSampleRate`` is a pre-flight hint and this is what supersedes it.
    package struct Decoded: Sendable, Equatable {
        package var samples: [Float]
        package var sampleRate: Double
    }

    /// 8 192 frames is ~0.34 s at 24 kHz: large enough that the per-read overhead disappears against
    /// the decode itself, small enough that the transfer buffer stays at 32 KB regardless of how
    /// long the utterance is. Nothing is capped by it — it is a stride, not a limit.
    private static let readChunkFrames: AVAudioFrameCount = 8_192
    /// ElevenLabs documents a 40-minute maximum audio response; decoded frames must not exceed
    /// that duration even when a provider sends an unexpectedly large container.
    private static let maxDecodedAudioSeconds: Int64 = 40 * 60

    /// Decodes `bytes` into samples.
    ///
    /// - Parameters:
    ///   - fileExtension: the container the caller asked the endpoint for (`"mp3"`, `"wav"`).
    ///     `AVAudioFile` sniffs content, but a matching extension is what keeps a decoder from
    ///     having to guess, and every caller here knows what it requested.
    ///   - source: names the provider in any failure — "the audio came back undecodable" is not a
    ///     bug report anyone can act on without knowing whose audio.
    ///   - spillDirectory: where the temporary file goes. Defaults to the system temporary
    ///     directory, which is what every caller wants; a caller that needs the spill inside its own
    ///     container (or a test that wants to watch the file appear and vanish) passes its own.
    ///
    /// Throws `CancellationError` when the enclosing task was cancelled — checked before the write,
    /// and once per read, so a consumer that hangs up mid-utterance stops paying for the decode.
    /// Everything else is an `EngineFailure` stamped `.tts`. The temp file is removed on every path,
    /// including the throwing ones.
    package static func decode(
        _ bytes: Data, fileExtension: String, source: String,
        spillDirectory: URL = FileManager.default.temporaryDirectory
    ) async throws -> Decoded {
        guard bytes.isEmpty == false else {
            throw failure(
                code: "tts-empty-audio",
                message: "\(source) answered with an empty body where the synthesized audio should be")
        }
        try Task.checkCancellation()

        let url = spillDirectory.appending(path: "\(UUID().uuidString)-tts.\(fileExtension)")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try bytes.write(to: url)
        } catch {
            throw failure(
                code: "tts-decode-failed",
                message: "the \(bytes.count)-byte \(source) response could not be spilled to a temporary "
                    + "file to be decoded",
                underlying: String(describing: error))
        }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw failure(
                code: "tts-decode-failed",
                message: "\(source) answered with \(bytes.count) bytes that are not decodable audio "
                    + "(expected a \(fileExtension) container)",
                underlying: String(describing: error))
        }

        // `processingFormat` is documented as deinterleaved Float32 whatever the file holds, so the
        // guard below should be unreachable. It is here anyway for the same reason the write-callback
        // guard is (A4): reading channel 0 of an interleaved buffer silently yields correct-looking
        // garbage, and silent corruption is the one failure mode worth spending three lines on.
        let format = file.processingFormat
        guard format.commonFormat == .pcmFormatFloat32, format.isInterleaved == false else {
            throw failure(
                code: "tts-unsupported-buffer",
                message: "\(source)'s audio decodes to a format this engine cannot read "
                    + "(commonFormat=\(format.commonFormat.rawValue), interleaved=\(format.isInterleaved))")
        }
        // The last provider-controlled number on this path, and the only one that would otherwise
        // reach a consumer unchecked. Measured on this machine (2026-08-02): `AVAudioFile` refuses
        // to *open* a container declaring an absurdly large rate — 4 000 000 000 Hz is rejected, so
        // there is no upper bound to invent here — but it opens one declaring **zero** perfectly
        // happily, and `AVAudioFormat` accepts a 0 Hz format too, so nothing downstream catches it
        // either. A chunk carrying a zero rate is not audio: it is a duration nobody can compute and
        // a division by zero several layers from the response that caused it.
        guard format.sampleRate > 0 else {
            throw failure(
                code: "tts-unsupported-buffer",
                message: "\(source)'s audio declares a sample rate of \(format.sampleRate) Hz, which is "
                    + "not a rate it can be played or measured at")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: readChunkFrames) else {
            throw failure(
                code: "tts-decode-failed",
                message: "could not allocate a \(readChunkFrames)-frame buffer to decode \(source)'s audio")
        }

        let channelCount = Int(format.channelCount)
        var samples: [Float] = []
        // A hint, capped by the input's own size: `file.length` comes from the container's header,
        // which is the provider's bytes, and a WAV declaring a 4 GB `data` chunk in a 44-byte body
        // would otherwise reserve gigabytes before the first read. Compressed input legitimately
        // decodes to more frames than it has bytes (the MP3 fixture is 1 045 bytes and 5 760
        // frames), so the array still grows past this — which costs a realloc, not correctness.
        let maxFrames = Int64(format.sampleRate * Double(Self.maxDecodedAudioSeconds))
        let maxReasonableFrames = Int(min(maxFrames, Int64(bytes.count) * 32))
        samples.reserveCapacity(min(Int(file.length), maxReasonableFrames))
        // Gated on `framePosition`, never on a "read returned zero" convention: `read(into:)` throws
        // rather than returning an empty buffer at exact EOF for some container/format pairs, and a
        // loop that learns EOF from the throw cannot tell it apart from a corrupt tail.
        while file.framePosition < file.length {
            try Task.checkCancellation()
            do {
                try file.read(into: buffer)
            } catch {
                throw failure(
                    code: "tts-decode-failed",
                    message: "\(source)'s audio stopped decoding \(samples.count) samples in — the "
                        + "response is truncated or corrupt",
                    underlying: String(describing: error))
            }
            let frames = Int(buffer.frameLength)
            if frames == 0 { break }
            guard let channels = buffer.floatChannelData else {
                throw failure(
                    code: "tts-unsupported-buffer",
                    message: "\(source)'s audio decoded into a buffer with no float channel data")
            }
            let askedFrames = Int64(samples.count) + Int64(frames)
            guard askedFrames <= maxFrames else {
                throw failure(
                    code: "tts-audio-too-long",
                    message: "\(source) decoded audio exceeds max_frames=\(maxFrames), actual=\(askedFrames);"
                        + " asked for at most \(Self.maxDecodedAudioSeconds) seconds")
            }
            append(frames: frames, from: channels, channelCount: channelCount, to: &samples)
        }

        // A container that parses but holds no audio is the same failure as no body at all, and it
        // has to be named here: an empty chunk travels all the way to a consumer as a successful
        // synthesis that plays nothing, which looks like broken playback rather than a bad response.
        guard samples.isEmpty == false else {
            throw failure(
                code: "tts-empty-audio",
                message: "\(source) answered with a decodable \(fileExtension) container holding no "
                    + "audio (\(bytes.count) bytes, 0 frames)")
        }
        return Decoded(samples: samples, sampleRate: format.sampleRate)
    }

    /// Copies one buffer's frames, downmixed to mono and NaN-free.
    ///
    /// Mono because ``TTSChunk`` carries a flat sample array with no channel count — there is
    /// nowhere for a second channel to go, and dropping it (rather than averaging) would silence
    /// anything panned hard right. Every endpoint here answers mono today; the average is what keeps
    /// a stereo answer audible instead of half-lost.
    ///
    /// Non-finite-free because a NaN reaches the output graph as a click at best, and `Int16(_:)`
    /// traps on it in any downstream encode — as it does on `±inf`, which is why the filter is
    /// `isFinite` and not `isNaN`. A decoder should never emit either; this costs a compare per
    /// sample and means it cannot matter.
    private static func append(
        frames: Int, from channels: UnsafePointer<UnsafeMutablePointer<Float>>, channelCount: Int,
        to samples: inout [Float]
    ) {
        if channelCount == 1 {
            let channel = channels[0]
            var allFinite = true
            for index in 0..<frames where !channel[index].isFinite {
                allFinite = false
                break
            }
            if allFinite {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: frames))
            } else {
                for index in 0..<frames {
                    let sample = channel[index]
                    samples.append(sample.isFinite ? sample : 0)
                }
            }
            return
        }
        let scale = 1 / Float(channelCount)
        for index in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channelCount {
                let sample = channels[channel][index]
                sum += sample.isFinite ? sample : 0
            }
            samples.append(sum * scale)
        }
    }

    private static func failure(code: String, message: String, underlying: String? = nil) -> EngineFailure {
        EngineFailure(module: .tts, kind: .recoverable, code: code, message: message, underlying: underlying)
    }
}
