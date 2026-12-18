import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite struct MeetingSessionTests {
    @Test func failedSystemStartCleansStartedSTTLanes() async throws {
        let session = MeetingSession(
            modules: .init(
                system: FailingSystemInput(), systemSTT: MeetingSTTLane(engine: LateSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) }, clock: { 1 })
        _ = await session.events()
        do {
            try await session.start(
                MeetingStartRequest(
                    systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
            Issue.record("failed system start unexpectedly succeeded")
        } catch {}
        let result = await session.stop()
        #expect(result.state == .failed)
        #expect(result.segments.isEmpty)
    }

    @Test func cancelSuppressesLateGenerationResults() async throws {
        let session = MeetingSession(
            modules: .init(
                system: ScriptedSystemInput(), systemSTT: MeetingSTTLane(engine: LateSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) }, clock: { 10 })
        let events = await session.events()
        let collector = Task { () -> [MeetingEvent] in
            var values: [MeetingEvent] = []
            for await event in events { values.append(event) }
            return values
        }
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        _ = await session.cancel()
        try await Task.sleep(for: .milliseconds(30))
        _ = await session.events()
        let values = await collector.value
        #expect(
            values.contains {
                if case .transcriptSegment = $0 { return true }
                return false
            } == false)
    }

    @Test func replayReadsMoreThanThreeWindowsWithoutArchiveOutput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archiveURL = root.appendingPathComponent("system.caf")
        let archive = MeetingAudioArchive(systemURL: archiveURL)
        try await archive.append(AudioChunk(samples: Array(repeating: 0.2, count: 8), startSample: 0), source: .system)
        _ = await archive.finish()
        let lane = MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 0.000125)
        let session = MeetingSession(
            modules: .init(system: ScriptedSystemInput(), systemSTT: lane),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) }, clock: { 20 })
        _ = await session.events()
        let replay = try #require(MeetingReplayRequest(systemAudioURL: archiveURL))
        let result = try await session.replay(replay)
        #expect(result.state == .completed)
        #expect(result.archiveContainsFrames[.system] == true)
        #expect(result.segments.count >= 4)
    }

    @Test func cancelDuringReplayReturnsTheSameCancelledResultAndSuppressesLateFinal() async throws {
        let archiveURL = try await makeReplayArchive(sampleCount: 2)
        let flag = ReplayStartedFlag()
        let session = MeetingSession(
            modules: .init(
                system: ScriptedSystemInput(),
                systemSTT: MeetingSTTLane(engine: LateReplaySTT(flag: flag), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 20 }, finalizationDeadline: .seconds(1))
        let events = await session.events()
        let replayTask = Task {
            try await session.replay(try #require(MeetingReplayRequest(systemAudioURL: archiveURL)))
        }
        await flag.wait()
        let cancelled = await session.cancel()
        let callerResult = try await replayTask.value
        #expect(cancelled == callerResult)
        #expect(cancelled.state == .cancelled)
        #expect(cancelled.segments.isEmpty)
        try await Task.sleep(for: .milliseconds(40))
        #expect(await collectFinishedEvents(events) == 1)
    }

    @Test func stopDuringReplayReturnsOneCancelledResultAndDoesNotCompleteLater() async throws {
        let archiveURL = try await makeReplayArchive(sampleCount: 2)
        let flag = ReplayStartedFlag()
        let session = MeetingSession(
            modules: .init(
                system: ScriptedSystemInput(),
                systemSTT: MeetingSTTLane(engine: HungReplaySTT(flag: flag), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 20 }, finalizationDeadline: .seconds(1))
        let events = await session.events()
        let replayTask = Task {
            try await session.replay(try #require(MeetingReplayRequest(systemAudioURL: archiveURL)))
        }
        await flag.wait()
        let stopped = await session.stop()
        let callerResult = try await replayTask.value
        #expect(stopped == callerResult)
        #expect(stopped.state == .cancelled)
        try await Task.sleep(for: .milliseconds(40))
        #expect(await collectFinishedEvents(events) == 1)
    }

    @Test func localCancelDoesNotWaitForAnAdapterWithNoFinalizationDeadline() async throws {
        let session = MeetingSession(
            modules: .init(
                system: StableSystemInput(), systemSTT: MeetingSTTLane(engine: VeryLateSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 })
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let started = ContinuousClock.now
        let result = await session.cancel()
        #expect(ContinuousClock.now - started < .milliseconds(200))
        #expect(result.state == .cancelled)
    }

    @Test func sourceLevelsUseTheMeasuredSampleCadence() async throws {
        let packets = [
            MeetingCapturePacket(
                chunk: AudioChunk(samples: [0.1, 0.2], startSample: 0), captureStartSeconds: 10,
                captureEndSeconds: 10.000125),
            MeetingCapturePacket(
                chunk: AudioChunk(samples: [0.2, 0.3], startSample: 0), captureStartSeconds: 10.100125,
                captureEndSeconds: 10.10025),
            MeetingCapturePacket(
                chunk: AudioChunk(samples: [0.3, 0.4], startSample: 0), captureStartSeconds: 10.30025,
                captureEndSeconds: 10.300375),
        ]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = MeetingSession(
            modules: .init(
                system: ScriptedSystemInput(packets: packets),
                systemSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 })
        let events = await session.events()
        let collector = Task { () -> [MeetingEvent] in
            var values: [MeetingEvent] = []
            for await event in events { values.append(event) }
            return values
        }
        try await session.start(MeetingStartRequest(systemAudioURL: root.appendingPathComponent("system.caf")))
        _ = await session.stop()
        _ = await session.events()
        let values = await collector.value
        let levels = values.compactMap { event -> Float? in
            guard case .sourceLevel(.system, let dbFS) = event else { return nil }
            return dbFS
        }
        #expect(levels.count == 2)
        #expect(levels.allSatisfy { $0 <= 0 && $0 >= -160 })
    }

    @Test func nonCumulativeProviderResultMarksTheSourcePartial() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = MeetingSession(
            modules: .init(
                system: ScriptedSystemInput(),
                systemSTT: MeetingSTTLane(engine: NonCumulativeSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 })
        _ = await session.events()
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: root.appendingPathComponent("system.caf")))

        let result = await session.stop()

        #expect(result.state == .partial)
        #expect(result.sourceFailures[.system]?.code == "meeting-stt-noncumulative")
        #expect(result.archiveContainsFrames[.system] == true)
    }

    @Test func sttOverflowFailsOnlyTheSourceAfterArchiveAppend() async throws {
        let packet = MeetingCapturePacket(
            chunk: AudioChunk(
                samples: Array(repeating: 0.1, count: BoundedAudioMailbox.initialCapacitySamples + 1), startSample: 0),
            captureStartSeconds: 10, captureEndSeconds: 12.1)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lane = MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 60)
        let session = MeetingSession(
            modules: .init(system: ScriptedSystemInput(packets: [packet]), systemSTT: lane),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) }, clock: { 10 })
        _ = await session.events()
        try await session.start(MeetingStartRequest(systemAudioURL: root.appendingPathComponent("system.caf")))
        let result = await session.stop()
        #expect(result.state == .partial)
        #expect(result.sourceFailures[.system]?.code == "meeting-audio-mailbox-overflow")
        #expect(result.archiveContainsFrames[.system] == true)
    }

    @Test func concurrentStopsReturnOneSettledResult() async throws {
        let session = MeetingSession(
            modules: .init(
                system: StableSystemInput(), systemSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) }, clock: { 10 })
        _ = await session.events()
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        async let first = session.stop()
        async let second = session.stop()
        let results = await (first, second)
        #expect(results.0 == results.1)
        #expect(results.0.state == .completed)
    }

    @Test func configuredSourcesThatCaptureNoFramesCannotCompleteSuccessfully() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let modules = MeetingSession.Modules(
            system: NoFrameSystemInput(),
            microphone: NoFrameMicrophone(),
            systemSTT: MeetingSTTLane(engine: SilentSTT(), windowSeconds: 60),
            microphoneSTT: MeetingSTTLane(engine: SilentSTT(), windowSeconds: 60))
        let session = MeetingSession(
            modules: modules,
            archiveFactory: { request in
                MeetingAudioArchive(
                    systemURL: request.systemAudioURL,
                    microphoneURL: request.microphoneAudioURL)
            },
            clock: { 10 })
        _ = await session.events()
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: root.appendingPathComponent("system.caf"),
                microphoneAudioURL: root.appendingPathComponent("microphone.caf")))

        let result = await session.stop()

        #expect(result.state == .partial)
        #expect(result.sourceFailures[.system]?.code == "meeting-source-no-audio-frames")
        #expect(result.sourceFailures[.microphone]?.code == "meeting-source-no-audio-frames")
        #expect(result.archiveContainsFrames[.system] != true)
        #expect(result.archiveContainsFrames[.microphone] != true)
    }

    @Test("a lane that delivers only zeros is reported empty and makes the meeting partial")
    func aSilentLaneIsReportedRatherThanTreatedAsSuccess() async throws {
        let system = PushSystemInput()
        let microphone = PushMicrophoneInput()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = MeetingSession(
            modules: .init(
                system: system,
                microphone: microphone,
                systemSTT: MeetingSTTLane(engine: SilentSTT(), windowSeconds: 60),
                microphoneSTT: MeetingSTTLane(engine: SilentSTT(), windowSeconds: 60)),
            archiveFactory: { request in
                MeetingAudioArchive(
                    systemURL: request.systemAudioURL,
                    microphoneURL: request.microphoneAudioURL)
            },
            clock: { 10 })
        _ = await session.events()
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: root.appendingPathComponent("system.caf"),
                microphoneAudioURL: root.appendingPathComponent("microphone.caf")))
        await system.push(
            MeetingCapturePacket(
                chunk: AudioChunk(samples: [0.1, 0.2], startSample: 0),
                captureStartSeconds: 10,
                captureEndSeconds: 10.000125))
        await microphone.push(
            MeetingCapturePacket(
                chunk: AudioChunk(samples: [0, 0], startSample: 0),
                captureStartSeconds: 10,
                captureEndSeconds: 10.000125))

        let result = await session.stop()

        #expect(result.laneOutcomes[.microphone] == .empty)
        #expect(result.laneOutcomes[.system] == .captured)
        #expect(result.state == .partial)
        #expect(result.sourceFailures[.microphone]?.code == "meeting-source-silent")
    }

    @Test func normalMicrophoneStreamEndFailsOnlyTheMicrophoneSource() async throws {
        let micPacket = MeetingCapturePacket(
            chunk: AudioChunk(samples: [0.1], startSample: 0), captureStartSeconds: 10, captureEndSeconds: 10.0000625)
        let modules = MeetingSession.Modules(
            system: ScriptedSystemInput(), microphone: EndingMicrophone(packet: micPacket),
            systemSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 60),
            microphoneSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 60))
        let session = MeetingSession(
            modules: modules,
            archiveFactory: { request in
                MeetingAudioArchive(systemURL: request.systemAudioURL, microphoneURL: request.microphoneAudioURL)
            }, clock: { 10 })
        let events = await session.events()
        let micFailed = Mutex(false)
        let observer = Task {
            for await event in events {
                if case .sourceState(.microphone, .failed) = event { micFailed.withLock { $0 = true } }
            }
        }
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                microphoneAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        // The capture task has to drain the microphone stream and record the failure before `stop()`
        // collects the result, which crosses several actor hops — a fixed sleep flakes under a fully
        // loaded parallel run. Poll the event the lane emits instead (settles in one step when idle).
        for _ in 0..<300 where !micFailed.withLock({ $0 }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let result = await session.stop()
        observer.cancel()
        #expect(result.sourceFailures[.microphone]?.code == "meeting-microphone-capture-ended")
        #expect(result.archiveContainsFrames[.system] == true)
    }

    @Test func scriptedSystemCaptureProducesACompletedResult() async throws {
        let input = ScriptedSystemInput()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lane = MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 60)
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: lane),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 })
        _ = await session.events()
        try await session.start(MeetingStartRequest(systemAudioURL: root.appendingPathComponent("system.caf")))
        let result = await session.stop()
        #expect(result.sourceFailures.isEmpty, "failures=\(result.sourceFailures)")
        #expect(result.state == .completed)
        #expect(result.archiveContainsFrames[.system] == true)
        #expect(result.segments.map(\.text) == ["hello"])
    }

    @Test func finalOnlyAfterInputEOFReachesResultAndEvents() async throws {
        let session = MeetingSession(
            modules: .init(
                system: StableSystemInput(), systemSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 })
        let events = await session.events()
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let result = await session.stop()
        var received: [MeetingEvent] = []
        for await event in events {
            received.append(event)
            if case .finished = event { break }
        }
        #expect(result.segments.map(\.text) == ["hello"])
        #expect(
            received.contains {
                if case .transcriptSegment = $0 { return true }
                return false
            })
        #expect(
            received.contains {
                if case .finished = $0 { return true }
                return false
            })
    }

    @Test func finalizationDeadlineDoesNotWaitForIgnoringCancellationAdapter() async throws {
        let session = MeetingSession(
            modules: .init(
                system: StableSystemInput(), systemSTT: MeetingSTTLane(engine: VeryLateSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 }, finalizationDeadline: .milliseconds(10))
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let started = ContinuousClock.now
        let result = await session.stop()
        let elapsed = ContinuousClock.now - started
        #expect(elapsed < .milliseconds(200))
        #expect(result.sourceFailures[.system]?.code == "meeting-stt-finalization-deadline")
    }

    @Test func replayUsesShortFinalWindowRange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let archiveURL = root.appendingPathComponent("system.caf")
        let archive = MeetingAudioArchive(systemURL: archiveURL)
        try await archive.append(AudioChunk(samples: Array(repeating: 0.2, count: 5), startSample: 0), source: .system)
        _ = await archive.finish()
        let session = MeetingSession(
            modules: .init(
                system: ScriptedSystemInput(), systemSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 0.000125)
            ),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 20 })
        let result = try await session.replay(try #require(MeetingReplayRequest(systemAudioURL: archiveURL)))
        let last = try #require(result.segments.last)
        #expect(last.startSeconds == 4.0 / 16_000.0)
        #expect(last.endSeconds == 5.0 / 16_000.0)
    }

    @Test("window energy of a speechless lane is dropped as its windows settle empty")
    func speechlessLaneKeepsOnlyUnsettledWindowEnergy() async throws {
        let input = PushSystemInput()
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: MeetingSTTLane(engine: SilentSTT(), windowSeconds: 1)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 })
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                archivesAudio: false))
        for window in 0..<10 {
            await input.push(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: Array(repeating: 0, count: 16_000), startSample: 0),
                    captureStartSeconds: 10 + Double(window), captureEndSeconds: 11 + Double(window)))
            // The previous window settles empty once this packet opens the next one; only the
            // window being fed should keep an entry.
            let open = [MeetingSTTWindowID(rawValue: window)]
            let settled = await waitUntil {
                let held = await session.windowEnergyWindowIDs(source: .system)
                #expect(held.count <= 2)
                return held == open
            }
            #expect(settled, "window \(window): energy was kept for settled windows")
        }
        let result = await session.stop()
        #expect(result.sourceFailures[.system]?.code != "meeting-stt-window-backlog")
        #expect(await session.windowEnergyWindowIDs(source: .system).isEmpty)
    }

    @Test("a lane emits one source state per transition, not one per packet")
    func sourceStateIsEmittedOnChangeOnly() async throws {
        let input = PushSystemInput()
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 })
        let events = await session.events()
        let collector = Task { () -> [MeetingEvent] in
            var values: [MeetingEvent] = []
            for await event in events { values.append(event) }
            return values
        }
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                archivesAudio: false))
        for packet in 0..<50 {
            let start = 10 + Double(packet * 2) / 16_000
            await input.push(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [0.1, 0.2], startSample: 0),
                    captureStartSeconds: start, captureEndSeconds: start + 2.0 / 16_000))
        }
        _ = await session.stop()
        _ = await session.events()
        let states = await collector.value.compactMap { event -> MeetingSourceState? in
            guard case .sourceState(.system, let state) = event else { return nil }
            return state
        }
        #expect(states == [.waitingForSignal, .active])
    }

    @Test func stalledSTTAcceptsTheMeasuredBudgetBeforeExactOverflow() async throws {
        let input = PushSystemInput()
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: MeetingSTTLane(engine: NeverReadingSTT(), windowSeconds: 60)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 }, finalizationDeadline: .milliseconds(10))
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
        let capacity = BoundedAudioMailbox.initialCapacitySamples
        await input.push(
            MeetingCapturePacket(
                chunk: AudioChunk(samples: Array(repeating: 0.1, count: capacity), startSample: 0),
                captureStartSeconds: 10, captureEndSeconds: 10 + Double(capacity) / 16_000))
        await input.push(
            MeetingCapturePacket(
                chunk: AudioChunk(samples: [0.1], startSample: 0),
                captureStartSeconds: 10 + Double(capacity) / 16_000,
                captureEndSeconds: 10 + Double(capacity + 1) / 16_000))
        try await Task.sleep(for: .milliseconds(10))
        let result = await session.stop()
        #expect(result.sourceFailures[.system]?.code == "meeting-audio-mailbox-overflow")
        #expect(result.sourceFailures[.system]?.message.contains("max_buffered_samples=32768") == true)
        #expect(result.archiveContainsFrames[.system] == true)
    }

    @Test("with labelling modules each grid window is labelled in order and the result covers the lane")
    func liveLabellingEmitsWindowsInOrder() async throws {
        let input = PushSystemInput()
        let session = labellingSession(input: input, script: [.init(0, 0, 20), .init(1, 20, 40)], seconds: 90) {
            samples in
            "t\(tenths(samples))"
        }
        let collector = collect(await session.events())
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                archivesAudio: false))
        try await pushTimeCoded(input, spans: [(0, 90)])
        let result = await session.stop()
        _ = await session.events()
        let windows = await collector.value.compactMap { event -> MeetingLabelledWindow? in
            if case .windowLabelled(let window) = event { return window }
            return nil
        }

        #expect(windows.map(\.index) == [0, 1, 2])
        #expect(result.state == .completed)
        #expect(result.labelledWindows.map(\.index) == [0, 1, 2])
        #expect(result.labelledWindows.last?.endSeconds == 90)
        #expect(result.labellingComplete[.system] == true)
        #expect(result.labelledWindows[0].segments.map(\.text) == ["t0", "t200"])
        #expect(result.segments.map(\.text) == ["hello", "hello", "hello"])
    }

    @Test("a labeller failing at window 2 stops labelling only; capture and raw text complete")
    func labellerFailureLeavesTheMeetingRaw() async throws {
        let input = PushSystemInput()
        let session = labellingSession(input: input, script: [.init(0, 0, 90)], seconds: 90) { samples in
            guard tenths(samples) < 600 else {
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "scripted-decode-failed", message: "scripted")
            }
            return "t\(tenths(samples))"
        }
        let collector = collect(await session.events())
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                archivesAudio: false))
        try await pushTimeCoded(input, spans: [(0, 90)])
        let result = await session.stop()
        _ = await session.events()
        let stopped = await collector.value.compactMap { event -> EngineFailure? in
            if case .labellingStopped(.system, let failure) = event { return failure }
            return nil
        }

        #expect(stopped.map(\.code) == ["scripted-decode-failed"])
        #expect(result.state == .completed)
        #expect(result.sourceFailures.isEmpty)
        #expect(result.segments.map(\.text) == ["hello", "hello", "hello"])
        #expect(result.labelledWindows.map(\.index) == [0, 1])
        #expect(result.labellingComplete[.system] == false)
    }

    @Test("a 1.5 s packet gap is zero-filled, so the labeller's timeline stays the meeting's")
    func packetGapIsZeroFilledForTheLabeller() async throws {
        let input = PushSystemInput()
        let session = labellingSession(input: input, script: [.init(0, 10, 20), .init(1, 40, 50)], seconds: 65) {
            samples in
            "t\(tenths(samples))"
        }
        _ = await session.events()
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                archivesAudio: false))
        try await pushTimeCoded(input, spans: [(0, 5), (6.5, 65)])
        let result = await session.stop()

        #expect(result.labelledWindows.map(\.index) == [0, 1, 2])
        #expect(result.labelledWindows.flatMap(\.segments).map(\.text) == ["t100", "t400"])
        #expect(result.labelledWindows.flatMap(\.segments).map(\.startSeconds) == [10, 40])
        #expect(result.labelledWindows.last?.endSeconds == 65)
        #expect(result.labellingComplete[.system] == true)
    }

    @Test("STT windows sit on the grid, even across a gap longer than a window")
    func sttWindowsAreGridMultiples() async throws {
        let input = PushSystemInput()
        let session = MeetingSession(
            modules: .init(system: input, systemSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: 30)),
            archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
            clock: { 10 })
        _ = await session.events()
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                archivesAudio: false))
        try await pushTimeCoded(input, spans: [(0, 20), (60, 95)])
        let result = await session.stop()

        #expect(result.sourceFailures.isEmpty, "failures=\(result.sourceFailures)")
        #expect(result.segments.map(\.startSeconds) == [0, 60, 90])
        #expect(result.segments.map(\.endSeconds) == [20, 90, 95])
    }

    @Test(
        "a stop or cancel while the lanes prepare abandons the start: nothing opens after the result",
        arguments: [false, true])
    func interruptionDuringPrepareAbandonsTheStart(cancels: Bool) async throws {
        let gate = StartGate()
        let system = TrackedSystemInput()
        let microphone = GatedMicrophone(gate: nil)
        let loads = LoadCounter()
        let session = interruptibleSession(
            system: system, microphone: microphone, systemEngine: GatedPrepareSTT(gate: gate), loads: loads)
        let collector = collect(await session.events())
        let starting = Task { try await session.start(interruptibleRequest()) }
        await gate.entered()

        _ = cancels ? await session.cancel() : await session.stop()
        await gate.open()
        let failure = await startFailure(starting)
        _ = await session.events()
        let events = await collector.value

        #expect(failure?.code == "meeting-start-cancelled")
        #expect(await system.startCount == 0)
        #expect(await system.isOpen == false)
        #expect(await microphone.isOpen == false)
        #expect(loads.count == 0)
        #expect(events.filter(isFinished).count == 1)
        #expect(events.last.map(isFinished) == true)
    }

    @Test(
        "a stop or cancel while the microphone opens closes it again and emits nothing after the result",
        arguments: [false, true])
    func interruptionDuringMicrophoneStartClosesTheMicrophone(cancels: Bool) async throws {
        let gate = StartGate()
        let system = TrackedSystemInput()
        let microphone = GatedMicrophone(gate: gate)
        let loads = LoadCounter()
        let session = interruptibleSession(
            system: system, microphone: microphone, systemEngine: ScriptedSTT(), loads: loads)
        let collector = collect(await session.events())
        let starting = Task { try await session.start(interruptibleRequest()) }
        await gate.entered()

        _ = cancels ? await session.cancel() : await session.stop()
        let failure = await startFailure(starting)
        _ = await session.events()
        let events = await collector.value

        #expect(failure?.code == "meeting-start-cancelled")
        #expect(await microphone.startCount == 1)
        #expect(await microphone.isOpen == false)
        #expect(await system.isOpen == false)
        #expect(loads.count == 1)
        #expect(events.filter(isFinished).count == 1)
        #expect(events.last.map(isFinished) == true)
    }
}

