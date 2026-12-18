import Foundation
import Testing
import VikyEngineCore

@Suite struct MeetingTranscriptAssemblerTests {
    @Test func previewAndLockedTextNeverBecomeDurable() {
        var assembler = MeetingTranscriptAssembler()
        assembler.beginWindow(source: .system, id: MeetingSTTWindowID(rawValue: 0), range: 1...2)
        #expect(
            assembler.consume(
                STTResult(text: " hello", state: .preview), source: .system, windowID: MeetingSTTWindowID(rawValue: 0)
            ).count == 1)
        #expect(
            assembler.consume(
                STTResult(text: " hello world", state: .locked), source: .system,
                windowID: MeetingSTTWindowID(rawValue: 0)
            ).count == 1)
        #expect(
            assembler.finish(source: .system, windowID: MeetingSTTWindowID(rawValue: 0)).compactMap {
                if case .transcriptSegment = $0 { return $0 }
                return nil
            }.count == 1)
    }

    @Test func finalIsExactRangeAndIdempotent() {
        var assembler = MeetingTranscriptAssembler()
        let id = MeetingSTTWindowID(rawValue: 2)
        assembler.beginWindow(source: .microphone, id: id, range: 3.5...4.5)
        let first = assembler.consume(STTResult(text: "hi", state: .final), source: .microphone, windowID: id)
        let second = assembler.consume(STTResult(text: "hi", state: .final), source: .microphone, windowID: id)
        guard case .transcriptSegment(let segment) = first[0] else {
            Issue.record("missing segment")
            return
        }
        #expect(segment.startSeconds == 3.5)
        #expect(segment.endSeconds == 4.5)
        #expect(second.isEmpty)
    }

    @Test func multiPacketWindowUsesFirstFedStartAndLatestFedEnd() {
        var assembler = MeetingTranscriptAssembler()
        let id = MeetingSTTWindowID(rawValue: 0)
        assembler.beginWindow(source: .system, id: id, range: 0...60)
        assembler.updateWindowRange(source: .system, id: id, range: 1.25...1.5)
        assembler.updateWindowRange(source: .system, id: id, range: 1.5...1.875)
        let events = assembler.consume(STTResult(text: "window", state: .final), source: .system, windowID: id)
        guard case .transcriptSegment(let segment) = events[0] else {
            Issue.record("missing segment")
            return
        }
        #expect(segment.startSeconds == 1.25)
        #expect(segment.endSeconds == 1.875)
    }

    @Test func meetingResultSortsCrossSourceSegmentsByDocumentedTieBreakers() {
        let first = MeetingTranscriptSegment(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, source: .system, startSeconds: 2,
            endSeconds: 3, text: "others")!
        let second = MeetingTranscriptSegment(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, source: .microphone, startSeconds: 1,
            endSeconds: 2, text: "you")!
        let result = MeetingResult(state: .completed, durationSeconds: 1, segments: [first, second])
        #expect(result.segments.map(\.text) == ["you", "others"])
    }

    @Test func laterWindowPreviewDoesNotReleaseEarlierWindow() {
        var assembler = MeetingTranscriptAssembler()
        assembler.beginWindow(source: .system, id: MeetingSTTWindowID(rawValue: 0), range: 0...1)
        assembler.beginWindow(source: .system, id: MeetingSTTWindowID(rawValue: 1), range: 1...2)
        _ = assembler.consume(
            STTResult(text: "later", state: .preview), source: .system, windowID: MeetingSTTWindowID(rawValue: 1))
        #expect(
            assembler.consume(
                STTResult(text: "later", state: .final), source: .system, windowID: MeetingSTTWindowID(rawValue: 1)
            ).isEmpty)
        let released = assembler.consume(
            STTResult(text: "first", state: .final), source: .system, windowID: MeetingSTTWindowID(rawValue: 0))
        #expect(
            released.compactMap {
                if case .transcriptSegment = $0 { return $0 }
                return nil
            }.count == 2)
    }

    @Test func revisedPreviewsDoNotBlockTheFinalTranscript() {
        var assembler = MeetingTranscriptAssembler()
        let id = MeetingSTTWindowID(rawValue: 0)
        assembler.beginWindow(source: .microphone, id: id, range: 0...3)

        let first = assembler.consume(
            STTResult(text: "first hypothesis", state: .preview),
            source: .microphone, windowID: id)
        let revised = assembler.consume(
            STTResult(text: "revised words", state: .preview),
            source: .microphone, windowID: id)
        let final = assembler.consume(
            STTResult(text: "the final transcript", state: .final),
            source: .microphone, windowID: id)

        #expect(
            first.contains {
                if case .transcriptPreview = $0 { return true }
                return false
            })
        #expect(
            revised.contains {
                if case .transcriptPreview = $0 { return true }
                return false
            })
        guard case .transcriptSegment(let segment) = final.first else {
            Issue.record("revised previews prevented the final segment")
            return
        }
        #expect(segment.text == "the final transcript")
    }

    @Test func nonCumulativeLockedResultFailsWithoutDuplicatingText() {
        var assembler = MeetingTranscriptAssembler()
        let id = MeetingSTTWindowID(rawValue: 0)
        assembler.beginWindow(source: .system, id: id, range: 0...1)
        _ = assembler.consume(STTResult(text: "one", state: .locked), source: .system, windowID: id)
        let events = assembler.consume(STTResult(text: "two", state: .locked), source: .system, windowID: id)
        guard case .failure(_, let failure) = events.first else {
            Issue.record("missing failure")
            return
        }
        #expect(failure.code == "meeting-stt-noncumulative")
    }

    @Test func finalThatRewritesLockedPrefixSettles() {
        var assembler = MeetingTranscriptAssembler()
        let id = MeetingSTTWindowID(rawValue: 0)
        assembler.beginWindow(source: .system, id: id, range: 0...30)
        _ = assembler.consume(STTResult(text: "hello world", state: .locked), source: .system, windowID: id)
        let events = assembler.consume(STTResult(text: "Hello World.", state: .final), source: .system, windowID: id)

        #expect(events.count == 1)
        guard case .transcriptSegment(let segment) = events.first else {
            Issue.record("the rewritten final did not settle: \(events)")
            return
        }
        #expect(segment.text == "Hello World.")
        #expect(segment.startSeconds == 0)
        #expect(segment.endSeconds == 30)
    }
}
