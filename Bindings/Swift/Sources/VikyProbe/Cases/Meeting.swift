import Foundation
import Synchronization
import VikyEngineAppleMeeting
import VikyEngineCore
import VikyRust
import VikyRustAppleMeeting

private let origin = 10.0
private let sampleRate = 16_000.0
private let savedLayout: [MeetingSpan] = [
    MeetingSpan(.microphone, 0, 30, window: 0),
    MeetingSpan(.system, 0, 30, window: 0),
    MeetingSpan(.microphone, 30, 30.5, window: 1),
    MeetingSpan(.system, 30, 31, window: 1),
]

@Sendable func runMeeting() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "viky-probe-meeting-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let start = MeetingStartRequest(
        systemAudioURL: root.appending(path: "system.caf"),
        microphoneAudioURL: root.appending(path: "microphone.caf"))

    try await checkLiveMeeting(start)
    guard
        let saved = MeetingReplayRequest(
            systemAudioURL: start.systemAudioURL, microphoneAudioURL: start.microphoneAudioURL)
    else { throw ProbeFailure(description: "cannot form the replay request") }
    let replayed = try await checkReplay(saved)
    try checkProjection(replayed)
    try await checkLostArchive(saved, root: root)
    try await checkCancelledStart(start)
}

private func checkLiveMeeting(_ request: MeetingStartRequest) async throws {
    let session = try RustMeetingSession(modules: makeModules(streaming: true), clock: { origin })
    let events = await session.events()
    try await session.start(request)
    let result = await session.stop()
    try expect(result.state == .completed, "the live meeting ended \(result.state): \(result.sourceFailures)")
    try expect(result.durationSeconds == 31, "the live meeting lasted \(result.durationSeconds) s, expected 31")
    try expect(
        result.segments.map { MeetingSpan($0) } == [
            MeetingSpan(.microphone, 0, 0.5, window: 0),
            MeetingSpan(.system, 0, 16_001 / sampleRate, window: 0),
            MeetingSpan(.microphone, 30, 30.5, window: 1),
            MeetingSpan(.system, 30, 31, window: 1),
        ], "the live meeting produced \(result.segments.map { MeetingSpan($0) })")

    var trace: [String] = []
    for await event in events {
        if case .stateChanged(let state) = event { trace.append(state.rawValue) }
        if case .finished = event { break }
    }
    let expected = ["preparing", "recording", "stopping", "transcribing", "completed"]
    try expect(trace == expected, "the live meeting moved through \(trace), expected \(expected)")
    let system = try await archiveLength(request.systemAudioURL)
    let microphone = try await archiveLength(request.microphoneAudioURL)
    try expect(
        system == 496_000 && microphone == 488_000,
        "the archives hold system=\(system) microphone=\(microphone) samples, expected 496000 and 488000")
    print(
        "scenario=meeting case=live states=\(trace.joined(separator: ">")) system_samples=\(system) "
            + "microphone_samples=\(microphone) segments=\(result.segments.count)")
}

private func checkReplay(_ request: MeetingReplayRequest) async throws -> MeetingResult {
    let result = try await RustMeetingSession(modules: makeModules(streaming: false)).replay(request)
    try expect(result.state == .completed, "the replay ended \(result.state): \(result.sourceFailures)")
    try expect(result.durationSeconds == 31, "the replay lasted \(result.durationSeconds) s, expected 31")
    let layout = result.segments.map { MeetingSpan($0) }
    try expect(layout == savedLayout, "the replay produced \(layout)")

    let reference = try await MeetingSession(modules: makeAppleModules(streaming: false)).replay(request)
    let referenceLayout = reference.segments.map { MeetingSpan($0) }
    try expect(referenceLayout == layout, "the Swift session replayed \(referenceLayout), Rust replayed \(layout)")
    print(
        "scenario=meeting case=replay segments=\(layout.count) matches_swift=true "
            + "ids=\(identifiers(result.segments))")
    return result
}