private func interruptibleSession(
    system: TrackedSystemInput, microphone: GatedMicrophone, systemEngine: any STTEngine, loads: LoadCounter
) -> MeetingSession {
    let modules = MeetingSession.Modules(
        system: system,
        microphone: microphone,
        systemSTT: MeetingSTTLane(engine: systemEngine, windowSeconds: MeetingSession.labelGridSeconds),
        microphoneSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: MeetingSession.labelGridSeconds),
        labelling: MeetingLabellingModules(
            diarizerRootDirectory: FileManager.default.temporaryDirectory,
            embedderModelsDirectory: nil,
            makeDecoder: { TurnEngine { _ in "x" } },
            vocabulary: []))
    return MeetingSession(
        modules: modules,
        archiveFactory: { request in
            MeetingAudioArchive(systemURL: request.systemAudioURL, microphoneURL: request.microphoneAudioURL)
        },
        clock: { 10 },
        labellingBackend: { _, _ in
            loads.add()
            return MeetingLabellingBackend(
                makeDiarizer: { ScriptedDiarizer(script: [], seconds: 60, lagSeconds: 0) },
                makeEmbedder: nil)
        })
}

private func interruptibleRequest() -> MeetingStartRequest {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return MeetingStartRequest(
        systemAudioURL: root.appendingPathComponent("system.caf"),
        microphoneAudioURL: root.appendingPathComponent("microphone.caf"),
        archivesAudio: false)
}

