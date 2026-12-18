import FluidAudio
import Foundation
import Synchronization
import Testing
import VikyEngineAppleSupport
import VikyEngineCore

@testable import VikyEngineAppleFluidSTT
@testable import VikyEngineAppleMeeting

@Suite(.serialized, .timeLimit(.minutes(1)))
struct MeetingOwnershipRegressionTests {
    @Test(arguments: [true, false])
    func cancelledDeferredReaderCannotAdmitNewWork(total: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "reader-ownership-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = OwnershipGate()
        let calls = OwnershipCalls()
        let input = OwnershipSystemInput()
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: .init(engine: OwnershipBatchSTT(calls: calls), windowSeconds: 30)),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL) },
            readerFactory: { url in
                try MeetingAudioFileReader(
                    url: url, beforeAccess: { isTotal in if isTotal == total { await gate.park() } })
            }, clock: { 10 })
        try await session.start(.init(systemAudioURL: root.appending(path: "system.caf")))
        await input.push()
        let stop = Task { await session.stop() }
        await gate.waitUntilParked()
        let cancelled = await session.cancel()
        #expect(cancelled.state == .cancelled)
        await gate.release()
        #expect(await stop.value == cancelled)
        #expect(calls.value.withLock { $0.prepare } == (total ? 0 : 1))
        #expect(calls.value.withLock { $0.transcribe } == 0)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "system.caf").path))
    }

    @Test(
        "a stop parked in its archive read cannot settle or cancel the next meeting",
        arguments: [true, false], [true, false])
    func lateStopLeavesTheNextMeetingAlone(total: Bool, callerCancels: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "late-stop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = OwnershipGate()
        let input = OwnershipSystemInput()
        let session = MeetingSession(
            modules: .init(
                system: input, systemSTT: .init(engine: OwnershipBatchSTT(calls: OwnershipCalls()), windowSeconds: 30)),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL) },
            readerFactory: {
                try MeetingAudioFileReader(url: $0, beforeAccess: { if $0 == total { await gate.parkOnce() } })
            }, clock: { 10 })
        let terminals = countTerminals(await session.events())
        try await session.start(.init(systemAudioURL: root.appending(path: "first.caf")))
        await input.push()
        let firstStop = Task { await session.stop() }
        try await bounded { await gate.waitUntilParked() }
        let cancelled = try await bounded { await session.cancel() }
        try await session.start(.init(systemAudioURL: root.appending(path: "second.caf")))
        if callerCancels { firstStop.cancel() }
        await gate.release()
        #expect(try await bounded { await firstStop.value } == cancelled)

        await input.push()
        let second = try await bounded { await session.stop() }
        _ = await session.events()
        #expect(second.state == .completed)
        #expect(second.segments.map(\.endSeconds) == [1])
        #expect(try await bounded { await terminals.value } == [.cancelled, .completed])
    }

    @Test("an STT deadline from a cancelled meeting cannot stop the next one")
    func lateSTTDeadlineLeavesTheNextMeetingAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "late-deadline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = OwnershipGate()
        let input = OwnershipSystemInput()
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: .init(engine: FirstTakeHangsSTT(gate: gate), windowSeconds: 30)),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL) }, clock: { 10 },
            finalizationDeadline: .milliseconds(300))
        try await session.start(.init(systemAudioURL: root.appending(path: "first.caf")))
        await input.push()
        let firstStop = Task { await session.stop() }
        try await bounded { await gate.waitUntilParked() }
        let cancelled = try await bounded { await session.cancel() }
        try await session.start(.init(systemAudioURL: root.appending(path: "second.caf")))
        #expect(try await bounded { await firstStop.value } == cancelled)

        await input.push()
        let second = try await bounded { await session.stop() }
        await gate.release()
        #expect(second.state == .completed)
        #expect(second.laneOutcomes[.system] == .captured)
        #expect(second.segments.map(\.endSeconds) == [1])
    }

    @Test("a cancel during the final archive close shares the stop's result")
    func cancelDuringFinalArchiveCloseHasOneTerminal() async throws {
        let gate = OwnershipGate()
        let input = OwnershipSystemInput()
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: .init(engine: FirstTakeHangsSTT(gate: nil), windowSeconds: 30)),
            archiveFactory: { _ in
                SlowClosingArchive(gate: gate, summary: .init(frameCounts: [.system: 16_000]))
            }, clock: { 10 })
        let terminals = countTerminals(await session.events())
        try await session.start(.init(systemAudioURL: FileManager.default.temporaryDirectory))
        await input.push()
        let stop = Task { await session.stop() }
        try await bounded { await gate.waitUntilParked() }
        let cancel = Task { await session.cancel() }
        for _ in 0..<100 { await Task.yield() }
        await gate.release()
        let stopped = try await bounded { await stop.value }
        #expect(try await bounded { await cancel.value } == stopped)
        #expect(stopped.state == .completed)
        _ = await session.events()
        #expect(try await bounded { await terminals.value } == [.completed])
    }

    @Test("an archive closing late cannot report its error on the next meeting")
    func lateArchiveErrorStaysOutOfTheNextMeeting() async throws {
        let gate = OwnershipGate()
        let input = OwnershipSystemInput()
        let first = URL(filePath: "/tmp/first.caf")
        let lost = EngineFailure(
            module: .audioInput, kind: .recoverable, code: "archive-lost", message: "first archive lost")
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: .init(engine: FirstTakeHangsSTT(gate: nil), windowSeconds: 30)),
            archiveFactory: {
                $0.systemAudioURL == first
                    ? SlowClosingArchive(gate: gate, summary: .init(errors: [.system: lost]))
                    : SlowClosingArchive(gate: nil, summary: .init(frameCounts: [.system: 16_000]))
            }, clock: { 10 })
        try await session.start(.init(systemAudioURL: first))
        let closing = Task { await session.stopArchiving() }
        try await bounded { await gate.waitUntilParked() }
        _ = try await bounded { await session.cancel() }
        try await session.start(.init(systemAudioURL: URL(filePath: "/tmp/second.caf")))
        await gate.release()
        try await bounded { await closing.value }

        await input.push()
        let second = try await bounded { await session.stop() }
        #expect(second.state == .completed)
        #expect(second.sourceFailures.isEmpty)
    }

    @Test("a stop or cancel while a failed start cleans up shares its failed result", arguments: [true, false])
    func interruptionDuringFailedStartHasOneTerminal(cancels: Bool) async throws {
        let gate = OwnershipGate()
        let session = MeetingSession(
            modules: .init(
                system: RefusingSystemInput(gate: gate),
                systemSTT: .init(engine: OwnershipBatchSTT(calls: OwnershipCalls()), windowSeconds: 30)),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL) }, clock: { 10 })
        let terminals = countTerminals(await session.events())
        let start = Task {
            try await session.start(
                .init(systemAudioURL: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)))
        }
        try await bounded { await gate.waitUntilParked() }
        let interruption = Task { cancels ? await session.cancel() : await session.stop() }
        for _ in 0..<100 { await Task.yield() }
        await gate.release()
        let started = try await bounded { await start.result }
        #expect(throws: EngineFailure.self) { try started.get() }
        #expect(try await bounded { await interruption.value }.state == .failed)
        _ = await session.events()
        #expect(try await bounded { await terminals.value } == [.failed])
    }

    @Test("two cancels during a replay share one terminal")
    func concurrentReplayCancelsHaveOneTerminal() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "replay-cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "system.caf")
        let archive = MeetingAudioArchive(systemURL: url)
        try await archive.append(AudioChunk(samples: [0.2, 0.2], startSample: 0), source: .system)
        _ = await archive.finish()
        let gate = OwnershipGate()
        let session = MeetingSession(
            modules: .init(
                system: OwnershipSystemInput(),
                systemSTT: .init(
                    engine: OwnershipBatchSTT(calls: OwnershipCalls(), preparation: gate), windowSeconds: 30)))
        let terminals = countTerminals(await session.events())
        let request = try #require(MeetingReplayRequest(systemAudioURL: url))
        let replay = Task { try await session.replay(request) }
        try await bounded { await gate.waitUntilParked() }
        let first = Task { await session.cancel() }
        let second = Task { await session.cancel() }
        let cancelled = try await bounded { await first.value }
        #expect(try await bounded { await second.value } == cancelled)
        #expect(try await bounded { await replay.result }.get() == cancelled)
        await gate.release()
        _ = await session.events()
        #expect(try await bounded { await terminals.value } == [.cancelled])
    }

    @Test(arguments: [true, false])
    func callerCancelledStopDuringReaderNeverCompletesPrimary(total: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stop-reader-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = OwnershipGate()
        let calls = OwnershipCalls()
        let input = OwnershipSystemInput()
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: .init(engine: OwnershipBatchSTT(calls: calls), windowSeconds: 30)),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL) },
            readerFactory: {
                try MeetingAudioFileReader(url: $0, beforeAccess: { if $0 == total { await gate.park() } })
            }, clock: { 10 })
        let events = await session.events()
        let terminal = Task {
            var count = 0
            for await event in events { if case .finished = event { count += 1 } }
            return count
        }
        try await session.start(.init(systemAudioURL: root.appending(path: "system.caf")))
        await input.push()
        let stopping = Task { await session.stop() }
        await gate.waitUntilParked()
        let concurrentStop = Task { await session.stop() }
        stopping.cancel()
        await gate.release()
        let result = await stopping.value
        #expect(result.state == .cancelled)
        #expect(await concurrentStop.value == result)
        #expect(calls.value.withLock { $0.transcribe } == 0)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "system.caf").path))
        _ = await session.events()
        #expect(await terminal.value == 1)
    }

    @Test func cancelledNativeProducerStillExcludesRealProvisionerRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "native-ownership-\(UUID().uuidString)")
        let alias = root.appending(path: "caller-alias")
        let actual = ParakeetModelCache.resolvedModelDirectory(for: alias)
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        let marker = actual.appending(path: "native-model.bin")
        try Data([1, 2, 3]).write(to: marker)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = OwnershipGate()
        let engine = ParakeetSTTEngine(
            modelsDirectory: alias, warmup: false,
            decode: { _, _ in
                await gate.park()
                let result = ASRResult(text: "held native words", confidence: 1, duration: 1, processingTime: 0)
                await gate.finish()
                return result
            })
        let consumer = Task {
            for try await _ in engine.transcribe(.samples(Array(repeating: 0.2, count: 16_000), sampleRate: 16_000)) {}
        }
        await gate.waitUntilParked()
        consumer.cancel()
        _ = try? await consumer.value
        let provisioner = ParakeetProvisioner(modelsDirectory: actual)
        var refused = false
        do { try await provisioner.remove(model: "v3") } catch { refused = error.code == "model-operation-in-use" }
        #expect(refused)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        await gate.release()
        await gate.waitUntilFinished()
    }
    @Test func cancelledCohereNativeProducerExcludesItsActualRemovalDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cohere-owner-\(UUID().uuidString)")
        let directory = root.appending(path: Repo.cohereTranscribeCoreml.folderName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = OwnershipGate()
        let engine = CohereSTTEngine(
            modelDirectory: directory,
            transcribe: { _, _ in
                await gate.park()
                await gate.finish()
                return "held words"
            })
        let consumer = Task { for try await _ in engine.transcribe(.samples([0.2], sampleRate: 16_000)) {} }
        await gate.waitUntilParked()
        consumer.cancel()
        _ = try? await consumer.value
        do {
            try await CohereProvisioner(modelsDirectory: root).remove(model: "q8")
            Issue.record("Cohere removed during native work")
        } catch { #expect(error.code == "model-operation-in-use") }
        await gate.release()
        await gate.waitUntilFinished()
        while STTModelAccess.isInUse(directory) { await Task.yield() }
    }

}

