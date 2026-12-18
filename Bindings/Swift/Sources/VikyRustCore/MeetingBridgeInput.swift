import Foundation
internal import VikyBridge
import VikyEngineCore

enum MeetingInput: Sendable {
    case start(MeetingStartRequest, seed: UUID)
    case replay(Set<MeetingAudioSource>, seed: UUID)
    case stopArchiving
    case stop
    case cancel
    case completion(MeetingCompletion, epoch: UInt64)
}

enum MeetingCompletion: Sendable {
    case recognizerPrepared(MeetingAudioSource, EngineFailure?)
    case captureStarted(MeetingAudioSource, EngineFailure?)
    case captured(MeetingAudioSource, MeetingCapturePacket)
    case captureEnded(MeetingAudioSource, EngineFailure?)
    case captureStopped(MeetingAudioSource)
    case archiveAppended(MeetingAudioSource, EngineFailure?)
    case archiveClosed(RustMeetingArchiveSummary)
    case diarizerOpened(MeetingAudioSource, Result<MeetingDiarizerShape, EngineFailure>)
    case labelled(MeetingAudioSource, operation: UInt64, Result<MeetingLabelResult, EngineFailure>)
    case recognitionConsumed(MeetingAudioSource, window: UInt64, samples: Int)
    case recognized(MeetingAudioSource, window: UInt64, text: String, state: STTResultState)
    case recognitionEnded(MeetingAudioSource, window: UInt64, EngineFailure?)
    case archiveInspected(MeetingAudioSource, Result<Int64, EngineFailure>)
    case archiveRead(MeetingAudioSource, startSample: Int64, Result<[Float], EngineFailure>)
    case timerFired(UInt64)
}

struct MeetingDiarizerShape: Sendable {
    let slotCount: Int
    let frameSeconds: Double
    let embedsVoices: Bool
}

enum MeetingLabelResult: Sendable {
    case probabilities([Float])
    case embedding([Float])
    case text(String)
}

extension MeetingInput {
    func record(in arena: BridgeArena) -> VeMeetingInput {
        var record = VeMeetingInput()
        switch self {
        case .start(let request, let seed):
            record.tag = VE_MEETING_INPUT_START
            record.id_seed = seed.uuid
            record.start = arena.copy([arena.record(request)])
        case .replay(let sources, let seed):
            record.tag = VE_MEETING_INPUT_REPLAY
            record.id_seed = seed.uuid
            record.sources = sources.reduce(0) { $0 | $1.bridgeTag }
        case .stopArchiving: record.tag = VE_MEETING_INPUT_STOP_ARCHIVING
        case .stop: record.tag = VE_MEETING_INPUT_STOP
        case .cancel: record.tag = VE_MEETING_INPUT_CANCEL
        case .completion(let completion, let epoch):
            completion.fill(&record, in: arena)
            record.epoch = epoch
        }
        return record
    }
}

extension MeetingCompletion {
    fileprivate func fill(_ record: inout VeMeetingInput, in arena: BridgeArena) {
        switch self {
        case .recognizerPrepared(let source, let failure):
            record.tag = VE_MEETING_INPUT_RECOGNIZER_PREPARED
            record.source = source.bridgeTag
            record.failure = arena.reference(failure)
        case .captureStarted(let source, let failure):
            record.tag = VE_MEETING_INPUT_CAPTURE_STARTED
            record.source = source.bridgeTag
            record.failure = arena.reference(failure)
        case .captured(let source, let packet):
            record.tag = VE_MEETING_INPUT_CAPTURED
            record.source = source.bridgeTag
            record.start_seconds = packet.captureStartSeconds
            record.end_seconds = packet.captureEndSeconds
            record.samples = arena.samples(packet.chunk.samples)
        case .captureEnded(let source, let failure):
            record.tag = VE_MEETING_INPUT_CAPTURE_ENDED
            record.source = source.bridgeTag
            record.failure = arena.reference(failure)
        case .captureStopped(let source):
            record.tag = VE_MEETING_INPUT_CAPTURE_STOPPED
            record.source = source.bridgeTag
        case .archiveAppended(let source, let failure):
            record.tag = VE_MEETING_INPUT_ARCHIVE_APPENDED
            record.source = source.bridgeTag
            record.failure = arena.reference(failure)
        case .archiveClosed(let summary):
            let lanes = MeetingAudioSource.allCases.map { arena.record(summary, for: $0) }
            record.tag = VE_MEETING_INPUT_ARCHIVE_CLOSED
            record.archive_lanes = arena.copy(lanes)
            record.archive_lane_count = UInt64(lanes.count)
        case .diarizerOpened(let source, let result):
            record.tag = VE_MEETING_INPUT_DIARIZER_OPENED
            record.source = source.bridgeTag
            switch result {
            case .success(let shape): record.diarizer = arena.copy([shape.bridgeRecord])
            case .failure(let failure): record.failure = arena.reference(failure)
            }
        case .labelled(let source, let operation, let result):
            record.source = source.bridgeTag
            record.operation = operation
            switch result {
            case .success(.probabilities(let values)):
                record.tag = VE_MEETING_INPUT_LABEL_PROBABILITIES
                record.samples = arena.samples(values)
            case .success(.embedding(let values)):
                record.tag = VE_MEETING_INPUT_LABEL_EMBEDDING
                record.samples = arena.samples(values)
            case .success(.text(let text)):
                record.tag = VE_MEETING_INPUT_LABEL_TEXT
                record.text = arena.text(text)
            case .failure(let failure):
                record.tag = VE_MEETING_INPUT_LABEL_FAILED
                record.failure = arena.reference(failure)
            }
        case .recognitionConsumed(let source, let window, let samples):
            record.tag = VE_MEETING_INPUT_RECOGNITION_CONSUMED
            record.source = source.bridgeTag
            record.window = window
            record.sample = UInt64(samples)
        case .recognized(let source, let window, let text, let state):
            record.tag = VE_MEETING_INPUT_RECOGNIZED
            record.source = source.bridgeTag
            record.window = window
            record.text = arena.text(text)
            record.text_state = state.bridgeTag
        case .recognitionEnded(let source, let window, let failure):
            record.tag = VE_MEETING_INPUT_RECOGNITION_ENDED
            record.source = source.bridgeTag
            record.window = window
            record.failure = arena.reference(failure)
        case .archiveInspected(let source, let result):
            record.tag = VE_MEETING_INPUT_ARCHIVE_INSPECTED
            record.source = source.bridgeTag
            switch result {
            case .success(let samples): record.sample = UInt64(max(0, samples))
            case .failure(let failure): record.failure = arena.reference(failure)
            }
        case .archiveRead(let source, let startSample, let result):
            record.tag = VE_MEETING_INPUT_ARCHIVE_READ
            record.source = source.bridgeTag
            record.sample = UInt64(startSample)
            switch result {
            case .success(let samples): record.samples = arena.samples(samples)
            case .failure(let failure): record.failure = arena.reference(failure)
            }
        case .timerFired(let timer):
            record.tag = VE_MEETING_INPUT_TIMER_FIRED
            record.operation = timer
        }
    }
}