private func startFailure(_ task: Task<Void, Error>) async -> EngineFailure? {
    do {
        try await task.value
        Issue.record("the interrupted start returned normally")
        return nil
    } catch {
        return error as? EngineFailure
    }
}

private func isFinished(_ event: MeetingEvent) -> Bool {
    if case .finished = event { return true }
    return false
}

private final class LoadCounter: Sendable {
    private let state = Mutex(0)
    var count: Int { state.withLock { $0 } }
    func add() { state.withLock { $0 += 1 } }
}

/// Holds every `wait()` until `open()`; `entered()` returns once something is waiting.
private actor StartGate {
    private var isOpen = false
    private var hasEntered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        hasEntered = true
        for waiter in enteredWaiters { waiter.resume() }
        enteredWaiters.removeAll()
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func entered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private struct GatedPrepareSTT: STTEngine {
    let gate: StartGate
    let id = ModuleID(rawValue: "gated-prepare")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) { await gate.wait() }
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        ScriptedSTT().transcribe(audio)
    }
}

/// A system input that stays open from `start` until `stop`.
private actor TrackedSystemInput: SystemAudioInput {
    private var continuation: AsyncThrowingStream<SystemAudioEvent, Error>.Continuation?
    private(set) var startCount = 0
    var isOpen: Bool { continuation != nil }

    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        startCount += 1
        let (stream, continuation) = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

private actor GatedMicrophone: MeetingMicrophoneInput {
    private let gate: StartGate?
    private var continuation: AsyncThrowingStream<MeetingCapturePacket, Error>.Continuation?
    private(set) var startCount = 0
    var isOpen: Bool { continuation != nil }

    init(gate: StartGate?) { self.gate = gate }

    func startMeetingCapture(
        device: AudioDeviceSelection
    ) async throws -> AsyncThrowingStream<MeetingCapturePacket, Error> {
        startCount += 1
        await gate?.wait()
        let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
        self.continuation = continuation
        return stream
    }

    func stopMeetingCapture() async {
        continuation?.finish()
        continuation = nil
        await gate?.open()
    }
}

private func labellingSession(
    input: PushSystemInput, script: [ScriptedVoice], seconds: Double,
    decode: @escaping @Sendable ([Float]) async throws -> String
) -> MeetingSession {
    let modules = MeetingSession.Modules(
        system: input,
        systemSTT: MeetingSTTLane(engine: ScriptedSTT(), windowSeconds: MeetingSession.labelGridSeconds),
        labelling: MeetingLabellingModules(
            diarizerRootDirectory: FileManager.default.temporaryDirectory,
            embedderModelsDirectory: nil,
            makeDecoder: { TurnEngine(text: decode) },
            vocabulary: []))
    return MeetingSession(
        modules: modules,
        archiveFactory: { request in MeetingAudioArchive(systemURL: request.systemAudioURL) },
        clock: { 10 },
        labellingBackend: { _, _ in
            MeetingLabellingBackend(
                makeDiarizer: { ScriptedDiarizer(script: script, seconds: seconds, lagSeconds: 1) },
                makeEmbedder: nil)
        })
}

/// Pushes quarter-second packets over each `(start, end)` span of meeting time (origin 10). Each
/// sample's value encodes its tenth of a second of capture time. Paced so the 32 768-sample STT
/// window mailbox never overflows behind a consumer that reads as fast as it can.
private func pushTimeCoded(_ input: PushSystemInput, spans: [(Double, Double)]) async throws {
    for (start, end) in spans {
        var first = Int((start * 16_000).rounded())
        let last = Int((end * 16_000).rounded())
        while first < last {
            let count = min(4_000, last - first)
            let samples = (first..<(first + count)).map { Float($0 / 1_600) * 1e-4 }
            await input.push(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: samples, startSample: 0),
                    captureStartSeconds: 10 + Double(first) / 16_000,
                    captureEndSeconds: 10 + Double(first + count) / 16_000))
            first += count
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private func tenths(_ samples: [Float]) -> Int {
    Int(((samples.first ?? 0) / 1e-4).rounded())
}

private func collect(_ events: AsyncStream<MeetingEvent>) -> Task<[MeetingEvent], Never> {
    Task {
        var values: [MeetingEvent] = []
        for await event in events { values.append(event) }
        return values
    }
}

/// Re-checks `condition` until it holds or two seconds pass; returns whether it held.
private func waitUntil(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

private func makeReplayArchive(sampleCount: Int) async throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("system.caf")
    let archive = MeetingAudioArchive(systemURL: url)
    try await archive.append(
        AudioChunk(samples: Array(repeating: 0.2, count: sampleCount), startSample: 0), source: .system)
    _ = await archive.finish()
    return url
}

private func collectFinishedEvents(_ stream: AsyncStream<MeetingEvent>) async -> Int {
    var count = 0
    for await event in stream {
        if case .finished = event {
            count += 1
            break
        }
    }
    return count
}

private final class ReplayStartedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var waiter: CheckedContinuation<Void, Never>?

    func mark() {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            started = true
            let waiter = self.waiter
            self.waiter = nil
            return waiter
        }
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            var resumeNow = false
            lock.withLock {
                if started { resumeNow = true } else { waiter = continuation }
            }
            if resumeNow { continuation.resume() }
        }
    }
}