private struct OwnershipTimeout: Error {}

private func bounded<Value: Sendable>(_ operation: @escaping @Sendable () async -> Value) async throws -> Value {
    let (values, continuation) = AsyncStream<Value>.makeStream()
    Task {
        continuation.yield(await operation())
        continuation.finish()
    }
    let timeout = Task {
        try await Task.sleep(for: .seconds(5))
        continuation.finish()
    }
    defer { timeout.cancel() }
    for await value in values { return value }
    throw OwnershipTimeout()
}

private func countTerminals(_ events: AsyncStream<MeetingEvent>) -> Task<[MeetingState], Never> {
    Task {
        var states: [MeetingState] = []
        for await event in events { if case .finished(let result) = event { states.append(result.state) } }
        return states
    }
}

private struct FirstTakeHangsSTT: STTEngine {
    let gate: OwnershipGate?
    let id = ModuleID(rawValue: "first-take-hangs")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let delivered = Mutex(false)
        return AsyncThrowingStream(unfolding: {
            if case .stream(let chunks, _) = audio { for await _ in chunks {} }
            await gate?.parkOnce()
            let first = delivered.withLock { value in
                defer { value = true }
                return !value
            }
            return first ? STTResult(text: "spoken words here", state: .final) : nil
        })
    }
}

