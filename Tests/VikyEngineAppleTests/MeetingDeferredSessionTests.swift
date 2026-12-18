import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite(.timeLimit(.minutes(1)))
struct MeetingDeferredSessionTests {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "deferred-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func twoSourcesUseSamplesOnlyAfterStopWithExactGridTailAndTimelinePadding() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = DeferredSystemInput()
        let mic = DeferredMicrophoneInput()
        let time = Mutex(10.0)
        let first = DeferredBatchSTT(name: "system", prepared: { time.withLock { $0 += 100 } })
        let second = DeferredBatchSTT(name: "microphone")
        let session = MeetingSession(
            modules: .init(
                system: system, microphone: mic,
                systemSTT: .init(engine: first, windowSeconds: 30),
                microphoneSTT: .init(engine: second, windowSeconds: 30)),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL, microphoneURL: $0.microphoneAudioURL) },
            clock: { time.withLock { $0 } })
        try await session.start(
            .init(
                systemAudioURL: root.appending(path: "system.caf"),
                microphoneAudioURL: root.appending(path: "microphone.caf")))
        await system.push(packet(start: 10, count: 16_000))
        await system.push(packet(start: 40, count: 16_000))
        await mic.push(packet(start: 12, count: 8_000))
        #expect(first.prepares == 0 && first.sizes.isEmpty)
        #expect(second.prepares == 0 && second.sizes.isEmpty)
        time.withLock { $0 = 41 }
        let result = await session.stop()
        #expect(result.state == .completed)
        #expect(result.durationSeconds == 31)
        #expect(first.prepares == 1 && first.sizes == [480_000, 16_000])
        #expect(second.prepares == 1 && second.sizes == [40_000])
        #expect(second.firstSamples == [0])
        #expect(
            result.segments.filter { $0.source == .system }.map { [$0.startSeconds, $0.endSeconds] } == [
                [0, 30], [30, 31],
            ])
        #expect(
            result.segments.filter { $0.source == .microphone }.map { [$0.startSeconds, $0.endSeconds] } == [[0, 2.5]])
        #expect(result.labellingComplete.isEmpty)
        let systemStopped = await system.stopped
        let micStopped = await mic.stopped
        #expect(systemStopped && micStopped)
        let replay = MeetingSession(
            modules: .init(
                system: DeferredSystemInput(), microphone: DeferredMicrophoneInput(),
                systemSTT: .init(engine: DeferredBatchSTT(name: "replay"), windowSeconds: 30),
                microphoneSTT: .init(engine: DeferredBatchSTT(name: "mic replay"), windowSeconds: 30)))
        let replayed = try await replay.replay(
            try #require(
                MeetingReplayRequest(
                    systemAudioURL: root.appending(path: "system.caf"),
                    microphoneAudioURL: root.appending(path: "microphone.caf"))))
        #expect(replayed.state == .completed)
        #expect(replayed.durationSeconds == 31)
        #expect(replayed.segments.map { $0.endSeconds } == result.segments.map { $0.endSeconds })
    }

    @Test func archiveDisabledStartCannotPrepareOrOpenCapture() async throws {
        let input = DeferredSystemInput()
        let stt = DeferredBatchSTT(name: "batch")
        let session = MeetingSession(modules: .init(system: input, systemSTT: .init(engine: stt, windowSeconds: 30)))
        do {
            try await session.start(
                .init(
                    systemAudioURL: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                    archivesAudio: false))
            Issue.record("Deferred recording started without recovery audio")
        } catch { #expect((error as? EngineFailure)?.code == "meeting-deferred-requires-archive") }
        #expect(await input.starts == 0)
        #expect(stt.prepares == 0 && stt.sizes.isEmpty)
    }

    @Test(arguments: [1, 2])
    func archiveWriteFailureForcesOnePartialSettlementAndKeepsAnyPrefix(failOn: Int) async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = DeferredSystemInput()
        let stt = DeferredBatchSTT(name: "prefix")
        let archive = DeferredFaultArchive(url: root.appending(path: "system.caf"), failOn: failOn)
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: .init(engine: stt, windowSeconds: 30)),
            archiveFactory: { _ in archive }, clock: { 10 })
        let stream = await session.events()
        let terminal = Task { () -> MeetingResult? in
            for await event in stream { if case .finished(let result) = event { return result } }
            return nil
        }
        try await session.start(.init(systemAudioURL: root.appending(path: "system.caf")))
        await input.push(packet(start: 10, count: 16_000))
        if failOn == 2 { await input.push(packet(start: 11, count: 16_000)) }
        let result = try #require(await terminal.value)
        #expect(result.state == .partial)
        #expect(await input.stopped)
        let error = try #require(result.sourceFailures[.system])
        #expect((error.message + (error.underlying ?? "")).contains("archive-injected"))
        #expect(result.segments.isEmpty == (failOn == 1))
        #expect(await session.stop() == result)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "system.caf").path) == (failOn == 2))
    }

    @Test func criticalDiskStopKeepsPartialCauseAfterSuccessfulPrefixDecode() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = DeferredSystemInput()
        let stt = DeferredBatchSTT(name: "prefix")
        let session = MeetingSession(modules: .init(system: input, systemSTT: .init(engine: stt, windowSeconds: 30)))
        try await session.start(.init(systemAudioURL: root.appending(path: "system.caf")))
        await input.push(packet(start: ProcessInfo.processInfo.systemUptime, count: 16_000))
        await session.stopArchiving()
        let result = await session.stop()
        #expect(result.state == .partial)
        #expect(result.sourceFailures[.system]?.code == "meeting-deferred-archive-stopped")
        #expect(!result.segments.isEmpty)
        #expect(stt.prepares == 1)
    }

    @Test func aWindowWithoutFinalIsNeverEmptySuccess() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = DeferredSystemInput()
        let session = MeetingSession(
            modules: .init(
                system: input,
                systemSTT: .init(engine: DeferredBatchSTT(name: "missing", final: false), windowSeconds: 30)),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL) }, clock: { 10 })
        try await session.start(.init(systemAudioURL: root.appending(path: "system.caf")))
        await input.push(packet(start: 10, count: 16_000))
        let result = await session.stop()
        #expect(result.state == .partial)
        #expect(result.sourceFailures[.system]?.code == "meeting-deferred-no-final")
        #expect(result.segments.isEmpty)
    }

    @Test func cancelDuringDeferredPreparationSettlesStopOnceWithoutWaitingForLateNativeWork() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = DeferredPrepareGate()
        let input = DeferredSystemInput()
        let session = MeetingSession(
            modules: .init(
                system: input, systemSTT: .init(engine: HeldDeferredPreparation(gate: gate), windowSeconds: 30)),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL) }, clock: { 10 })
        let stream = await session.events()
        let collected = Task { () -> Int in
            var count = 0
            for await event in stream { if case .finished = event { count += 1 } }
            return count
        }
        try await session.start(.init(systemAudioURL: root.appending(path: "system.caf")))
        await input.push(packet(start: 10, count: 16_000))
        let stop = Task { await session.stop() }
        while await !gate.started { await Task.yield() }
        let cancelled = await session.cancel()
        #expect(await stop.value == cancelled)
        #expect(cancelled.state == .cancelled)
        #expect(cancelled.segments.isEmpty)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "system.caf").path))
        await gate.release()
        _ = await session.events()
        #expect(await collected.value == 1)
    }

    private func packet(start: Double, count: Int) -> MeetingCapturePacket {
        MeetingCapturePacket(
            chunk: AudioChunk(samples: Array(repeating: 0.25, count: count), startSample: 0),
            captureStartSeconds: start, captureEndSeconds: start + Double(count) / 16_000)
    }
}