private struct HungReplaySTT: STTEngine {
    let flag: ReplayStartedFlag?
    init(flag: ReplayStartedFlag? = nil) { self.flag = flag }
    let id = ModuleID(rawValue: "hung-replay")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        flag?.mark()
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { _ in }
    }
}

private struct LateReplaySTT: STTEngine {
    let flag: ReplayStartedFlag
    let id = ModuleID(rawValue: "late-replay")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        flag.mark()
        return AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { continuation in
            Task {
                try? await Task.sleep(for: .milliseconds(20))
                continuation.yield(STTResult(text: "late replay", state: .final))
                continuation.finish()
            }
        }
    }
}

private final class StableSystemInput: SystemAudioInput, @unchecked Sendable {
    private var continuation: AsyncThrowingStream<SystemAudioEvent, Error>.Continuation?
    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(16))
        self.continuation = continuation
        continuation.yield(.backend(.screenCaptureKit))
        continuation.yield(
            .packet(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [0.1], startSample: 0), captureStartSeconds: 10,
                    captureEndSeconds: 10.0000625)))
        return stream
    }
    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

private final class NoFrameSystemInput: SystemAudioInput, @unchecked Sendable {
    private var continuation: AsyncThrowingStream<SystemAudioEvent, Error>.Continuation?

    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        self.continuation = continuation
        continuation.yield(.backend(.coreAudioProcessTap))
        return stream
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

private final class NoFrameMicrophone: MeetingMicrophoneInput, @unchecked Sendable {
    private var continuation: AsyncThrowingStream<MeetingCapturePacket, Error>.Continuation?

