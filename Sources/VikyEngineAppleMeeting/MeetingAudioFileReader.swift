import AVFoundation
import Foundation
import VikyEngineCore

/// Pull-based bounded reader. It performs no producer work and allocates only one existing capture
/// buffer per `nextChunk` call.
public actor MeetingAudioFileReader {
    private let file: AVAudioFile
    private var cursor: Int64 = 0
    private let bufferFrames: AVAudioFrameCount
    private let beforeAccess: @Sendable (Bool) async -> Void

    public init(url: URL, bufferFrames: AVAudioFrameCount = 4_096) throws {
        try self.init(url: url, bufferFrames: bufferFrames, beforeAccess: { _ in })
    }

    package init(
        url: URL, bufferFrames: AVAudioFrameCount = 4_096, beforeAccess: @escaping @Sendable (Bool) async -> Void
    ) throws {
        precondition(bufferFrames > 0)
        let file = try AVAudioFile(forReading: url)
        guard file.fileFormat.sampleRate == 16_000, file.fileFormat.channelCount == 1,
            file.processingFormat.commonFormat == .pcmFormatFloat32
        else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "meeting-archive-invalid-format",
                message: "Meeting recovery audio must be 16 kHz mono Float32 PCM")
        }
        self.file = file
        self.bufferFrames = bufferFrames
        self.beforeAccess = beforeAccess
    }

    public var totalSamples: Int64 {
        get async {
            await beforeAccess(true)
            return file.length
        }
    }

    /// Reads an explicit sample range. Repositions the file; `nextChunk` reseeks from its own
    /// cursor, so the two can be interleaved on one reader.
    public func samples(from startSample: Int64, count: Int) async throws -> [Float] {
        await beforeAccess(false)
        try Task.checkCancellation()
        guard count > 0 else { return [] }
        let start = max(0, min(startSample, file.length))
        let remaining = file.length - start
        let requested = min(min(Int64(count), remaining), Int64(AVAudioFrameCount.max))
        guard requested > 0 else { return [] }
        file.framePosition = start
        let frameCount = AVAudioFrameCount(requested)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
            return []
        }
        // One `read` can return fewer frames than asked (a 400,000-frame read of a Float32 CAF
        // returned 399,872), so read on until the range is filled or the file stops yielding.
        var samples: [Float] = []
        samples.reserveCapacity(Int(requested))
        while samples.count < Int(requested) {
            let wanted = AVAudioFrameCount(Int(requested) - samples.count)
            try file.read(into: buffer, frameCount: wanted)
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return samples
    }

    public func nextChunk() throws -> AudioChunk? {
        try Task.checkCancellation()
        file.framePosition = cursor
        guard file.framePosition < file.length else { return nil }
        let remaining = file.length - file.framePosition
        let count = AVAudioFrameCount(min(Int64(bufferFrames), remaining))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else { return nil }
        try file.read(into: buffer, frameCount: count)
        guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { return nil }
        let values = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        defer { cursor += Int64(values.count) }
        return AudioChunk(samples: values, startSample: cursor)
    }
}
