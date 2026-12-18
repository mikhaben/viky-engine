import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite(.timeLimit(.minutes(1)))
struct MeetingRecordingSafetyTests {
    @Test("losing one capture lane keeps the recording running on the other lane", arguments: [true, false])
    func recordingOutlivesOneLostLane(deferred: Bool) async throws {
        let recording = try await Recording(deferred: deferred)
        defer { recording.removeFiles() }
        try await recording.start()
        await recording.system.push(packet(start: 10, seconds: 1))
        await recording.microphone.push(packet(start: 10, seconds: 1))
        await recording.microphone.fail()
        _ = await recording.events(through: isFailure(of: .microphone))
        for second in 11..<20 { await recording.system.push(packet(start: Double(second), seconds: 1)) }
        let result = await recording.session.stop()

        #expect(result.state == .partial)
        #expect(result.sourceFailures.keys.sorted { $0.rawValue < $1.rawValue } == [.microphone])
        #expect(result.laneOutcomes[.system] == .captured)
        #expect(result.laneOutcomes[.microphone] == .truncated)
        #expect(result.segments.filter { $0.source == .system }.map(\.endSeconds) == [10])
        #expect(result.segments.filter { $0.source == .microphone }.map(\.endSeconds) == [1])
    }

    @Test("a recording settles by itself once every lane is lost", arguments: [true, false])
    func recordingStopsWhenNoLaneIsLeft(deferred: Bool) async throws {
        let recording = try await Recording(deferred: deferred)
        defer { recording.removeFiles() }
        try await recording.start()
        await recording.system.push(packet(start: 10, seconds: 1))
        await recording.microphone.push(packet(start: 10, seconds: 1))
        await recording.microphone.fail()
        await recording.system.fail()
        let result = try #require(await recording.finished())
        #expect(result.state == .partial)
        #expect(Set(result.sourceFailures.keys) == [.system, .microphone])
        #expect(result.segments.count == 2)
    }

    @Test("system audio lost while the microphone opens leaves the microphone recording", arguments: [true, false])
    func microphoneStillOpeningKeepsTheRecordingAlive(deferred: Bool) async throws {
        let recording = try await Recording(deferred: deferred, holdsMicrophone: true)
        defer { recording.removeFiles() }
        let starting = Task { try await recording.start() }
        await recording.loseSystemWhileMicrophoneOpens()
        await recording.microphone.resolveOpening(opens: true)
        try await starting.value
        await recording.microphone.push(packet(start: 11, seconds: 2))
        let result = await recording.session.stop()
        let events = await recording.events(through: isFinished)

        #expect(events.contains { if case .stateChanged(.recording) = $0 { true } else { false } })
        #expect(result.state == .partial)
        #expect(Set(result.sourceFailures.keys) == [.system])
        #expect(result.laneOutcomes == [.system: .truncated, .microphone: .captured])
        #expect(result.segments.filter { $0.source == .microphone }.map(\.endSeconds) == [3])
    }

    @Test("a recording with no source left after setup settles without reporting recording", arguments: [true, false])
    func microphoneFailingToOpenAfterSystemLossSettles(deferred: Bool) async throws {
        let recording = try await Recording(deferred: deferred, holdsMicrophone: true)
        defer { recording.removeFiles() }
        let starting = Task { try await recording.start() }
        await recording.loseSystemWhileMicrophoneOpens()
        await recording.microphone.resolveOpening(opens: false)
        try await starting.value
        let events = await recording.events(through: isFinished)
        let result = await recording.session.stop()

        #expect(events.last.map(isFinished) == true)
        #expect(events.contains { if case .stateChanged(.recording) = $0 { true } else { false } } == false)
        #expect(result.state == .partial)
        #expect(Set(result.sourceFailures.keys) == [.system, .microphone])
        #expect(result.segments.map(\.source) == [.system])
    }

    @Test(
        "a stop or cancel while the microphone opens after system loss closes the microphone",
        arguments: [true, false], [true, false])
    func interruptionAfterSystemLossClosesTheOpeningMicrophone(deferred: Bool, cancels: Bool) async throws {
        let recording = try await Recording(deferred: deferred, holdsMicrophone: true)
        defer { recording.removeFiles() }
        let starting = Task { try await recording.start() }
        await recording.loseSystemWhileMicrophoneOpens()
        let interruption = Task { cancels ? await recording.session.cancel() : await recording.session.stop() }
        while await recording.microphone.stops == 0 { await Task.yield() }
        await recording.microphone.resolveOpening(opens: true)
        let result = await interruption.value
        await #expect(throws: EngineFailure.self) { try await starting.value }
        let finished = await recording.remainingEvents().filter(isFinished)

        #expect(result.state == (cancels ? .cancelled : .partial))
        #expect(finished.count == 1)
        #expect(await recording.microphone.isOpen == false)
    }

