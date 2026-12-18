import Foundation
internal import VikyBridge
import VikyEngineCore

public final class RustMeetingTranscript: Sendable {
    private let handle: UInt64

    public init(gridSeconds: Double = RustMeetingSession.labelGridSeconds) throws(EngineFailure) {
        var handle: UInt64 = 0
        switch ve_meeting_transcript_create(VE_ABI_REVISION, gridSeconds, &handle) {
        case VE_STATUS_OK: self.handle = handle
        case VE_STATUS_POLICY_REJECTED:
            throw EngineFailure(
                module: .session, kind: .recoverable, code: "meeting-invalid-configuration",
                message: "grid_seconds=\(gridSeconds), allowed a finite grid of at least one sample")
        case VE_STATUS_INCOMPATIBLE_ABI: throw MeetingBridgeFailure.incompatible
        case VE_STATUS_POISONED: throw MeetingBridgeFailure.poisoned
        case let status: preconditionFailure("the Rust bridge refused a transcript with status \(status)")
        }
    }

    deinit {
        _ = ve_meeting_transcript_close(handle)
    }

    @discardableResult
    public func add(raw segment: MeetingTranscriptSegment) throws(EngineFailure) -> [MeetingTranscriptSegment] {
        try add(raw: [segment], windows: [])
    }

    @discardableResult
    public func add(window: MeetingLabelledWindow) throws(EngineFailure) -> [MeetingTranscriptSegment] {
        try add(raw: [], windows: [window])
    }

    @discardableResult
    public func renameSpeaker(from: String, to: String) throws(EngineFailure) -> [MeetingTranscriptSegment] {
        let arena = BridgeArena()
        var input = VeMeetingTranscriptInput()
        input.tag = VE_MEETING_TRANSCRIPT_RENAME
        input.from = arena.text(from)
        input.to = arena.text(to)
        return try apply(&input, holding: arena)
    }

    fileprivate func add(
        raw: [MeetingTranscriptSegment], windows: [MeetingLabelledWindow]
    ) throws(EngineFailure) -> [MeetingTranscriptSegment] {
        let arena = BridgeArena()
        var input = VeMeetingTranscriptInput()
        input.tag = VE_MEETING_TRANSCRIPT_ADD
        input.segments = arena.copy(raw.map { arena.record($0) })
        input.segment_count = UInt64(raw.count)
        input.windows = arena.copy(windows.map { arena.record($0) })
        input.window_count = UInt64(windows.count)
        return try apply(&input, holding: arena)
    }

    private func apply(
        _ input: inout VeMeetingTranscriptInput, holding arena: BridgeArena
    ) throws(EngineFailure) -> [MeetingTranscriptSegment] {
        var batch = VeMeetingBatch()
        defer { ve_meeting_release(&batch) }
        let status = withExtendedLifetime(arena) { ve_meeting_transcript_apply(handle, &input, &batch) }
        switch status {
        case VE_STATUS_OK:
            return MeetingTranscriptSegment.copy(batch.segments, count: batch.segment_count)
        case VE_STATUS_INVALID_INPUT:
            throw EngineFailure(
                module: .session, kind: .recoverable, code: "meeting-transcript-invalid",
                message: "a meeting segment has no text or its time range is negative, reversed or not finite")
        case VE_STATUS_POISONED: throw MeetingBridgeFailure.poisoned
        default: preconditionFailure("the Rust bridge refused a transcript change with status \(status)")
        }
    }
}

extension MeetingResult {
    public func mergingLabelledWindows() throws(EngineFailure) -> MeetingResult {
        guard !labelledWindows.isEmpty else { return self }
        let merged = try RustMeetingTranscript().add(raw: segments, windows: labelledWindows)
        return MeetingResult(
            state: state, durationSeconds: durationSeconds, segments: merged, sourceFailures: sourceFailures,
            archiveContainsFrames: archiveContainsFrames, laneOutcomes: laneOutcomes,
            labelledWindows: labelledWindows, labellingComplete: labellingComplete, speakers: speakers)
    }
}
