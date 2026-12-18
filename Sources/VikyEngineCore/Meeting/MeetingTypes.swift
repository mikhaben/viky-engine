import Foundation

public enum MeetingAudioSource: String, Codable, Sendable, CaseIterable {
    case microphone
    case system
}

public protocol MeetingMicrophoneInput: Sendable {
    func startMeetingCapture(device: AudioDeviceSelection) async throws -> AsyncThrowingStream<
        MeetingCapturePacket, Error
    >
    func stopMeetingCapture() async
}

public enum MeetingCaptureBackend: String, Codable, Sendable {
    case coreAudioProcessTap
    case screenCaptureKit
}

public struct MeetingSTTWindowID: RawRepresentable, Hashable, Sendable, Comparable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct MeetingCapturePacket: Sendable, Equatable {
    public let chunk: AudioChunk
    public let captureStartSeconds: Double
    public let captureEndSeconds: Double

    public init(chunk: AudioChunk, captureStartSeconds: Double, captureEndSeconds: Double) {
        precondition(captureStartSeconds.isFinite && captureEndSeconds.isFinite)
        precondition(captureStartSeconds <= captureEndSeconds)
        precondition(captureEndSeconds >= captureStartSeconds)
        self.chunk = chunk
        self.captureStartSeconds = captureStartSeconds
        self.captureEndSeconds = captureEndSeconds
    }
}

public enum MeetingState: String, Codable, Sendable {
    case idle, preparing, recording, stopping, transcribing, completed, partial, failed, cancelled
}

public enum MeetingSourceState: Sendable, Equatable {
    case preparing
    case waitingForSignal
    case active
    case stopped
    case failed(EngineFailure)
}

/// What one lane actually did, as opposed to whether its stream ended without an error.
public enum MeetingLaneOutcome: String, Codable, Sendable, Equatable {
    /// The lane was never configured for this meeting.
    case off
    /// Frames arrived and at least one sample was non-zero.
    case captured
    /// No sample this lane produced was non-zero. A live microphone in a silent room carries
    /// its own noise floor, so an exact-zero run is artificial: a muted device, a Bluetooth
    /// link in a profile that carries no microphone, DRM-protected playback, or another
    /// process holding the device exclusively, for which macOS posts no notification.
    case empty
    /// The lane produced real audio and then failed before the meeting was stopped.
    case truncated
}

public struct MeetingTranscriptSegment: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let source: MeetingAudioSource
    public let startSeconds: Double
    public let endSeconds: Double
    public let text: String
    /// Stable identity of the voice this segment carries. `nil` means no speaker pass ran for it,
    /// a meeting recorded before this existed, a provider with no batch decoder, or a lane the
    /// pass could not read.
    public let speakerID: String?

    public init?(
        id: UUID = UUID(), source: MeetingAudioSource, startSeconds: Double, endSeconds: Double,
        text: String, speakerID: String? = nil
    ) {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard startSeconds.isFinite, endSeconds.isFinite, startSeconds >= 0,
            endSeconds >= startSeconds, !normalized.isEmpty
        else { return nil }
        self.id = id
        self.source = source
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = normalized
        self.speakerID = speakerID
    }
}

public struct MeetingSpeakerProfile: Sendable, Codable, Equatable {
    public let id: String
    public let name: String?
    public let embedding: [Float]

    /// The identity every microphone-lane segment carries. Never stored across meetings, because
    /// the owner's own voice needs no matching and the speaker store holds only other people's voices.
    public static let selfID = "self"

    public init(id: String, name: String? = nil, embedding: [Float]) {
        self.id = id
        self.name = name
        self.embedding = embedding
    }
}

/// One grid window of one lane, cut into speaker turns and decoded.
public struct MeetingLabelledWindow: Sendable, Equatable, Codable {
    public let source: MeetingAudioSource
    /// Grid window `[index·grid, (index+1)·grid)` on the meeting timeline.
    public let index: Int
    public let startSeconds: Double
    /// The grid edge, or the lane's last sample for the final, shorter window.
    public let endSeconds: Double
    /// Sorted, non-overlapping, inside the window, each with a speaker id. Empty when nobody spoke.
    public let segments: [MeetingTranscriptSegment]

    public init(
        source: MeetingAudioSource, index: Int, startSeconds: Double, endSeconds: Double,
        segments: [MeetingTranscriptSegment]
    ) {
        self.source = source
        self.index = index
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.segments = segments
    }
}

public struct MeetingEnhancementRequest: Sendable {
    public let archives: [MeetingAudioSource: URL]
    /// The FluidAudio models root the Nemotron diarizer is installed in.
    public let diarizerRootDirectory: URL
    /// The pyannote folder whose WeSpeaker model embeds voices; nil runs without voice matching.
    public let embedderModelsDirectory: URL?
    public let knownSpeakers: [MeetingSpeakerProfile]
    public let vocabulary: [String]

    public init(
        archives: [MeetingAudioSource: URL],
        diarizerRootDirectory: URL,
        embedderModelsDirectory: URL? = nil,
        knownSpeakers: [MeetingSpeakerProfile] = [],
        vocabulary: [String] = []
    ) {
        self.archives = archives
        self.diarizerRootDirectory = diarizerRootDirectory
        self.embedderModelsDirectory = embedderModelsDirectory
        self.knownSpeakers = knownSpeakers
        self.vocabulary = vocabulary
    }
}