    @Test("an archive write failure leaves a live recording running")
    func liveRecordingOutlivesAnArchiveFailure() async throws {
        let archive = RefusingArchive()
        let recording = try await Recording(deferred: false, archive: archive)
        defer { recording.removeFiles() }
        try await recording.start()
        await recording.system.push(packet(start: 10, seconds: 1))
        _ = await recording.events(through: isFailure(of: .system))
        for _ in 0..<100 { await Task.yield() }
        await recording.microphone.push(packet(start: 11, seconds: 1))
        let result = await recording.session.stop()
        #expect(result.state == .partial)
        #expect(await archive.attempts == [.system, .microphone])
    }

    @Test("a lane with a rejected packet time stays failed while the other lane records")
    func deferredLaneWithARejectedTimeNeverLooksHealthyAgain() async throws {
        let recording = try await Recording(deferred: true)
        defer { recording.removeFiles() }
        let states = await recording.microphoneStates()
        try await recording.start()
        await recording.microphone.push(packet(start: 10, seconds: 1))
        for _ in 0..<3 { await recording.microphone.push(packet(start: 10.5, seconds: 1)) }
        await recording.microphone.push(packet(start: 12, seconds: 1))
        await recording.system.push(packet(start: 10, seconds: 5))
        let result = await recording.session.stop()
        let observed = await states.value

        #expect(observed.states.map(\.isFailed) == [false, false, true])
        #expect(observed.failures == 1)
        #expect(result.state == .partial)
        #expect(result.laneOutcomes == [.system: .captured, .microphone: .truncated])
        #expect(result.segments.filter { $0.source == .system }.map(\.endSeconds) == [5])
        #expect(result.segments.filter { $0.source == .microphone }.map(\.endSeconds) == [3])
    }

    @Test("an After-Stop recording settles when every lane delivers rejected packet times")
    func deferredRecordingStopsWhenEveryLaneHasRejectedTimes() async throws {
        let recording = try await Recording(deferred: true)
        defer { recording.removeFiles() }
        try await recording.start()
        for _ in 0..<2 {
            await recording.system.push(packet(start: 5, seconds: 1))
            await recording.microphone.push(packet(start: 5, seconds: 1))
        }
        let result = try #require(await recording.finished())
        #expect(result.state == .partial)
        #expect(Set(result.sourceFailures.keys) == [.system, .microphone])
        #expect(result.segments.isEmpty)
    }

    @Test("a second recording on one session starts its own timeline and transcript", arguments: [true, false])
    func reusedSessionRecordsTheSecondMeetingFromZero(deferred: Bool) async throws {
        let recording = try await Recording(deferred: deferred)
        defer { recording.removeFiles() }
        for origin in [10.0, 500.0] {
            recording.clock.set(origin)
            try await recording.start()
            await recording.system.push(packet(start: origin, seconds: 1))
            await recording.microphone.push(packet(start: origin, seconds: 1))
            recording.clock.set(origin + 1)
            let result = await recording.session.stop()
            #expect(result.state == .completed)
            #expect(result.durationSeconds == 1)
            #expect(result.segments.map { [$0.startSeconds, $0.endSeconds] } == [[0, 1], [0, 1]])
            let archived = try MeetingAudioFileReader(url: recording.systemURL)
            #expect(await archived.totalSamples == 16_000)
        }
    }
}

private func packet(start: Double, seconds: Double) -> MeetingCapturePacket {
    MeetingCapturePacket(
        chunk: AudioChunk(samples: Array(repeating: 0.25, count: Int(seconds * 16_000)), startSample: 0),
        captureStartSeconds: start, captureEndSeconds: start + seconds)
}

private func isFinished(_ event: MeetingEvent) -> Bool {
    if case .finished = event { true } else { false }
}

private func isFailure(of source: MeetingAudioSource) -> (MeetingEvent) -> Bool {
    { if case .failure(source, _) = $0 { true } else { false } }
}

private final class Recording: Sendable {
    let system = PushedSystem()
    let microphone: PushedMicrophone
    let clock = SettableClock()
    let session: MeetingSession
    let systemURL: URL
    private let root: URL
    private let events: AsyncStream<MeetingEvent>

