import Foundation
import VikyEngineCore

public struct RustMeetingModules: Sendable {
    public let systemCapture: any RustMeetingSystemCapture
    public let microphone: (any MeetingMicrophoneInput)?
    public let systemSTT: RustMeetingSTTLane
    public let microphoneSTT: RustMeetingSTTLane?
    public let archives: any RustMeetingArchives
    public let labelling: (any RustMeetingLabelling)?

    public init(
        systemCapture: any RustMeetingSystemCapture,
        microphone: (any MeetingMicrophoneInput)? = nil,
        systemSTT: RustMeetingSTTLane,
        microphoneSTT: RustMeetingSTTLane? = nil,
        archives: any RustMeetingArchives,
        labelling: (any RustMeetingLabelling)? = nil
    ) {
        self.systemCapture = systemCapture
        self.microphone = microphone
        self.systemSTT = systemSTT
        self.microphoneSTT = microphoneSTT
        self.archives = archives
        self.labelling = labelling
    }
}

public struct RustMeetingSTTLane: Sendable {
    public let engine: any STTEngine
    public let windowSeconds: Double

    public init(engine: any STTEngine, windowSeconds: Double) {
        self.engine = engine
        self.windowSeconds = windowSeconds
    }
}

public enum RustMeetingCaptureEvent: Sendable, Equatable {
    case backend(MeetingCaptureBackend)
    case packet(MeetingCapturePacket)
}

public struct RustMeetingCapture: Sendable {
    let forward: @Sendable (_ receive: @Sendable (RustMeetingCaptureEvent) async -> Bool) async throws -> Void

    public init<Events: AsyncSequence & Sendable>(_ events: Events) where Events.Element == RustMeetingCaptureEvent {
        forward = { receive in
            for try await event in events {
                guard await receive(event) else { return }
            }
        }
    }
}

public protocol RustMeetingSystemCapture: Sendable {
    func start() async throws -> RustMeetingCapture
    func stop() async
}

public struct RustMeetingArchiveSummary: Sendable, Equatable {
    public let frameCounts: [MeetingAudioSource: Int64]
    public let failures: [MeetingAudioSource: EngineFailure]

    public init(
        frameCounts: [MeetingAudioSource: Int64] = [:], failures: [MeetingAudioSource: EngineFailure] = [:]
    ) {
        self.frameCounts = frameCounts
        self.failures = failures
    }
}

public protocol RustMeetingArchives: Sendable {
    func makeWriter(systemURL: URL, microphoneURL: URL?) -> any RustMeetingArchiveWriter
    func openReader(at url: URL) throws -> any RustMeetingArchiveReader
}

public protocol RustMeetingArchiveWriter: Sendable {
    func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws
    func finish() async -> RustMeetingArchiveSummary
}

public protocol RustMeetingArchiveReader: Sendable {
    var totalSamples: Int64 { get async }
    func samples(from startSample: Int64, count: Int) async throws -> [Float]
}

public protocol RustMeetingLabelling: Sendable {
    func load() async throws -> any RustMeetingLabeller
}

public protocol RustMeetingLabeller: Sendable {
    func makeDiarizer(for source: MeetingAudioSource) async throws -> any RustMeetingDiarizer
    func decodeTurn(_ samples: [Float]) async throws -> String
}

public protocol RustMeetingDiarizer: Sendable {
    var slotCount: Int { get }
    var frameSeconds: Double { get }
    var embedsVoices: Bool { get }
    func append(_ samples: [Float]) async throws -> [Float]
    func finish() async throws -> [Float]
    func embedding(for samples: [Float]) async throws -> [Float]
}