private actor DeferredSystemInput: SystemAudioInput {
    private var continuation: AsyncThrowingStream<SystemAudioEvent, Error>.Continuation?
    private(set) var starts = 0
    private(set) var stopped = false
    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        starts += 1
        let pair = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func push(_ packet: MeetingCapturePacket) { continuation?.yield(.packet(packet)) }
    func stop() async {
        stopped = true
        continuation?.finish()
    }
}

private actor DeferredMicrophoneInput: MeetingMicrophoneInput {
    private var continuation: AsyncThrowingStream<MeetingCapturePacket, Error>.Continuation?
    private(set) var stopped = false
    func startMeetingCapture(device: AudioDeviceSelection) async throws -> AsyncThrowingStream<
        MeetingCapturePacket, Error
    > {
        let pair = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func push(_ packet: MeetingCapturePacket) { continuation?.yield(packet) }
    func stopMeetingCapture() async {
        stopped = true
        continuation?.finish()
    }
}

private final class DeferredBatchSTT: STTEngine {
    let id = ModuleID(rawValue: "deferred-batch")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    private let name: String
    private let final: Bool
    private let prepared: @Sendable () -> Void
    private let state = Mutex((prepares: 0, sizes: [Int](), first: [Float]()))
    var prepares: Int { state.withLock { $0.prepares } }
    var sizes: [Int] { state.withLock { $0.sizes } }
    var firstSamples: [Float] { state.withLock { $0.first } }
    init(name: String, final: Bool = true, prepared: @escaping @Sendable () -> Void = {}) {
        self.name = name
        self.final = final
        self.prepared = prepared
    }
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {
        state.withLock { $0.prepares += 1 }
        prepared()
    }
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { continuation in
            guard case .samples(let samples, let rate) = audio else {
                Issue.record("Deferred adapter received a live stream")
                continuation.finish(
                    throwing: EngineFailure(
                        module: .stt, kind: .recoverable, code: "wrong-input", message: "samples required"))
                return
            }
            #expect(rate == 16_000)
            state.withLock {
                $0.sizes.append(samples.count)
                $0.first.append(samples.first ?? 0)
            }
            if final { continuation.yield(STTResult(text: "\(name) words", state: .final)) }
            continuation.finish()
        }
    }
}

private actor DeferredFaultArchive: MeetingAudioArchiving {
    private let archive: MeetingAudioArchive
    private let failOn: Int
    private var calls = 0
    private var failure: EngineFailure?
    init(url: URL, failOn: Int) {
        archive = MeetingAudioArchive(systemURL: url)
        self.failOn = failOn
    }
    func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws {
        calls += 1
        if calls == failOn {
            let error = EngineFailure(
                module: .audioInput, kind: .recoverable, code: "archive-injected",
                message: "archive-injected write failure")
            failure = error
            throw error
        }
        try await archive.append(chunk, source: source)
    }
    func finish() async -> MeetingArchiveSummary {
        let result = await archive.finish()
        return MeetingArchiveSummary(
            frameCounts: result.frameCounts, durations: result.durations,
            errors: failure.map { [.system: $0] } ?? result.errors)
    }
}

private actor DeferredPrepareGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var started = false
    func wait() async {
        await withCheckedContinuation {
            continuation = $0
            started = true
        }
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private struct HeldDeferredPreparation: STTEngine {
    let gate: DeferredPrepareGate
    let id = ModuleID(rawValue: "held-deferred-prepare")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) { await gate.wait() }
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        Issue.record("Cancelled preparation must never begin transcription")
        return AsyncThrowingStream { $0.finish() }
    }
}
