import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite struct MeetingAudioArchiveTests {
    @Test func interleavedLanesWriteAndReadTheirOwnFrames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let system = root.appendingPathComponent("system.caf")
        let mic = root.appendingPathComponent("microphone.caf")
        let archive = MeetingAudioArchive(systemURL: system, microphoneURL: mic)
        try await archive.append(AudioChunk(samples: [1, 2], startSample: 0), source: .system)
        try await archive.append(AudioChunk(samples: [3], startSample: 2), source: .microphone)
        try await archive.append(AudioChunk(samples: [4], startSample: 2), source: .system)
        let summary = await archive.finish()
        #expect(summary.frameCounts[.system] == 3)
        #expect(summary.frameCounts[.microphone] == 3)
        let reader = try MeetingAudioFileReader(url: mic)
        let first = try await reader.nextChunk()
        #expect(first?.samples == [0, 0, 3])
        #expect(try await reader.nextChunk() == nil)
    }

    @Test func outOfOrderInputFailsExplicitly() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        let archive = MeetingAudioArchive(systemURL: url)
        try await archive.append(AudioChunk(samples: [1, 2], startSample: 4), source: .system)
        do {
            try await archive.append(AudioChunk(samples: [3], startSample: 3), source: .system)
            Issue.record("out-of-order input was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "meeting-audio-out-of-order")
        }
    }
}
