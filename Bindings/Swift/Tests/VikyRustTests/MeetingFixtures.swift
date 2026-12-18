import Foundation
import Synchronization
import VikyEngineCore
import VikyRust

let meetingOrigin = 10.0
let systemArchive = URL(filePath: "/synthetic/system.caf")
let microphoneArchive = URL(filePath: "/synthetic/microphone.caf")

let systemPackets = [
    meetingPacket(at: 10, count: 16_000, value: 0.5),
    meetingPacket(at: 11 - 1.0 / 16_000, count: 1, value: -0.5),
    meetingPacket(at: 40, count: 16_000, value: 0.5),
]
let microphonePackets = [
    meetingPacket(at: 10, count: 8_000, value: 0.25),
    meetingPacket(at: 40, count: 8_000, value: 0.25),
]

func meetingPacket(at seconds: Double, count: Int, value: Float) -> MeetingCapturePacket {
    MeetingCapturePacket(
        chunk: AudioChunk(samples: Array(repeating: value, count: count), startSample: 0),
        captureStartSeconds: seconds, captureEndSeconds: seconds + Double(count) / 16_000)
}

func meetingFailure(_ code: String) -> EngineFailure {
    EngineFailure(module: .stt, kind: .recoverable, code: code, message: "synthetic meeting failure")
}

struct SegmentSummary: Equatable {
    let source: MeetingAudioSource
    let start: Double
    let end: Double
    let text: String

    init(_ source: MeetingAudioSource, _ start: Double, _ end: Double, _ text: String) {
        self.source = source
        self.start = start
        self.end = end
        self.text = text
    }

    init(_ segment: MeetingTranscriptSegment) {
        self.init(segment.source, segment.startSeconds, segment.endSeconds, segment.text)
    }
}

struct MeetingFixture {
    let system: ScriptedCapture
    let microphone: ScriptedCapture
    let systemSTT: ScriptedRecognizer
    let microphoneSTT: ScriptedRecognizer
    let archives: MemoryArchives
    let labelling: (any RustMeetingLabelling)?

    init(
        streaming: Bool,
        system: ScriptedCapture = ScriptedCapture(systemPackets),
        microphone: ScriptedCapture = ScriptedCapture(microphonePackets),
        systemSpeech: ScriptedRecognizer.Behavior = .answers,
        microphoneSpeech: ScriptedRecognizer.Behavior = .answers,
        archives: MemoryArchives = MemoryArchives(),
        labelling: (any RustMeetingLabelling)? = nil
    ) {
        self.system = system
        self.microphone = microphone
        self.systemSTT = ScriptedRecognizer("system", streaming: streaming, systemSpeech)
        self.microphoneSTT = ScriptedRecognizer("mic", streaming: streaming, microphoneSpeech)
        self.archives = archives
        self.labelling = labelling
    }

    func makeSession() throws -> RustMeetingSession {
        try RustMeetingSession(
            modules: RustMeetingModules(
                systemCapture: system,
                microphone: microphone,
                systemSTT: RustMeetingSTTLane(engine: systemSTT, windowSeconds: 30),
                microphoneSTT: RustMeetingSTTLane(engine: microphoneSTT, windowSeconds: 30),
                archives: archives,
                labelling: labelling),
            clock: { meetingOrigin })
    }

    static let start = MeetingStartRequest(systemAudioURL: systemArchive, microphoneAudioURL: microphoneArchive)
}

actor ScriptedCapture: RustMeetingSystemCapture, MeetingMicrophoneInput {
    private let packets: [MeetingCapturePacket]
    private let startFailure: EngineFailure?
    private var isHeld: Bool
    private var continuation: AsyncThrowingStream<MeetingCapturePacket, any Error>.Continuation?
    private(set) var starts = 0
    private(set) var stops = 0
    private var changes: [CheckedContinuation<Void, Never>] = []
    var isOpen: Bool { continuation != nil }

    init(_ packets: [MeetingCapturePacket], startFailure: EngineFailure? = nil, isHeld: Bool = false) {
        self.packets = packets
        self.startFailure = startFailure
        self.isHeld = isHeld
    }

    func start() async throws -> RustMeetingCapture {
        RustMeetingCapture(try await open().map { RustMeetingCaptureEvent.packet($0) })
    }

    func stop() {
        stops += 1
        continuation?.finish()
        continuation = nil
        announce()
    }

    func startMeetingCapture(
        device: AudioDeviceSelection
    ) async throws -> AsyncThrowingStream<MeetingCapturePacket, any Error> {
        try await open()
    }

    func stopMeetingCapture() { stop() }

    func release() {
        isHeld = false
        announce()
    }

    func waitForStarts(_ count: Int) async {
        while starts < count { await change() }
    }

    func waitForStops(_ count: Int) async {
        while stops < count { await change() }
    }

    private func open() async throws -> AsyncThrowingStream<MeetingCapturePacket, any Error> {
        starts += 1
        announce()
        while isHeld { await change() }
        if let startFailure { throw startFailure }
        let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, any Error>.makeStream()
        for packet in packets { continuation.yield(packet) }
        self.continuation = continuation
        return stream
    }

    private func change() async {
        await withCheckedContinuation { changes.append($0) }
    }

    private func announce() {
        let waiting = changes
        changes.removeAll()
        for waiter in waiting { waiter.resume() }
    }
}

final class ScriptedRecognizer: STTEngine {
    enum Behavior: Sendable {
        case answers
        case fails(EngineFailure)
        case hangs
    }

