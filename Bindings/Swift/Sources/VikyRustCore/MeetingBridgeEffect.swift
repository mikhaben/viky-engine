import Foundation
internal import VikyBridge
import VikyEngineCore

enum MeetingEffect: Sendable {
    case emit(MeetingEvent)
    case returned(EngineFailure?)
    case settled(MeetingResult)
    case request(MeetingRequest, epoch: UInt64)

    static func copy(_ batch: VeMeetingBatch) -> [MeetingEffect] {
        UnsafeBufferPointer(start: batch.effects, count: Int(batch.effect_count)).compactMap { MeetingEffect($0) }
    }
}

enum MeetingPassEffect: Sendable {
    case request(MeetingRequest)
    case progress(Double)
    case failed(MeetingAudioSource, EngineFailure)
    case finished(MeetingEnhancementResult)

    static func copy(_ batch: VeMeetingBatch) -> [MeetingPassEffect] {
        UnsafeBufferPointer(start: batch.effects, count: Int(batch.effect_count)).map { MeetingPassEffect($0) }
    }

    private init(_ record: VeMeetingEffect) {
        switch record.tag {
        case VE_MEETING_EFFECT_PASS_PROGRESS:
            self = .progress(Double(record.sample) / Double(record.sample_count))
        case VE_MEETING_EFFECT_SOURCE_FAILED:
            self = .failed(record.meetingSource, EngineFailure(record.failure.pointee))
        case VE_MEETING_EFFECT_PASS_FINISHED:
            let result = record.result.pointee
            self = .finished(
                MeetingEnhancementResult(
                    segments: MeetingTranscriptSegment.copy(result.segments, count: result.segment_count),
                    speakers: MeetingSpeakerProfile.copy(result.speakers, count: result.speaker_count)))
        default:
            self = .request(MeetingRequest(record))
        }
    }
}

enum MeetingRequest: Sendable {
    case prepareRecognizer(MeetingAudioSource)
    case openArchive
    case appendArchive(MeetingAudioSource, AudioChunk)
    case closeArchive
    case openDiarizer(MeetingAudioSource)
    case diarize(MeetingAudioSource, operation: UInt64, [Float])
    case finishDiarizer(MeetingAudioSource, operation: UInt64)
    case embed(MeetingAudioSource, operation: UInt64, [Float])
    case decodeTurn(MeetingAudioSource, operation: UInt64, [Float])
    case startSystemCapture
    case startMicrophoneCapture(AudioDeviceSelection)
    case stopCapture(MeetingAudioSource)
    case openRecognition(MeetingAudioSource, window: UInt64)
    case feedRecognition(MeetingAudioSource, window: UInt64, [Float])
    case finishRecognition(MeetingAudioSource, window: UInt64)
    case decodeWindow(MeetingAudioSource, window: UInt64, [Float])
    case inspectArchive(MeetingAudioSource)
    case readArchive(MeetingAudioSource, startSample: Int64, count: Int)
    case startTimer(UInt64, seconds: Double)
    case cancelTimer(UInt64)
    case cancelRecognition(MeetingAudioSource)
    case cancelLabelling(MeetingAudioSource)
    case cancelArchiveRead(MeetingAudioSource)
    case cancelTake
}

extension MeetingEffect {
    fileprivate init?(_ record: VeMeetingEffect) {
        switch record.tag {
        case VE_MEETING_EFFECT_STATE_CHANGED:
            self = .emit(.stateChanged(MeetingState(bridgeTag: record.state)))
        case VE_MEETING_EFFECT_SOURCE_STATE:
            self = .emit(.sourceState(record.meetingSource, MeetingSourceState(record)))
        case VE_MEETING_EFFECT_SOURCE_LEVEL:
            self = .emit(.sourceLevel(record.meetingSource, dbFS: record.level_dbfs))
        case VE_MEETING_EFFECT_TRANSCRIPT_PREVIEW:
            self = .emit(.transcriptPreview(record.meetingSource, text: record.text.required))
        case VE_MEETING_EFFECT_TRANSCRIPT_SEGMENT:
            guard let segment = MeetingTranscriptSegment(record.segment.pointee) else { return nil }
            self = .emit(.transcriptSegment(segment))
        case VE_MEETING_EFFECT_WINDOW_LABELLED:
            self = .emit(.windowLabelled(MeetingLabelledWindow(record.labelled_window.pointee)))
        case VE_MEETING_EFFECT_SPEAKER_REMAPPED:
            self = .emit(
                .speakerRemapped(from: record.text.required, to: record.detail.required, name: record.name.string))
        case VE_MEETING_EFFECT_LABELLING_STOPPED:
            self = .emit(.labellingStopped(source: record.meetingSource, EngineFailure(record.failure.pointee)))
        case VE_MEETING_EFFECT_SOURCE_FAILED:
            self = .emit(.failure(source: record.meetingSource, EngineFailure(record.failure.pointee)))
        case VE_MEETING_EFFECT_FINISHED:
            self = .emit(.finished(MeetingResult(record.result.pointee)))
        case VE_MEETING_EFFECT_RETURNED:
            self = .returned(record.failure.map { EngineFailure($0.pointee) })
        case VE_MEETING_EFFECT_SETTLED:
            self = .settled(MeetingResult(record.result.pointee))
        default:
            self = .request(MeetingRequest(record), epoch: record.epoch)
        }
    }
}