    func startMeetingCapture(
        device: AudioDeviceSelection
    ) async throws -> AsyncThrowingStream<MeetingCapturePacket, Error> {
        let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        self.continuation = continuation
        return stream
    }

    func stopMeetingCapture() async {
        continuation?.finish()
        continuation = nil
    }
}

private final class EndingMicrophone: MeetingMicrophoneInput, @unchecked Sendable {
    let packet: MeetingCapturePacket
    init(packet: MeetingCapturePacket) { self.packet = packet }
    func startMeetingCapture(device: AudioDeviceSelection) async throws -> AsyncThrowingStream<
        MeetingCapturePacket, Error
    > {
        let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        continuation.yield(packet)
        continuation.finish()
        return stream
    }
    func stopMeetingCapture() async {}
}

private final class FailingSystemInput: SystemAudioInput, @unchecked Sendable {
    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        throw EngineFailure(
            module: .audioInput, kind: .recoverable, code: "scripted-start-failed",
            message: "scripted system start failed")
    }
    func stop() async {}
}

private final class ScriptedSystemInput: SystemAudioInput, @unchecked Sendable {
    private let packets: [MeetingCapturePacket]
    init(packets: [MeetingCapturePacket]? = nil) {
        self.packets =
            packets ?? [
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [0.1, 0.2], startSample: 0), captureStartSeconds: 10,
                    captureEndSeconds: 10.000125)
            ]
    }

    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(16))
        continuation.yield(.backend(.screenCaptureKit))
        for packet in packets { continuation.yield(.packet(packet)) }
        continuation.finish()
        return stream
    }
    func stop() async {}
}

