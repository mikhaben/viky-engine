import AVFoundation
import Foundation
import VikyEngineAppleSupport
import VikyEngineCore

/// Encodes the engine's Float32 samples as 16 kHz mono 32 kbps AAC in an m4a container.
///
/// Ported from viky-voice's `UploadEncoder` + `AudioTranscoder`, with the file source replaced by
/// the engine's in-memory samples. Two things carry over unchanged because they were paid for:
/// **one** long-lived `AVAudioConverter` for the whole take (a converter rebuilt per chunk loses
/// resampler filter state at the chunk boundaries), and `AVAudioFile` with compressed `settings`
/// doing the encode as each PCM buffer is written — no separate `AVAssetWriter` pipeline.
///
/// 32 kbps rather than Whispering's 24 kbps Opus: AVFoundation has no Ogg muxer, and AAC's
/// efficiency floor is higher, so the comparable-quality bitrate is a notch above.
package enum AACEncoder {

    private static let outputSampleRate: Double = SampleClock.sampleRate
    private static let bitRate = 32_000
    private static let chunkFrames: AVAudioFrameCount = 4096

    struct Failure: Error {}

    /// Encodes to a temporary file and reads it back. The file is the encoder's only output form —
    /// `AVAudioFile` flushes the container's trailer on deallocation, so the write is scoped to a
    /// nested call and the bytes are read only after it returns.
    package static func m4aData(from samples: [Float], sampleRate: Double) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)-upload.m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(samples: samples, sampleRate: sampleRate, to: url)
        return try Data(contentsOf: url)
    }

    private static func write(samples: [Float], sampleRate: Double, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: outputSampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        guard
            let inputFormat = monoFloat32(at: sampleRate),
            let converter = AVAudioConverter(from: inputFormat, to: file.processingFormat),
            let output = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames),
            let feed = SampleFeed(samples: samples, format: inputFormat, chunkFrames: chunkFrames)
        else {
            throw Failure()
        }

        let input: AVAudioConverterInputBlock = { _, status in feed.next(status) }
        while true {
            // A cancelled turn must not keep encoding a multi-minute take to completion only to
            // discard it — the pull loop is the only place in this path long enough to notice.
            try Task.checkCancellation()
            output.frameLength = 0
            var conversionError: NSError?
            switch converter.convert(to: output, error: &conversionError, withInputFrom: input) {
            case .haveData: try file.write(from: output)
            case .inputRanDry: continue
            case .endOfStream: return
            case .error: throw conversionError ?? Failure()
            @unknown default: throw Failure()
            }
        }
    }

    /// Hands the take to the converter in `chunkFrames`-sized slices.
    ///
    /// `@unchecked Sendable` because `AVAudioConverterInputBlock` is typed `@Sendable`. Safe as
    /// declared: the converter's documented contract calls the input block synchronously, on the
    /// thread that called `convert(to:error:withInputFrom:)`, never concurrently and never after
    /// that call returns — so nothing here is ever actually shared across threads.
    private final class SampleFeed: @unchecked Sendable {
        private let samples: [Float]
        private let buffer: AVAudioPCMBuffer
        private var offset = 0

        init?(samples: [Float], format: AVAudioFormat, chunkFrames: AVAudioFrameCount) {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else { return nil }
            self.samples = samples
            self.buffer = buffer
        }

        func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            guard offset < samples.count else {
                status.pointee = .endOfStream
                return nil
            }
            let count = min(Int(buffer.frameCapacity), samples.count - offset)
            buffer.frameLength = AVAudioFrameCount(count)
            if let channel = buffer.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { source in
                    guard let base = source.baseAddress else { return }
                    channel.update(from: base + offset, count: count)
                }
            }
            offset += count
            status.pointee = .haveData
            return buffer
        }
    }
}