extension MeetingRequest {
    fileprivate init(_ record: VeMeetingEffect) {
        switch record.tag {
        case VE_MEETING_EFFECT_PREPARE_RECOGNIZER: self = .prepareRecognizer(record.meetingSource)
        case VE_MEETING_EFFECT_OPEN_ARCHIVE: self = .openArchive
        case VE_MEETING_EFFECT_APPEND_ARCHIVE:
            self = .appendArchive(
                record.meetingSource,
                AudioChunk(samples: record.samples.values, startSample: Int64(record.sample)))
        case VE_MEETING_EFFECT_CLOSE_ARCHIVE: self = .closeArchive
        case VE_MEETING_EFFECT_OPEN_DIARIZER: self = .openDiarizer(record.meetingSource)
        case VE_MEETING_EFFECT_DIARIZE:
            self = .diarize(record.meetingSource, operation: record.operation, record.samples.values)
        case VE_MEETING_EFFECT_FINISH_DIARIZER:
            self = .finishDiarizer(record.meetingSource, operation: record.operation)
        case VE_MEETING_EFFECT_EMBED:
            self = .embed(record.meetingSource, operation: record.operation, record.samples.values)
        case VE_MEETING_EFFECT_DECODE_TURN:
            self = .decodeTurn(record.meetingSource, operation: record.operation, record.samples.values)
        case VE_MEETING_EFFECT_START_SYSTEM_CAPTURE: self = .startSystemCapture
        case VE_MEETING_EFFECT_START_MICROPHONE_CAPTURE:
            let device = record.text.string.map { AudioDeviceSelection.device(uid: $0, modelID: record.detail.string) }
            self = .startMicrophoneCapture(device ?? .systemDefault)
        case VE_MEETING_EFFECT_STOP_CAPTURE: self = .stopCapture(record.meetingSource)
        case VE_MEETING_EFFECT_OPEN_RECOGNITION:
            self = .openRecognition(record.meetingSource, window: record.window)
        case VE_MEETING_EFFECT_FEED_RECOGNITION:
            self = .feedRecognition(record.meetingSource, window: record.window, record.samples.values)
        case VE_MEETING_EFFECT_FINISH_RECOGNITION:
            self = .finishRecognition(record.meetingSource, window: record.window)
        case VE_MEETING_EFFECT_DECODE_WINDOW:
            self = .decodeWindow(record.meetingSource, window: record.window, record.samples.values)
        case VE_MEETING_EFFECT_INSPECT_ARCHIVE: self = .inspectArchive(record.meetingSource)
        case VE_MEETING_EFFECT_READ_ARCHIVE:
            self = .readArchive(
                record.meetingSource, startSample: Int64(record.sample), count: Int(record.sample_count))
        case VE_MEETING_EFFECT_START_TIMER: self = .startTimer(record.operation, seconds: record.seconds)
        case VE_MEETING_EFFECT_CANCEL_TIMER: self = .cancelTimer(record.operation)
        case VE_MEETING_EFFECT_CANCEL_RECOGNITION: self = .cancelRecognition(record.meetingSource)
        case VE_MEETING_EFFECT_CANCEL_LABELLING: self = .cancelLabelling(record.meetingSource)
        case VE_MEETING_EFFECT_CANCEL_ARCHIVE_READ: self = .cancelArchiveRead(record.meetingSource)
        case VE_MEETING_EFFECT_CANCEL_TAKE: self = .cancelTake
        default: unknownTag(record.tag, "meeting effect")
        }
    }
}

extension VeMeetingEffect {
    fileprivate var meetingSource: MeetingAudioSource { MeetingAudioSource(bridgeTag: source) }
}

extension VeSamples {
    fileprivate var values: [Float] { Array(UnsafeBufferPointer(start: data, count: Int(count))) }
}

extension MeetingTranscriptSegment {
    static func copy(_ segments: UnsafePointer<VeMeetingSegment>?, count: UInt64) -> [MeetingTranscriptSegment] {
        UnsafeBufferPointer(start: segments, count: Int(count)).compactMap { MeetingTranscriptSegment($0) }
    }

