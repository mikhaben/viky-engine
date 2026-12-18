import AVFoundation
import Foundation
import VikyEngineCore

public struct MeetingArchiveSummary: Sendable, Equatable {
    public let frameCounts: [MeetingAudioSource: Int64]
    public let durations: [MeetingAudioSource: Double]
    public let errors: [MeetingAudioSource: EngineFailure]

    public init(
        frameCounts: [MeetingAudioSource: Int64] = [:], durations: [MeetingAudioSource: Double] = [:],
        errors: [MeetingAudioSource: EngineFailure] = [:]
    ) {
        self.frameCounts = frameCounts
        self.durations = durations
        self.errors = errors
    }
}

public protocol MeetingAudioArchiving: Sendable {
    func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws
    func finish() async -> MeetingArchiveSummary
}

/// Incremental, source-separated Float32 CAF writer. The actor is the sole owner of file handles.
public actor MeetingAudioArchive: MeetingAudioArchiving {
    private let urls: [MeetingAudioSource: URL]
    private var files: [MeetingAudioSource: AVAudioFile] = [:]
    private var expected: [MeetingAudioSource: Int64] = [:]
    private var counts: [MeetingAudioSource: Int64] = [:]
    private var failures: [MeetingAudioSource: EngineFailure] = [:]

    public init(systemURL: URL, microphoneURL: URL? = nil) {
        var urls: [MeetingAudioSource: URL] = [.system: systemURL]
        if let microphoneURL { urls[.microphone] = microphoneURL }
        self.urls = urls
    }

    public func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws {
        guard !chunk.samples.isEmpty else { return }
        guard let url = urls[source] else { return }
        let cursor = expected[source, default: 0]
        guard chunk.startSample >= cursor else {
            let failure = EngineFailure(
                module: .audioInput, kind: .recoverable, code: "meeting-audio-out-of-order",
                message:
                    "meeting audio source=\(source.rawValue) start_sample=\(chunk.startSample), expected_at_least=\(cursor)"
            )
            failures[source] = failure
            throw failure
        }
        let file: AVAudioFile
        do {
            if let existing = files[source] {
                file = existing
            } else {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                file = try AVAudioFile(
                    forWriting: url,
                    settings: [
                        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true,
                    ], commonFormat: .pcmFormatFloat32, interleaved: false)
                files[source] = file
            }
            if chunk.startSample > cursor { try writeSilence(count: chunk.startSample - cursor, to: file) }
            try write(chunk.samples, to: file)
            expected[source] = chunk.startSample + Int64(chunk.samples.count)
            counts[source] = expected[source]
        } catch let failure as EngineFailure {
            failures[source] = failure
            throw failure
        } catch {
            let failure = EngineFailure(
                module: .audioInput, kind: .recoverable, code: "meeting-audio-write-failed",
                message: "meeting audio archive write failed for \(source.rawValue)", underlying: "\(error)")
            failures[source] = failure
            throw failure
        }
    }

    public func finish() async -> MeetingArchiveSummary {
        files.removeAll()
        var verified = counts
        var durations: [MeetingAudioSource: Double] = [:]
        for (source, url) in urls {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let file = try AVAudioFile(forReading: url)
                let frames = Int64(file.length)
                verified[source] = frames
                durations[source] = Double(frames) / 16_000
            } catch {
                failures[source] = EngineFailure(
                    module: .audioInput, kind: .recoverable, code: "meeting-audio-validation-failed",
                    message: "meeting audio archive validation failed for \(source.rawValue)", underlying: "\(error)")
            }
        }
        return MeetingArchiveSummary(frameCounts: verified, durations: durations, errors: failures)
    }

    private func write(_ samples: [Float], to file: AVAudioFile) throws {
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
            let destination = buffer.floatChannelData?[0]
        else { throw ArchiveError.invalidFormat }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in destination.update(from: source.baseAddress!, count: samples.count)
        }
        try file.write(from: buffer)
    }

    private func writeSilence(count: Int64, to file: AVAudioFile) throws {
        let block = 4096
        var remaining = count
        while remaining > 0 {
            let n = min(Int64(block), remaining)
            try write(Array(repeating: 0, count: Int(n)), to: file)
            remaining -= n
        }
    }

    private enum ArchiveError: Error { case invalidFormat }
}

/// Counts the same source frames as `MeetingAudioArchive` without creating files when a meeting
/// starts below the archive disk floor.
actor MeetingNullArchive: MeetingAudioArchiving {
    private var expected: [MeetingAudioSource: Int64] = [:]
    private var counts: [MeetingAudioSource: Int64] = [:]
    private var failures: [MeetingAudioSource: EngineFailure] = [:]

    func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws {
        guard !chunk.samples.isEmpty else { return }
        let cursor = expected[source, default: 0]
        guard chunk.startSample >= cursor else {
            let failure = EngineFailure(
                module: .audioInput,
                kind: .recoverable,
                code: "meeting-audio-out-of-order",
                message:
                    "meeting audio source=\(source.rawValue) start_sample=\(chunk.startSample), expected_at_least=\(cursor)"
            )
            failures[source] = failure
            throw failure
        }
        expected[source] = chunk.startSample + Int64(chunk.samples.count)
        counts[source] = expected[source]
    }

    func finish() async -> MeetingArchiveSummary {
        let durations = counts.mapValues { Double($0) / 16_000 }
        return MeetingArchiveSummary(frameCounts: counts, durations: durations, errors: failures)
    }
}
