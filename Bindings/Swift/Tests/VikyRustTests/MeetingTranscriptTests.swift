import Foundation
import Testing
import VikyEngineCore
import VikyRust

@Suite("Rust meeting transcript")
struct MeetingTranscriptTests {
    @Test("a labelled window replaces raw text of its own lane and grid window only")
    func windowsReplaceOneCell() throws {
        let raw = try savedSegments()
        let labelled = try segment(.microphone, 30, 30.5, "mic one", id: raw[2].id, speaker: "self")
        let transcript = try RustMeetingTranscript()
        for part in raw { try transcript.add(raw: part) }
        #expect(try transcript.add(window: window(.system, 0, 0, 30)) == [raw[0], raw[2], raw[3]])
        let merged = try transcript.add(window: window(.microphone, 1, 30, 30.5, [labelled]))
        #expect(merged == [raw[0], labelled, raw[3]])
        #expect(merged[1].id == raw[2].id)
    }

    @Test("live and saved projections order the same meeting identically")
    func savedMatchesLive() throws {
        let raw = try savedSegments()
        let windows = [window(.system, 0, 0, 30)]
        let transcript = try RustMeetingTranscript()
        var live: [MeetingTranscriptSegment] = []
        for part in raw.reversed() { live = try transcript.add(raw: part) }
        for labelled in windows { live = try transcript.add(window: labelled) }
        let result = MeetingResult(
            state: .completed, durationSeconds: 31, segments: raw, labelledWindows: windows)
        #expect(try result.mergingLabelledWindows().segments == live)
    }

    @Test("a rename reaches text that arrives after it")
    func renamesApplyForward() throws {
        let transcript = try RustMeetingTranscript()
        let before = try segment(.system, 0, 1, "before", speaker: "voice-1")
        let after = try segment(.system, 30, 31, "after", speaker: "voice-1")
        try transcript.add(window: window(.system, 0, 0, 30, [before]))
        #expect(try transcript.renameSpeaker(from: "voice-1", to: "maria").map(\.speakerID) == ["maria"])
        let merged = try transcript.add(window: window(.system, 1, 30, 31, [after]))
        #expect(merged.map(\.speakerID) == ["maria", "maria"])
    }

    @Test("a result without labelled windows is returned unchanged")
    func nothingToMerge() throws {
        let result = MeetingResult(state: .completed, durationSeconds: 31, segments: try savedSegments())
        #expect(try result.mergingLabelledWindows() == result)
    }

    @Test("a corrupt saved segment and an unusable grid fail by name")
    func invalidInputIsNamed() throws {
        let saved = #"""
            {"id":"00000000-0000-0000-0000-000000000001","source":"system","startSeconds":2,"endSeconds":1,"text":"x"}
            """#
        let corrupt = try JSONDecoder().decode(MeetingTranscriptSegment.self, from: Data(saved.utf8))
        let transcript = try RustMeetingTranscript()
        #expect { try transcript.add(raw: corrupt) } throws: { hasCode($0, "meeting-transcript-invalid") }
        #expect(try transcript.add(raw: segment(.system, 0, 1, "intact")).count == 1)
        #expect { try RustMeetingTranscript(gridSeconds: 0) } throws: { hasCode($0, "meeting-invalid-configuration") }
    }
}

private func savedSegments() throws -> [MeetingTranscriptSegment] {
    [
        try segment(.microphone, 0, 30, "mic zero"),
        try segment(.system, 0, 30, "system zero"),
        try segment(.microphone, 30, 30.5, "mic one"),
        try segment(.system, 30, 31, "system one"),
    ]
}

private func segment(
    _ source: MeetingAudioSource, _ start: Double, _ end: Double, _ text: String, id: UUID = UUID(),
    speaker: String? = nil
) throws -> MeetingTranscriptSegment {
    try #require(
        MeetingTranscriptSegment(
            id: id, source: source, startSeconds: start, endSeconds: end, text: text, speakerID: speaker))
}

private func window(
    _ source: MeetingAudioSource, _ index: Int, _ start: Double, _ end: Double,
    _ segments: [MeetingTranscriptSegment] = []
) -> MeetingLabelledWindow {
    MeetingLabelledWindow(
        source: source, index: index, startSeconds: start, endSeconds: end, segments: segments)
}

private func hasCode(_ error: any Error, _ code: String) -> Bool {
    (error as? EngineFailure)?.code == code
}
