import Foundation
internal import VikyBridge
import VikyEngineCore

final class MeetingPassBridge: Sendable {
    let opening: [MeetingPassEffect]
    private let handle: UInt64

    convenience init(
        labelling laneSamples: [MeetingAudioSource: Int64], knownSpeakers: [MeetingSpeakerProfile],
        blockSeconds: Double, maxTurnSeconds: Double
    ) throws(EngineFailure) {
        let arena = BridgeArena()
        var request = VeMeetingPass()
        request.tag = VE_MEETING_PASS_LABEL
        request.id_seed = UUID().uuid
        request.block_seconds = blockSeconds
        request.max_turn_seconds = maxTurnSeconds
        request.archive_lanes = arena.copy(
            laneSamples.map { source, samples in
                var lane = VeMeetingArchiveLane()
                lane.source = source.bridgeTag
                lane.has_frame_count = 1
                lane.frame_count = UInt64(max(0, samples))
                return lane
            })
        request.archive_lane_count = UInt64(laneSamples.count)
        request.speakers = arena.copy(knownSpeakers.map { arena.record($0) })
        request.speaker_count = UInt64(knownSpeakers.count)
        try self.init(request, holding: arena)
    }

    convenience init(
        repairing segments: [MeetingTranscriptSegment], archived: Set<MeetingAudioSource>, gridSeconds: Double,
        maxTurnSeconds: Double
    ) throws(EngineFailure) {
        let arena = BridgeArena()
        var request = VeMeetingPass()
        request.tag = VE_MEETING_PASS_REPAIR_SEAMS
        request.grid_seconds = gridSeconds
        request.max_turn_seconds = maxTurnSeconds
        request.archive_lanes = arena.copy(
            archived.map { source in
                var lane = VeMeetingArchiveLane()
                lane.source = source.bridgeTag
                return lane
            })
        request.archive_lane_count = UInt64(archived.count)
        request.segments = arena.copy(segments.map { arena.record($0) })
        request.segment_count = UInt64(segments.count)
        try self.init(request, holding: arena)
    }

    private init(_ request: VeMeetingPass, holding arena: BridgeArena) throws(EngineFailure) {
        var request = request
        request.abi_revision = VE_ABI_REVISION
        var handle: UInt64 = 0
        var batch = VeMeetingBatch()
        defer { ve_meeting_release(&batch) }
        let status = withExtendedLifetime(arena) { ve_meeting_pass_create(&request, &handle, &batch) }
        switch status {
        case VE_STATUS_OK:
            self.handle = handle
            self.opening = MeetingPassEffect.copy(batch)
        case VE_STATUS_INVALID_INPUT:
            throw EngineFailure(
                module: .session, kind: .recoverable, code: "meeting-transcript-invalid",
                message: "a meeting segment has no text or its time range is negative, reversed or not finite")
        case VE_STATUS_INCOMPATIBLE_ABI: throw MeetingBridgeFailure.incompatible
        case VE_STATUS_POISONED: throw MeetingBridgeFailure.poisoned
        default: preconditionFailure("the Rust bridge refused a meeting pass with status \(status)")
        }
    }

    deinit {
        _ = ve_meeting_pass_close(handle)
    }

    func step(_ completion: MeetingCompletion) throws(EngineFailure) -> [MeetingPassEffect] {
        let arena = BridgeArena()
        var record = MeetingInput.completion(completion, epoch: 0).record(in: arena)
        var batch = VeMeetingBatch()
        defer { ve_meeting_release(&batch) }
        let status = withExtendedLifetime(arena) { ve_meeting_pass_step(handle, &record, &batch) }
        switch status {
        case VE_STATUS_OK: return MeetingPassEffect.copy(batch)
        case VE_STATUS_POISONED: throw MeetingBridgeFailure.poisoned
        default: preconditionFailure("the Rust bridge refused a meeting pass step with status \(status)")
        }
    }
}
