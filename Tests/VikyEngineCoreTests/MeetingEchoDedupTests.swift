import Testing

@testable import VikyEngineCore

@Suite("Meeting echo deduplication")
struct MeetingEchoDedupTests {
    @Test("a speakerphone session drops every echoed microphone line")
    func systemicEchoIsRemovedIncludingIsolatedLines() throws {
        let echoIndices: Set<Int> = [0, 1, 2, 4, 5, 6, 8, 9]
        var segments: [MeetingTranscriptSegment] = []
        for index in 0..<10 {
            let start = Double(index) * 3
            let systemText = "Remote sentence number \(index) is being discussed"
            let microphoneText =
                echoIndices.contains(index)
                ? systemText
                : "My interjection \(index) adds a different point"
            segments.append(
                try #require(
                    MeetingTranscriptSegment(
                        source: .system,
                        startSeconds: start,
                        endSeconds: start + 1,
                        text: systemText)))
            segments.append(
                try #require(
                    MeetingTranscriptSegment(
                        source: .microphone,
                        startSeconds: start + 0.4,
                        endSeconds: start + 1.4,
                        text: microphoneText)))
        }

        let kept = MeetingEchoDedup.apply(segments)

        #expect(kept.count == 12)
        #expect(
            kept.filter { $0.source == .microphone }.map(\.text) == [
                "My interjection 3 adds a different point",
                "My interjection 7 adds a different point",
            ])
    }

    @Test("a healthy session keeps agreement that merely resembles the other side")
    func aSingleCoincidentalMatchIsKept() throws {
        var segments: [MeetingTranscriptSegment] = []
        for index in 0..<10 {
            let start = Double(index) * 3
            let systemText =
                index == 0
                ? "Yes, exactly"
                : "Remote topic \(index) needs another review"
            let microphoneText =
                index == 0
                ? "Yes, exactly"
                : "My reply \(index) moves this discussion forward"
            segments.append(
                try #require(
                    MeetingTranscriptSegment(
                        source: .system,
                        startSeconds: start,
                        endSeconds: start + 1,
                        text: systemText)))
            segments.append(
                try #require(
                    MeetingTranscriptSegment(
                        source: .microphone,
                        startSeconds: start + 0.4,
                        endSeconds: start + 1.4,
                        text: microphoneText)))
        }

        let kept = MeetingEchoDedup.apply(segments)

        #expect(kept.count == segments.count)
        #expect(kept.filter { $0.source == .microphone }.count == 10)
    }
}