public struct MeetingEnhancementResult: Sendable {
    public let segments: [MeetingTranscriptSegment]
    /// Every system-lane voice that got an embedding, under its final id. The caller decides what
    /// to remember.
    public let speakers: [MeetingSpeakerProfile]

    public init(segments: [MeetingTranscriptSegment], speakers: [MeetingSpeakerProfile] = []) {
        self.segments = segments
        self.speakers = speakers
    }
}

public enum MeetingEnhancementStage: String, Sendable { case diarizing, transcribing }

public struct MeetingStartRequest: Sendable, Equatable {
    public let systemAudioURL: URL
    public let microphoneAudioURL: URL?
    public let microphoneDevice: AudioDeviceSelection
    public let archivesAudio: Bool
    /// Stored voices the live labeller may recognize; profiles without an embedding never match.
    public let knownSpeakers: [MeetingSpeakerProfile]

    public init(
        systemAudioURL: URL,
        microphoneAudioURL: URL? = nil,
        microphoneDevice: AudioDeviceSelection = .systemDefault,
        archivesAudio: Bool = true,
        knownSpeakers: [MeetingSpeakerProfile] = []
    ) {
        self.systemAudioURL = systemAudioURL
        self.microphoneAudioURL = microphoneAudioURL
        self.microphoneDevice = microphoneDevice
        self.archivesAudio = archivesAudio
        self.knownSpeakers = knownSpeakers
    }
}

public struct MeetingReplayRequest: Sendable, Equatable {
    public let systemAudioURL: URL?
    public let microphoneAudioURL: URL?

    public init?(systemAudioURL: URL? = nil, microphoneAudioURL: URL? = nil) {
        guard systemAudioURL != nil || microphoneAudioURL != nil else { return nil }
        self.systemAudioURL = systemAudioURL
        self.microphoneAudioURL = microphoneAudioURL
    }
}

public struct MeetingResult: Sendable, Equatable {
    public let state: MeetingState
    public let durationSeconds: Double
    public let segments: [MeetingTranscriptSegment]
    public let sourceFailures: [MeetingAudioSource: EngineFailure]
    public let archiveContainsFrames: [MeetingAudioSource: Bool]
    public let laneOutcomes: [MeetingAudioSource: MeetingLaneOutcome]
    /// Every window the live labeller emitted, ordered by source then index, with remaps applied.
    public let labelledWindows: [MeetingLabelledWindow]
    /// Per labelled lane: true only when its labeller never stopped and its windows cover the
    /// lane's audio from 0 to its last sample.
    public let labellingComplete: [MeetingAudioSource: Bool]
    /// The system lane's voices with their embeddings over this meeting, under their final ids.
    public let speakers: [MeetingSpeakerProfile]

    public init(
        state: MeetingState, durationSeconds: Double, segments: [MeetingTranscriptSegment],
        sourceFailures: [MeetingAudioSource: EngineFailure] = [:],
        archiveContainsFrames: [MeetingAudioSource: Bool] = [:],
        laneOutcomes: [MeetingAudioSource: MeetingLaneOutcome] = [:], labelledWindows: [MeetingLabelledWindow] = [],
        labellingComplete: [MeetingAudioSource: Bool] = [:], speakers: [MeetingSpeakerProfile] = []
    ) {
        self.state = state
        self.durationSeconds = durationSeconds
        self.segments = segments.sorted {
            if $0.startSeconds != $1.startSeconds { return $0.startSeconds < $1.startSeconds }
            if $0.endSeconds != $1.endSeconds { return $0.endSeconds < $1.endSeconds }
            if $0.source.rawValue != $1.source.rawValue { return $0.source.rawValue < $1.source.rawValue }
            return $0.id.uuidString < $1.id.uuidString
        }
        self.sourceFailures = sourceFailures
        self.archiveContainsFrames = archiveContainsFrames
        self.laneOutcomes = laneOutcomes
        self.labelledWindows = labelledWindows
        self.labellingComplete = labellingComplete
        self.speakers = speakers
    }
}

public enum MeetingEvent: Sendable, Equatable {
    case stateChanged(MeetingState)
    case captureBackend(MeetingCaptureBackend)
    case sourceState(MeetingAudioSource, MeetingSourceState)
    case sourceLevel(MeetingAudioSource, dbFS: Float)
    case transcriptPreview(MeetingAudioSource, text: String)
    case transcriptSegment(MeetingTranscriptSegment)
    /// A lane's grid window, labelled by speaker; it replaces that window's raw segments.
    case windowLabelled(MeetingLabelledWindow)
    /// A system-lane voice matched a stored profile: `from` becomes `to` everywhere.
    case speakerRemapped(from: String, to: String, name: String?)
    /// Live labelling ended early for a lane. Non-fatal: capture, archive and raw text continue.
    case labellingStopped(source: MeetingAudioSource, EngineFailure)
    case failure(source: MeetingAudioSource?, EngineFailure)
    case finished(MeetingResult)
}