    init(deferred: Bool, holdsMicrophone: Bool = false, archive: (any MeetingAudioArchiving)? = nil) async throws {
        microphone = PushedMicrophone(holdsOpening: holdsMicrophone)
        root = FileManager.default.temporaryDirectory.appending(path: "recording-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        systemURL = root.appending(path: "system.caf")
        let lane = MeetingSTTLane(engine: OneFinalSTT(streaming: !deferred), windowSeconds: 30)
        session = MeetingSession(
            modules: .init(system: system, microphone: microphone, systemSTT: lane, microphoneSTT: lane),
            archiveFactory: {
                archive ?? MeetingAudioArchive(systemURL: $0.systemAudioURL, microphoneURL: $0.microphoneAudioURL)
            },
            clock: { [clock] in clock.seconds })
        events = await session.events()
    }

    func start() async throws {
        try await session.start(
            .init(systemAudioURL: systemURL, microphoneAudioURL: root.appending(path: "microphone.caf")))
    }

    func events(through isLast: (MeetingEvent) -> Bool) async -> [MeetingEvent] {
        var seen: [MeetingEvent] = []
        for await event in events {
            seen.append(event)
            if isLast(event) || isFinished(event) { break }
        }
        return seen
    }

    func remainingEvents() async -> [MeetingEvent] {
        _ = await session.events()
        var seen: [MeetingEvent] = []
        for await event in events { seen.append(event) }
        return seen
    }

    func loseSystemWhileMicrophoneOpens() async {
        while await !microphone.isOpening { await Task.yield() }
        await system.push(packet(start: 10, seconds: 1))
        await system.fail()
        _ = await events(through: isFailure(of: .system))
        for _ in 0..<100 { await Task.yield() }
    }

    func microphoneStates() async -> Task<(states: [MeetingSourceState], failures: Int), Never> {
        Task { [events] in
            var states: [MeetingSourceState] = []
            var failures = 0
            for await event in events {
                switch event {
                case .sourceState(.microphone, let state): states.append(state)
                case .failure(.microphone, _): failures += 1
                case .finished: return (states, failures)
                default: break
                }
            }
            return (states, failures)
        }
    }

    func finished() async -> MeetingResult? {
        for await event in events {
            if case .finished(let result) = event { return result }
        }
        return nil
    }

    func removeFiles() { try? FileManager.default.removeItem(at: root) }
}

extension MeetingSourceState {
    fileprivate var isFailed: Bool {
        if case .failed = self { true } else { false }
    }
}

private final class SettableClock: Sendable {
    private let value = Mutex(10.0)
    var seconds: Double { value.withLock { $0 } }
    func set(_ seconds: Double) { value.withLock { $0 = seconds } }
}

private let captureLost = EngineFailure(
    module: .audioInput, kind: .recoverable, code: "capture-lost", message: "capture device went away")

private actor PushedSystem: SystemAudioInput {
    private var continuation: AsyncThrowingStream<SystemAudioEvent, Error>.Continuation?
    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let pair = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func push(_ packet: MeetingCapturePacket) { continuation?.yield(.packet(packet)) }
    func fail() { continuation?.finish(throwing: captureLost) }
    func stop() async { continuation?.finish() }
}

private actor PushedMicrophone: MeetingMicrophoneInput {
    private let holdsOpening: Bool
    private var continuation: AsyncThrowingStream<MeetingCapturePacket, Error>.Continuation?
    private var opening: CheckedContinuation<Bool, Never>?
    var isOpening: Bool { opening != nil }
    private(set) var isOpen = false
    private(set) var stops = 0

    init(holdsOpening: Bool) { self.holdsOpening = holdsOpening }

    func startMeetingCapture(device: AudioDeviceSelection) async throws -> AsyncThrowingStream<
        MeetingCapturePacket, Error
    > {
        if holdsOpening, await !withCheckedContinuation({ opening = $0 }) { throw captureLost }
        let pair = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
        continuation = pair.continuation
        isOpen = true
        return pair.stream
    }
    func resolveOpening(opens: Bool) {
        opening?.resume(returning: opens)
        opening = nil
    }
    func push(_ packet: MeetingCapturePacket) { continuation?.yield(packet) }
    func fail() { continuation?.finish(throwing: captureLost) }
    func stopMeetingCapture() async {
        stops += 1
        isOpen = false
        continuation?.finish()
    }
}

private actor RefusingArchive: MeetingAudioArchiving {
    private(set) var attempts: [MeetingAudioSource] = []
    func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws {
        attempts.append(source)
        throw EngineFailure(
            module: .audioInput, kind: .recoverable, code: "archive-refused", message: "archive write refused")
    }
    func finish() async -> MeetingArchiveSummary { MeetingArchiveSummary() }
}

private struct OneFinalSTT: STTEngine {
    let id = ModuleID(rawValue: "one-final")
    let capabilities: STTCapabilities
    init(streaming: Bool) { capabilities = STTCapabilities(streaming: streaming, wantsSampleRate: 16_000) }
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { continuation in
            Task {
                var heard = true
                if case .stream(let chunks, _) = audio {
                    heard = false
                    for await _ in chunks { heard = true }
                }
                continuation.yield(STTResult(text: heard ? "spoken words here" : "", state: .final))
                continuation.finish()
            }
        }
    }
}