private func checkProjection(_ result: MeetingResult) throws {
    let raw = result.segments
    guard
        let labelled = MeetingTranscriptSegment(
            id: raw[2].id, source: .microphone, startSeconds: 30, endSeconds: 30.5, text: raw[2].text,
            speakerID: MeetingSpeakerProfile.selfID)
    else { throw ProbeFailure(description: "cannot form the labelled microphone segment") }
    let windows = [
        MeetingLabelledWindow(source: .system, index: 0, startSeconds: 0, endSeconds: 30, segments: []),
        MeetingLabelledWindow(source: .microphone, index: 1, startSeconds: 30, endSeconds: 30.5, segments: [labelled]),
    ]
    let transcript = try RustMeetingTranscript()
    for segment in raw { try transcript.add(raw: segment) }
    var live: [MeetingTranscriptSegment] = []
    for window in windows { live = try transcript.add(window: window) }
    try expect(live == [raw[0], labelled, raw[3]], "the live projection was \(live.map { MeetingSpan($0) })")
    let saved = try MeetingResult(
        state: result.state, durationSeconds: result.durationSeconds, segments: raw, labelledWindows: windows
    ).mergingLabelledWindows()
    try expect(saved.segments == live, "the saved projection differs from the live one")
    print("scenario=meeting case=projection raw=\(raw.count) merged=\(live.count) ids=\(identifiers(live))")
}

private func checkLostArchive(_ request: MeetingReplayRequest, root: URL) async throws {
    guard
        let damaged = MeetingReplayRequest(
            systemAudioURL: root.appending(path: "missing.caf"), microphoneAudioURL: request.microphoneAudioURL)
    else { throw ProbeFailure(description: "cannot form the damaged replay request") }
    let result = try await RustMeetingSession(modules: makeModules(streaming: false)).replay(damaged)
    let codes = result.sourceFailures.mapValues(\.code)
    try expect(result.state == .partial, "a replay missing one archive ended \(result.state)")
    try expect(codes == [.system: "meeting-deferred-failed"], "a replay missing one archive reported \(codes)")
    let layout = result.segments.map { MeetingSpan($0) }
    try expect(
        layout == savedLayout.filter { $0.source == .microphone }, "a replay missing one archive produced \(layout)")
    print("scenario=meeting case=lost-archive state=partial surviving=\(layout.count) failure=meeting-deferred-failed")
}

private func checkCancelledStart(_ request: MeetingStartRequest) async throws {
    let system = FixtureSystemInput(packets: [], isHeld: true)
    let session = try RustMeetingSession(modules: makeModules(streaming: true, system: system))
    let start = Task { try await session.start(request) }
    await system.waitForStart()
    let cancelling = Task { await session.cancel() }
    do {
        try await start.value
        throw ProbeFailure(description: "a cancelled start reported success")
    } catch let failure as EngineFailure {
        try expect(failure.code == "meeting-start-cancelled", "a cancelled start failed with \(failure.code)")
    }
    await system.release()
    let result = await cancelling.value
    try expect(result.state == .cancelled, "a cancelled start settled as \(result.state)")
    let isOpen = await system.isOpen
    try expect(!isOpen, "a cancelled start settled with its system capture open")
    print("scenario=meeting case=cancelled-start state=cancelled late_capture=closed")
}

private func makeModules(
    streaming: Bool, system: FixtureSystemInput = FixtureSystemInput(packets: systemPackets)
) -> RustMeetingModules {
    RustMeetingModules(apple: makeAppleModules(streaming: streaming, system: system))
}

private func makeAppleModules(
    streaming: Bool, system: FixtureSystemInput = FixtureSystemInput(packets: systemPackets)
) -> MeetingSession.Modules {
    MeetingSession.Modules(
        system: system,
        microphone: FixtureMicrophone(),
        systemSTT: MeetingSTTLane(engine: FixtureRecognizer(.system, streaming: streaming), windowSeconds: 30),
        microphoneSTT: MeetingSTTLane(
            engine: FixtureRecognizer(.microphone, streaming: streaming), windowSeconds: 30))
}

private func archiveLength(_ url: URL?) async throws -> Int64 {
    guard let url else { throw ProbeFailure(description: "the meeting has no archive to measure") }
    return try await MeetingAudioFileReader(url: url).totalSamples
}