private struct NonCumulativeSTT: STTEngine {
    let id = ModuleID(rawValue: "non-cumulative")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(2)) { continuation in
            Task {
                if case .stream(let stream, _) = audio {
                    for await _ in stream {}
                }
                continuation.yield(STTResult(text: "one", state: .locked))
                continuation.yield(STTResult(text: "two", state: .locked))
                continuation.finish()
            }
        }
    }
}

private struct SilentSTT: STTEngine {
    let id = ModuleID(rawValue: "silent")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(1)) { continuation in
            Task {
                if case .stream(let stream, _) = audio {
                    for await _ in stream {}
                }
                continuation.yield(STTResult(text: "", state: .final))
                continuation.finish()
            }
        }
    }
}

private struct ScriptedSTT: STTEngine {
    let id = ModuleID(rawValue: "scripted")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { continuation in
            Task {
                if case .stream(let stream, _) = audio {
                    for await _ in stream {}
                }
                continuation.yield(STTResult(text: "hello", state: .final))
                continuation.finish()
            }
        }
    }
}

private struct LateSTT: STTEngine {
    let id = ModuleID(rawValue: "late-scripted")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { continuation in
            Task {
                try? await Task.sleep(for: .milliseconds(20))
                continuation.yield(STTResult(text: "late", state: .final))
                continuation.finish()
            }
        }
    }
}

