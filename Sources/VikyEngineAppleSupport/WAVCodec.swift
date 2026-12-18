import Foundation
import VikyEngineCore

/// Encodes mono Float32 samples as a canonical RIFF/WAVE file with 16-bit PCM data.
///
/// The engine's interchange format is Float32, but every OpenAI-compatible transcription endpoint
/// wants a container. WAV is the cheapest one that needs no codec: a 44-byte header and the samples.
/// On-device engines take the samples directly, so this exists for the cloud upload path alone.
public enum WAVCodec {
    /// RIFF(12) + `fmt `(24) + `data`(8) — the canonical PCM header, no extension chunk.
    private static let headerByteCount = 44
    private static let bytesPerSample = 2
    private static let bitsPerSample: UInt16 = 16
    private static let channelCount: UInt16 = 1

    /// Serializes `samples` as a 16-bit mono WAV file.
    ///
    /// Total by construction — no input traps: a NaN sample encodes as silence and a non-finite or
    /// out-of-range `sampleRate` encodes as 0 Hz (visibly broken input beats a crashed host).
    public static func wavData(from samples: [Float], sampleRate: Double) -> Data {
        let dataByteCount = samples.count * bytesPerSample
        var data = Data(capacity: headerByteCount + dataByteCount)

        func appendASCII(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
        func appendUInt32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func appendUInt16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }

        let rate = sampleRate.isFinite ? UInt32(min(max(sampleRate.rounded(), 0), Double(UInt32.max))) : 0
        let blockAlign = channelCount * UInt16(bytesPerSample)
        // Widened before multiplying, then clamped (E6). `rate` is clamped to `UInt32.max`, not to
        // anything sane, so `rate * blockAlign` overflows and traps for every rate above 2^31 — the
        // one input that could still crash a host through a function whose whole contract is that it
        // cannot. A byte rate that saturates is a header field nothing will play; a trap is a crash.
        let byteRate = UInt32(min(UInt64(rate) * UInt64(blockAlign), UInt64(UInt32.max)))

        appendASCII("RIFF")
        let riffSize = UInt64(headerByteCount - 8) + UInt64(dataByteCount)
        appendUInt32(UInt32(min(riffSize, UInt64(UInt32.max))))  // everything after this field
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32(16)  // PCM `fmt ` chunks are 16 bytes
        appendUInt16(1)  // format tag: uncompressed PCM
        appendUInt16(channelCount)
        appendUInt32(rate)
        appendUInt32(byteRate)
        appendUInt16(blockAlign)
        appendUInt16(bitsPerSample)
        appendASCII("data")
        appendUInt32(UInt32(min(UInt64(dataByteCount), UInt64(UInt32.max))))

        data.append(pcm16Data(from: samples))
        return data
    }

    /// The sample payload alone: little-endian 16-bit mono PCM, no header.
    ///
    /// Headerless PCM is a wire format in its own right — ElevenLabs' `file_format=pcm_s16le_16`
    /// takes exactly these bytes and skips its server-side decode — so the same clamping the WAV
    /// path needs lives here rather than being written twice.
    ///
    /// Total for the same reason: `Int16.init(_:)` traps on NaN and on anything past full scale, and
    /// a stalled converter can hand over either.
    package static func pcm16Data(from samples: [Float]) -> Data {
        // Built as one `[Int16]` and appended in a single copy — a 5-minute take is 4.8 M samples,
        // and per-sample `Data.append` walks that list twice over.
        var pcm = [Int16](repeating: 0, count: samples.count)
        for index in samples.indices {
            let finite = samples[index].isNaN ? 0 : samples[index]
            pcm[index] = Int16(min(max(finite, -1), 1) * 32_767).littleEndian
        }
        return pcm.withUnsafeBytes { Data($0) }
    }

    /// Decodes little-endian PCM16 samples into normalized mono Float32 values.
    package static func floatSamples(
        fromPCM16LE data: Data, module: ModuleKind, channels: Int = 1
    ) throws(EngineFailure) -> [Float] {
        guard channels > 0 else {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "\(module.rawValue)-invalid-pcm",
                message: "PCM16 payload declares channels=\(channels); required a positive channel count"
            )
        }
        let bytesPerFrame = channels.multipliedReportingOverflow(by: 2)
        guard !bytesPerFrame.overflow else {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "\(module.rawValue)-invalid-pcm",
                message: "PCM16 payload declares channels=\(channels); channel stride overflowed"
            )
        }
        let frameBytes = bytesPerFrame.partialValue
        guard data.count.isMultiple(of: frameBytes) else {
            throw EngineFailure(
                module: module,
                kind: .recoverable,
                code: "\(module.rawValue)-invalid-pcm",
                message: channels == 1
                    ? "PCM16 payload has actual_bytes=\(data.count); required 2-byte alignment"
                    : "PCM16 payload has actual_bytes=\(data.count); required \(frameBytes)-byte frame alignment"
            )
        }

        let frames = data.count / frameBytes
        var samples = [Float](repeating: 0, count: frames)
        // ÷32_767 mirrors the ×32_767 encode above, so encode→decode is an identity at full scale;
        // Int16.min is the one extra negative value and clamps to exactly -1.
        let scale = 1 / Float(32_767)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels {
                let offset = data.startIndex + frame * frameBytes + channel * 2
                let low = UInt16(data[offset])
                let high = UInt16(data[offset + 1]) << 8
                let value = Int16(bitPattern: low | high)
                sum += value == Int16.min ? -1 : Float(value) * scale
            }
            samples[frame] = sum / Float(channels)
        }
        return samples
    }
}