private func identifiers(_ segments: [MeetingTranscriptSegment]) -> String {
    segments.map(\.id.uuidString).joined(separator: ",")
}

private struct MeetingSpan: Equatable {
    let source: MeetingAudioSource
    let start: Double
    let end: Double
    let text: String

    init(_ source: MeetingAudioSource, _ start: Double, _ end: Double, window: Int) {
        self.source = source
        self.start = start
        self.end = end
        self.text = fixtureText(source, window: window)
    }

    init(_ segment: MeetingTranscriptSegment) {
        source = segment.source
        start = segment.startSeconds
        end = segment.endSeconds
        text = segment.text
    }
}

private func fixtureText(_ source: MeetingAudioSource, window: Int) -> String {
    "\(source.rawValue) fixture \(window)"
}

private let systemPackets = [
    packet(at: origin, count: 16_000, value: 0.5),
    packet(at: origin + 1 - 1 / sampleRate, count: 1, value: -0.5),
    packet(at: origin + 30, count: 16_000, value: 0.5),
]

private let microphonePackets = [
    packet(at: origin, count: 8_000, value: 0.25),
    packet(at: origin + 30, count: 8_000, value: 0.25),
]

private func packet(at seconds: Double, count: Int, value: Float) -> MeetingCapturePacket {
    MeetingCapturePacket(
        chunk: AudioChunk(samples: Array(repeating: value, count: count), startSample: 0),
        captureStartSeconds: seconds, captureEndSeconds: seconds + Double(count) / sampleRate)
}

private actor FixtureSystemInput: SystemAudioInput {
    private let packets: [MeetingCapturePacket]
    private var isHeld: Bool
    private var starts = 0
    private var continuation: AsyncThrowingStream<SystemAudioEvent, any Error>.Continuation?
    private var changes: [CheckedContinuation<Void, Never>] = []
    var isOpen: Bool { continuation != nil }

    init(packets: [MeetingCapturePacket], isHeld: Bool = false) {
        self.packets = packets
        self.isHeld = isHeld
    }

    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, any Error> {
        starts += 1
        announce()
        while isHeld { await change() }
        let (stream, continuation) = AsyncThrowingStream<SystemAudioEvent, any Error>.makeStream()
        continuation.yield(.backend(.coreAudioProcessTap))
        for packet in packets { continuation.yield(.packet(packet)) }
        self.continuation = continuation
        return stream
    }

    func stop() {
        continuation?.finish()
        continuation = nil
    }

    func release() {
        isHeld = false
        announce()
    }

    func waitForStart() async {
        while starts == 0 { await change() }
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

private actor FixtureMicrophone: MeetingMicrophoneInput {
    private var continuation: AsyncThrowingStream<MeetingCapturePacket, any Error>.Continuation?

    func startMeetingCapture(
        device: AudioDeviceSelection
    ) async throws -> AsyncThrowingStream<MeetingCapturePacket, any Error> {
        let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, any Error>.makeStream()
        for packet in microphonePackets { continuation.yield(packet) }
        self.continuation = continuation
        return stream
    }

    func stopMeetingCapture() {
        continuation?.finish()
        continuation = nil
    }
}

private final class FixtureRecognizer: STTEngine {
    let id: ModuleID
    let capabilities: STTCapabilities
    private let source: MeetingAudioSource
    private let windows = Mutex(0)

    init(_ source: MeetingAudioSource, streaming: Bool) {
        self.id = ModuleID(rawValue: "probe-\(source.rawValue)")
        self.capabilities = STTCapabilities(streaming: streaming, wantsSampleRate: sampleRate)
        self.source = source
    }

    func isAvailable() async -> Bool { true }

    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, any Error> {
        let window = windows.withLock { next in
            defer { next += 1 }
            return next
        }
        let text = fixtureText(source, window: window)
        return AsyncThrowingStream { continuation in
            let task = Task {
                if case .stream(let chunks, _) = audio {
                    for await _ in chunks {}
                }
                continuation.yield(STTResult(text: text, state: .final))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