private struct SlowClosingArchive: MeetingAudioArchiving {
    let gate: OwnershipGate?
    let summary: MeetingArchiveSummary
    func append(_ chunk: AudioChunk, source: MeetingAudioSource) async throws {}
    func finish() async -> MeetingArchiveSummary {
        await gate?.parkOnce()
        return summary
    }
}

private struct RefusingSystemInput: SystemAudioInput {
    let gate: OwnershipGate
    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        throw EngineFailure(
            module: .audioInput, kind: .recoverable, code: "system-refused", message: "system capture refused")
    }
    func stop() async { await gate.parkOnce() }
}

private actor OwnershipGate {
    private var entered = false
    private var parked = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?
    private var finished = false
    private var completion: CheckedContinuation<Void, Never>?
    func finish() {
        finished = true
        completion?.resume()
        completion = nil
    }
    func waitUntilFinished() async { if !finished { await withCheckedContinuation { completion = $0 } } }
    func park() async {
        await withCheckedContinuation {
            waiter = $0
            parked = true
            started?.resume()
            started = nil
        }
    }
    func parkOnce() async {
        guard !entered else { return }
        entered = true
        await park()
    }
    func waitUntilParked() async { if !parked { await withCheckedContinuation { started = $0 } } }
    func release() {
        waiter?.resume()
        waiter = nil
    }
}

private actor OwnershipSystemInput: SystemAudioInput {
    private var continuation: AsyncThrowingStream<SystemAudioEvent, Error>.Continuation?
    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let pair = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream()
        continuation = pair.continuation
        return pair.stream
    }
    func push() {
        continuation?.yield(
            .packet(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: Array(repeating: 0.2, count: 16_000), startSample: 0),
                    captureStartSeconds: 10, captureEndSeconds: 11)))
    }
    func stop() async { continuation?.finish() }
}

private struct OwnershipBatchSTT: STTEngine {
    let calls: OwnershipCalls
    var preparation: OwnershipGate?
    let id = ModuleID(rawValue: "reader-ownership")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {
        calls.value.withLock { $0.prepare += 1 }
        await preparation?.park()
    }
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        calls.value.withLock { $0.transcribe += 1 }
        return AsyncThrowingStream {
            $0.yield(STTResult(text: "late words", state: .final))
            $0.finish()
        }
    }
}

private final class OwnershipCalls: Sendable { let value = Mutex((prepare: 0, transcribe: 0)) }