    fileprivate init?(_ record: VeMeetingSegment) {
        self.init(
            id: UUID(uuid: record.id),
            source: MeetingAudioSource(bridgeTag: record.source),
            startSeconds: record.start_seconds,
            endSeconds: record.end_seconds,
            text: record.text.required,
            speakerID: record.speaker.string)
    }
}

extension MeetingLabelledWindow {
    fileprivate init(_ record: VeMeetingWindow) {
        self.init(
            source: MeetingAudioSource(bridgeTag: record.source),
            index: Int(record.index),
            startSeconds: record.start_seconds,
            endSeconds: record.end_seconds,
            segments: MeetingTranscriptSegment.copy(record.segments, count: record.segment_count))
    }
}

extension MeetingSpeakerProfile {
    fileprivate static func copy(
        _ speakers: UnsafePointer<VeMeetingSpeaker>?, count: UInt64
    ) -> [MeetingSpeakerProfile] {
        UnsafeBufferPointer(start: speakers, count: Int(count)).map { MeetingSpeakerProfile($0) }
    }

    fileprivate init(_ record: VeMeetingSpeaker) {
        self.init(id: record.id.required, name: record.name.string, embedding: record.embedding.values)
    }
}

extension MeetingSourceState {
    fileprivate init(_ record: VeMeetingEffect) {
        switch record.state {
        case VE_MEETING_SOURCE_STATE_WAITING_FOR_SIGNAL: self = .waitingForSignal
        case VE_MEETING_SOURCE_STATE_ACTIVE: self = .active
        case VE_MEETING_SOURCE_STATE_FAILED: self = .failed(EngineFailure(record.failure.pointee))
        default: unknownTag(record.state, "meeting source state")
        }
    }
}

extension MeetingState {
    fileprivate init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_MEETING_STATE_IDLE: self = .idle
        case VE_MEETING_STATE_PREPARING: self = .preparing
        case VE_MEETING_STATE_RECORDING: self = .recording
        case VE_MEETING_STATE_STOPPING: self = .stopping
        case VE_MEETING_STATE_TRANSCRIBING: self = .transcribing
        case VE_MEETING_STATE_COMPLETED: self = .completed
        case VE_MEETING_STATE_PARTIAL: self = .partial
        case VE_MEETING_STATE_FAILED: self = .failed
        case VE_MEETING_STATE_CANCELLED: self = .cancelled
        default: unknownTag(bridgeTag, "meeting state")
        }
    }
}

extension MeetingResult {
    fileprivate init(_ record: VeMeetingResult) {
        var failures: [MeetingAudioSource: EngineFailure] = [:]
        var archived: [MeetingAudioSource: Bool] = [:]
        var outcomes: [MeetingAudioSource: MeetingLaneOutcome] = [:]
        var labelled: [MeetingAudioSource: Bool] = [:]
        for lane in UnsafeBufferPointer(start: record.lanes, count: Int(record.lane_count)) {
            let source = MeetingAudioSource(bridgeTag: lane.source)
            failures[source] = lane.failure.map { EngineFailure($0.pointee) }
            archived[source] = fact(lane.archive_has_frames)
            outcomes[source] = outcome(lane.outcome)
            labelled[source] = fact(lane.labelling_complete)
        }
        self.init(
            state: MeetingState(bridgeTag: record.state),
            durationSeconds: record.duration_seconds,
            segments: MeetingTranscriptSegment.copy(record.segments, count: record.segment_count),
            sourceFailures: failures,
            archiveContainsFrames: archived,
            laneOutcomes: outcomes,
            labelledWindows: UnsafeBufferPointer(start: record.windows, count: Int(record.window_count))
                .map { MeetingLabelledWindow($0) },
            labellingComplete: labelled,
            speakers: MeetingSpeakerProfile.copy(record.speakers, count: record.speaker_count))
    }
}

private func fact(_ tag: UInt32) -> Bool? {
    switch tag {
    case VE_MEETING_FACT_UNREPORTED: nil
    case VE_MEETING_FACT_NO: false
    case VE_MEETING_FACT_YES: true
    default: unknownTag(tag, "meeting fact")
    }
}

private func outcome(_ tag: UInt32) -> MeetingLaneOutcome? {
    switch tag {
    case VE_MEETING_OUTCOME_UNREPORTED: nil
    case VE_MEETING_OUTCOME_OFF: .off
    case VE_MEETING_OUTCOME_CAPTURED: .captured
    case VE_MEETING_OUTCOME_EMPTY: .empty
    case VE_MEETING_OUTCOME_TRUNCATED: .truncated
    default: unknownTag(tag, "meeting lane outcome")
    }
}
