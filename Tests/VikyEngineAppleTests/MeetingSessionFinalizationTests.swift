import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite(.timeLimit(.minutes(1)))
struct MeetingSessionFinalizationTests {
    @Test func archiveSettlementCannotMaskAnEarlierPrimarySTTFailure() async throws {
        let session = MeetingSession(
            modules: .init(
                system: OnePacketSystemInput(),
                systemSTT: MeetingSTTLane(engine: FailingPrimarySTT(), windowSeconds: 30)),
            archiveFactory: { _ in FailingSettlementArchive() }, clock: { 10 })
        let events = await session.events()
        let collector = Task { () -> [MeetingEvent] in
            var values: [MeetingEvent] = []
            for await event in events { values.append(event) }
            return values
        }
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let result = await session.stop()
        _ = await session.events()
        let values = await collector.value
        #expect(result.state == .partial)
        #expect(result.sourceFailures[.system]?.module == .stt)
        #expect(result.sourceFailures[.system]?.code == "provider-decode-failed")
        #expect(
            result.sourceFailures[.system]?.underlying?.contains("archive-close-failed: Archive settlement failed")
                == true)
        #expect(result.sourceFailures[.system]?.underlying?.contains("decoder-root") == true)
        #expect(
            values.contains {
                if case .failure(.system, let failure) = $0 { return failure.code == "archive-close-failed" }
                return false
            })
        #expect(
            values.filter {
                if case .finished = $0 { return true }
                return false
            }.count == 1)
    }

    @Test func aProviderStillRunningAtTheFinalizationDeadlineLeavesPartialStateAndCannotDeliverLate() async throws {
        let provider = HeldUntilReleasedSTT()
        let session = MeetingSession(
            modules: .init(
                system: OnePacketSystemInput(), systemSTT: MeetingSTTLane(engine: provider, windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 }, finalizationDeadline: .milliseconds(1))
        let events = await session.events()
        let collector = Task { () -> [MeetingEvent] in
            var values: [MeetingEvent] = []
            for await event in events { values.append(event) }
            return values
        }
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let result = await session.stop()
        provider.release.open()
        let lateYield = await provider.lateYield.value()
        _ = await session.events()
        let values = await collector.value

        #expect(result.state == .partial)
        #expect(result.sourceFailures[.system]?.code == "meeting-stt-finalization-deadline")
        #expect(result.segments.isEmpty)
        #expect(lateYield == .refused)
        #expect(
            values.contains {
                if case .transcriptSegment = $0 { return true }
                return false
            } == false)
        #expect(
            values.filter {
                if case .finished = $0 { return true }
                return false
            }.count == 1)
    }

    @Test func aHungReplayProviderEndsAtTheConfiguredDeadlineOnceAndIsCancelled() async throws {
        let archiveURL = try await makeTwoSampleArchive()
        let provider = NeverFinishingReplaySTT()
        let session = MeetingSession(
            modules: .init(
                system: OnePacketSystemInput(), systemSTT: MeetingSTTLane(engine: provider, windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 20 }, finalizationDeadline: .milliseconds(10))
        let events = await session.events()
        let collector = Task { () -> [MeetingEvent] in
            var values: [MeetingEvent] = []
            for await event in events { values.append(event) }
            return values
        }
        let result = try await session.replay(try #require(MeetingReplayRequest(systemAudioURL: archiveURL)))
        let providerCancelled = await provider.cancelled.wait()
        _ = await session.events()
        let values = await collector.value

        #expect(providerCancelled)
        #expect(result.state == .partial)
        #expect(result.sourceFailures[.system]?.code == "meeting-replay-finalization-deadline")
        #expect(
            values.filter {
                if case .finished = $0 { return true }
                return false
            }.count == 1)
    }
}

private final class Latch: Sendable {
    private let state = Mutex<(open: Bool, waiters: [UUID: CheckedContinuation<Bool, Never>])>((false, [:]))

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Bool, Never>] in
            state.open = true
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    @discardableResult
    func wait() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate = state.withLock { state -> Bool? in
                    if state.open { return true }
                    if Task.isCancelled { return false }
                    state.waiters[id] = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(returning: false)
        }
    }
}

private enum LateYield: Sendable, Equatable { case accepted, refused }

private final class LateYieldBox: Sendable {
    private let outcome = Mutex<LateYield?>(nil)
    private let recorded = Latch()

    func record(_ value: LateYield) {
        outcome.withLock { $0 = value }
        recorded.open()
    }

    func value() async -> LateYield? {
        guard await recorded.wait() else { return nil }
        return outcome.withLock { $0 }
    }
}

private final class HeldUntilReleasedSTT: STTEngine, Sendable {
    let release = Latch()
    let lateYield = LateYieldBox()
    let id = ModuleID(rawValue: "held-until-released")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { [release, lateYield] continuation in
            Task {
                await release.wait()
                switch continuation.yield(STTResult(text: "late", state: .final)) {
                case .terminated: lateYield.record(.refused)
                default: lateYield.record(.accepted)
                }
                continuation.finish()
            }
        }
    }
}

private final class NeverFinishingReplaySTT: STTEngine, Sendable {
    let cancelled = Latch()
    let id = ModuleID(rawValue: "never-finishing-replay")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { [cancelled] continuation in
            continuation.onTermination = { reason in
                if case .cancelled = reason { cancelled.open() }
            }
        }
    }
}

private final class OnePacketSystemInput: SystemAudioInput, Sendable {
    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(16))
        continuation.yield(.backend(.screenCaptureKit))
        continuation.yield(
            .packet(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [0.1, 0.2], startSample: 0), captureStartSeconds: 10,
                    captureEndSeconds: 10.000125)))
        continuation.finish()
        return stream
    }
    func stop() async {}
}

private struct FailingPrimarySTT: STTEngine {
    let id = ModuleID(rawValue: "failing-primary")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(
                throwing: EngineFailure(
                    module: .stt, kind: .recoverable,
                    code: "provider-decode-failed", message: "Primary decoding failed", underlying: "decoder-root"))
        }
    }
}

private actor FailingSettlementArchive: MeetingAudioArchiving {
    func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws {}
    func finish() async -> MeetingArchiveSummary {
        MeetingArchiveSummary(
            frameCounts: [.system: 2], durations: [.system: 0.000125],
            errors: [
                .system: EngineFailure(
                    module: .audioInput, kind: .recoverable,
                    code: "archive-close-failed", message: "Archive settlement failed")
            ])
    }
}

private func makeTwoSampleArchive() async throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("system.caf")
    let archive = MeetingAudioArchive(systemURL: url)
    try await archive.append(AudioChunk(samples: Array(repeating: 0.2, count: 2), startSample: 0), source: .system)
    _ = await archive.finish()
    return url
}
