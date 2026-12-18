import Foundation
import VikyEngineAppleMeeting
import VikyEngineCore
import VikyRustCore

struct AppleMeetingArchives: RustMeetingArchives {
    func makeWriter(systemURL: URL, microphoneURL: URL?) -> any RustMeetingArchiveWriter {
        AppleArchiveWriter(archive: MeetingAudioArchive(systemURL: systemURL, microphoneURL: microphoneURL))
    }

    func openReader(at url: URL) throws -> any RustMeetingArchiveReader {
        AppleArchiveReader(reader: try MeetingAudioFileReader(url: url))
    }
}

private struct AppleArchiveWriter: RustMeetingArchiveWriter {
    let archive: MeetingAudioArchive

    func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws {
        try await archive.append(chunk, source: source)
    }

    func finish() async -> RustMeetingArchiveSummary {
        let summary = await archive.finish()
        return RustMeetingArchiveSummary(frameCounts: summary.frameCounts, failures: summary.errors)
    }
}

private struct AppleArchiveReader: RustMeetingArchiveReader {
    let reader: MeetingAudioFileReader

    var totalSamples: Int64 {
        get async { await reader.totalSamples }
    }

    func samples(from startSample: Int64, count: Int) async throws -> [Float] {
        try await reader.samples(from: startSample, count: count)
    }
}