    let id: ModuleID
    let capabilities: STTCapabilities
    let began: AsyncStream<Void>
    let abandoned: AsyncStream<Void>
    private let name: String
    private let behavior: Behavior
    private let beganSignal: AsyncStream<Void>.Continuation
    private let abandonedSignal: AsyncStream<Void>.Continuation
    private let calls = Mutex(0)
    private let heard = Mutex<[Int: Int]>([:])

    init(_ name: String, streaming: Bool, _ behavior: Behavior) {
        self.id = ModuleID(rawValue: "scripted-\(name)")
        self.capabilities = STTCapabilities(streaming: streaming, wantsSampleRate: 16_000)
        self.name = name
        self.behavior = behavior
        (began, beganSignal) = AsyncStream<Void>.makeStream()
        (abandoned, abandonedSignal) = AsyncStream<Void>.makeStream()
    }

    var samplesPerWindow: [Int: Int] { heard.withLock { $0 } }

    func isAvailable() async -> Bool { true }

    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, any Error> {
        let window = calls.withLock { count in
            defer { count += 1 }
            return count
        }
        beganSignal.yield()
        return AsyncThrowingStream { continuation in
            switch behavior {
            case .hangs:
                continuation.onTermination = { [abandonedSignal] _ in abandonedSignal.yield() }
            case .fails(let failure):
                continuation.finish(throwing: failure)
            case .answers:
                let task = Task {
                    let count = await Self.sampleCount(of: audio)
                    self.heard.withLock { $0[window] = count }
                    continuation.yield(STTResult(text: "\(self.name) fixture \(window)", state: .final))
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    private static func sampleCount(of audio: STTAudioSource) async -> Int {
        switch audio {
        case .samples(let samples, _): return samples.count
        case .stream(let chunks, _):
            var count = 0
            for await chunk in chunks { count += chunk.count }
            return count
        }
    }
}

final class MemoryArchives: RustMeetingArchives {
    private let files: Mutex<[URL: [Float]]>
    private let readableSamples: [URL: Int]

    init(_ files: [URL: [Float]] = [:], readableSamples: [URL: Int] = [:]) {
        self.files = Mutex(files)
        self.readableSamples = readableSamples
    }

    static func recorded(readableSamples: [URL: Int] = [:]) -> MemoryArchives {
        MemoryArchives(
            [
                systemArchive: Array(repeating: 0.5, count: 496_000),
                microphoneArchive: Array(repeating: 0.25, count: 488_000),
            ], readableSamples: readableSamples)
    }

    func sampleCount(at url: URL) -> Int? { files.withLock { $0[url]?.count } }

    func makeWriter(systemURL: URL, microphoneURL: URL?) -> any RustMeetingArchiveWriter {
        MemoryArchiveWriter(archives: self, systemURL: systemURL, microphoneURL: microphoneURL)
    }

    func openReader(at url: URL) throws -> any RustMeetingArchiveReader {
        guard let samples = files.withLock({ $0[url] }) else { throw meetingFailure("archive-missing") }
        return MemoryArchiveReader(samples: samples, readableSamples: readableSamples[url] ?? samples.count)
    }

    fileprivate func save(_ samples: [Float], at url: URL) {
        files.withLock { $0[url] = samples }
    }
}

private actor MemoryArchiveWriter: RustMeetingArchiveWriter {
    private let archives: MemoryArchives
    private let urls: [MeetingAudioSource: URL]
    private var lanes: [MeetingAudioSource: [Float]] = [:]

    init(archives: MemoryArchives, systemURL: URL, microphoneURL: URL?) {
        self.archives = archives
        var urls = [MeetingAudioSource.system: systemURL]
        urls[.microphone] = microphoneURL
        self.urls = urls
    }

    func append(_ chunk: AudioChunk, source: MeetingAudioSource) throws {
        var lane = lanes[source] ?? []
        guard chunk.startSample >= lane.count else { throw meetingFailure("archive-out-of-order") }
        lane += Array(repeating: 0, count: Int(chunk.startSample) - lane.count) + chunk.samples
        lanes[source] = lane
    }

    func finish() -> RustMeetingArchiveSummary {
        for (source, samples) in lanes {
            if let url = urls[source] { archives.save(samples, at: url) }
        }
        return RustMeetingArchiveSummary(frameCounts: lanes.mapValues { Int64($0.count) })
    }
}

private struct MemoryArchiveReader: RustMeetingArchiveReader {
    let samples: [Float]
    let readableSamples: Int

    var totalSamples: Int64 { Int64(samples.count) }

    func samples(from startSample: Int64, count: Int) -> [Float] {
        let start = Int(startSample)
        let end = min(start + count, readableSamples)
        return end > start ? Array(samples[start..<end]) : []
    }
}

struct ScriptedLabelling: RustMeetingLabelling {
    let failure: EngineFailure?

    func load() async throws -> any RustMeetingLabeller {
        if let failure { throw failure }
        return ScriptedLabeller()
    }
}

private struct ScriptedLabeller: RustMeetingLabeller {
    func makeDiarizer(for source: MeetingAudioSource) -> any RustMeetingDiarizer { AlwaysSpeakingDiarizer() }
    func decodeTurn(_ samples: [Float]) -> String { "labelled turn" }
}

private struct AlwaysSpeakingDiarizer: RustMeetingDiarizer {
    let slotCount = 1
    let frameSeconds = 0.5
    let embedsVoices = false

    func append(_ samples: [Float]) -> [Float] { Array(repeating: 0.9, count: samples.count / 8_000) }
    func finish() -> [Float] { [] }
    func embedding(for samples: [Float]) throws -> [Float] { throw meetingFailure("no-embedder") }
}