private struct VeryLateSTT: STTEngine {
    let id = ModuleID(rawValue: "very-late-scripted")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { continuation in
            Task {
                try? await Task.sleep(for: .milliseconds(250))
                continuation.yield(STTResult(text: "very late", state: .final))
                continuation.finish()
            }
        }
    }
}

private struct NeverReadingSTT: STTEngine {
    let id = ModuleID(rawValue: "never-reading")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingOldest(16)) { _ in }
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

private actor PushSystemInput: SystemAudioInput {
    private var continuation: AsyncThrowingStream<SystemAudioEvent, Error>.Continuation?

    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream()
        self.continuation = continuation
        return stream
    }

    func push(_ packet: MeetingCapturePacket) {
        continuation?.yield(.packet(packet))
    }

    func stop() async {
        continuation?.finish()
        continuation = nil
    }
}

private actor PushMicrophoneInput: MeetingMicrophoneInput {
    private var continuation: AsyncThrowingStream<MeetingCapturePacket, Error>.Continuation?

    func startMeetingCapture(
        device: AudioDeviceSelection
    ) async throws -> AsyncThrowingStream<MeetingCapturePacket, Error> {
        let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
        self.continuation = continuation
        return stream
    }

    func push(_ packet: MeetingCapturePacket) {
        continuation?.yield(packet)
    }

    func stopMeetingCapture() async {
        continuation?.finish()
        continuation = nil
    }
}