extension BridgeArena {
    func record(_ segment: MeetingTranscriptSegment) -> VeMeetingSegment {
        var record = VeMeetingSegment()
        record.id = segment.id.uuid
        record.source = segment.source.bridgeTag
        record.start_seconds = segment.startSeconds
        record.end_seconds = segment.endSeconds
        record.text = text(segment.text)
        record.speaker = text(segment.speakerID)
        return record
    }

    func record(_ window: MeetingLabelledWindow) -> VeMeetingWindow {
        var record = VeMeetingWindow()
        record.source = window.source.bridgeTag
        record.index = UInt64(bitPattern: Int64(window.index))
        record.start_seconds = window.startSeconds
        record.end_seconds = window.endSeconds
        record.segments = copy(window.segments.map { self.record($0) })
        record.segment_count = UInt64(window.segments.count)
        return record
    }

    fileprivate func record(_ request: MeetingStartRequest) -> VeMeetingStart {
        var record = VeMeetingStart()
        record.archives_audio = request.archivesAudio ? 1 : 0
        if case .device(let uid, let modelID) = request.microphoneDevice {
            record.has_device = 1
            record.device_uid = text(uid)
            record.device_model = text(modelID)
        }
        record.speakers = copy(request.knownSpeakers.map { self.record($0) })
        record.speaker_count = UInt64(request.knownSpeakers.count)
        return record
    }

    func record(_ speaker: MeetingSpeakerProfile) -> VeMeetingSpeaker {
        var record = VeMeetingSpeaker()
        record.id = text(speaker.id)
        record.name = text(speaker.name)
        record.embedding = samples(speaker.embedding)
        return record
    }

    fileprivate func record(
        _ summary: RustMeetingArchiveSummary, for source: MeetingAudioSource
    ) -> VeMeetingArchiveLane {
        var record = VeMeetingArchiveLane()
        record.source = source.bridgeTag
        if let frames = summary.frameCounts[source] {
            record.has_frame_count = 1
            record.frame_count = UInt64(max(0, frames))
        }
        record.failure = reference(summary.failures[source])
        return record
    }

    fileprivate func reference(_ failure: EngineFailure?) -> UnsafePointer<VeFailure>? {
        failure.flatMap { copy([record($0)]) }
    }

    fileprivate func samples(_ samples: [Float]) -> VeSamples {
        VeSamples(data: copy(samples), count: UInt64(samples.count))
    }
}

extension MeetingDiarizerShape {
    fileprivate var bridgeRecord: VeMeetingDiarizer {
        var record = VeMeetingDiarizer()
        record.slot_count = UInt64(max(0, slotCount))
        record.frame_seconds = frameSeconds
        record.embeds_voices = embedsVoices ? 1 : 0
        return record
    }
}

extension MeetingAudioSource {
    var bridgeTag: UInt32 {
        switch self {
        case .microphone: VE_MEETING_SOURCE_MICROPHONE
        case .system: VE_MEETING_SOURCE_SYSTEM
        }
    }

    init(bridgeTag: UInt32) {
        switch bridgeTag {
        case VE_MEETING_SOURCE_MICROPHONE: self = .microphone
        case VE_MEETING_SOURCE_SYSTEM: self = .system
        default: unknownTag(bridgeTag, "meeting source")
        }
    }
}
