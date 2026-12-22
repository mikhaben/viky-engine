import Foundation
import Synchronization
import Testing
import VikyEngineAppleAudio
import VikyEngineCore

@testable import VikyRustCore
@testable import VikyRustRecognition

struct SessionReliabilityTests {
    @Test(.timeLimit(.minutes(1)))
    func speechAlreadyBufferedAtOpenReachesTheRecognizerAndHistory() async throws {
        let (feed, packets) = InputPacketSource.Packets.makeStream()
        let source = InputPacketSource(
            devices: { [desk] }, observeDevices: { _ in return {} },
            route: { _ in
                InputPacketSource.Route(deviceUID: desk.id) { _ in
                    packets.yield(
                        TimestampedInputPacket(
                            samples: first, startSample: 0, captureNanoseconds: 0, graphEpoch: 1, deviceUID: desk.id))
                    return feed
                }
            },
            select: { _ in }, stop: { packets.finish() }, now: { 0 })
        let input = try LeasedAudioInput(
            arbiter: InputArbiter(), source: source, capacitySamples: first.count + second.count)
        let session = try RustSession(
            modules: EngineModules(audio: input, stt: ScriptedSTT(.countsSamples)), policy: recordingPolicy())
        let events = await session.events()
        await session.send(.startTurn(origin: .human, transcribe: true))
        packets.yield(
            TimestampedInputPacket(
                samples: second, startSample: Int64(first.count),
                captureNanoseconds: UInt64(first.count) * sampleNanoseconds, graphEpoch: 1, deviceUID: desk.id))
        await session.send(.stopTurn)
        let transcript = await trace(of: events, through: "idle")
        #expect(transcript.contains("completed 1 \(first.count + second.count)"))
        #expect(await session.takeAudio(for: 1) == first + second)
        #expect(input.captureOutcome == CaptureOutcome())
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownEndsTheTurnWhileTheInputIsStillOpening() async throws {
        let opening = Gate()
        let input = ScriptedInput(startGates: [opening])
        let stt = ScriptedSTT(.countsSamples)
        let session = try RustSession(modules: EngineModules(audio: input, stt: stt), policy: recordingPolicy())
        let events = await session.events()

        async let starting: Void = session.send(.startTurn(origin: .human, transcribe: true))
        await input.startEntered.wait()
        await session.shutdown()

        #expect(await trace(of: events) == ["started 1", "capturing", "cancelled 1", "idle"])
        #expect(await input.log == ["start"])
        #expect(stt.callCount == 0)

        await opening.open()
        await starting
        #expect(await input.log == ["start", "stop"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aTurnAfterACancelledOpeningWaitsForTheInputToClose() async throws {
        let opening = Gate()
        let input = ScriptedInput(startGates: [opening])
        let session = try RustSession(modules: EngineModules(audio: input), policy: recordingPolicy())
        let events = await session.events()

        async let starting: Void = session.send(.startTurn(origin: .human, transcribe: false))
        await input.startEntered.wait()
        await session.send(.cancelTurn(reason: .user))
        #expect(await trace(of: events, through: "idle") == ["started 1", "capturing", "cancelled 1", "idle"])

        await opening.open()
        await starting
        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.pushAudio(first)
        await session.send(.stopTurn)

        #expect(await session.takeAudio(for: 2) == first)
        #expect(await input.log == ["start", "stop", "start", "stop"])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownEndsTheEventsWhileTheInputIsStillClosing() async throws {
        let closing = Gate()
        let input = ScriptedInput(stopGate: closing)
        let session = try RustSession(modules: EngineModules(audio: input), policy: recordingPolicy())
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: false))
        async let shutdown: Void = session.shutdown()
        #expect(await trace(of: events) == ["started 1", "capturing", "cancelled 1", "idle"])

        await closing.open()
        await shutdown
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownDoesNotWaitForAStalledRecognizer() async throws {
        let session = try RustSession(
            modules: EngineModules(audio: ScriptedInput(), stt: ScriptedSTT(.neverReads)), policy: recordingPolicy())
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: true))
        await session.pushAudio(first)
        await session.send(.stopTurn)
        await session.shutdown()

        #expect(
            await trace(of: events) == [
                "started 1", "capturing", "level", "transcribing", "cancelled 1", "idle",
            ])
        #expect(await session.takeAudio(for: 1) == first)
    }

    @Test(.timeLimit(.minutes(1)))
    func aProviderErrorIsReportedWithoutTheRequestItCarries() async throws {
        let keyedURL = try #require(URL(string: "https://127.0.0.1/listen?key=planted-fake-key"))
        let error = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: keyedURL])
        let session = try RustSession(
            modules: EngineModules(audio: ScriptedInput(), stt: ScriptedSTT(.fails(error))), policy: recordingPolicy())
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: true))
        await session.pushAudio(first)
        await session.send(.stopTurn)

        let failure = await turnFailure(in: events)
        #expect(failure?.code == "stt-failed")
        #expect(failure?.underlying == "NSURLErrorDomain -1001")
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: CaptureEnd.allCases)
    func audioQueuedAtTheEndOfCaptureReachesTheRecognizerAndTheTake(_ end: CaptureEnd) async throws {
        let closing = Gate()
        let ceiling = Gate()
        let input = ScriptedInput(stopGate: closing, tail: third)
        var policy = recordingPolicy()
        policy.maxTakeSeconds = 60
        let session = try RustSession(
            modules: EngineModules(audio: input, stt: ScriptedSTT(.countsSamples)), policy: policy,
            budget: SessionBudget(), sleep: { _ in await ceiling.wait() })
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: true))
        await session.pushAudio(first)
        async let ending: Void = end == .stop ? session.send(.stopTurn) : ceiling.open()
        await input.stopEntered.wait()
        await session.pushAudio(second)
        await closing.open()
        await ending

        #expect(
            await trace(of: events, through: "idle") == [
                "started 1", "capturing", "level", "level", "level", "transcribing", "completed 1 14400", "idle",
            ])
        #expect(await session.takeAudio(for: 1) == first + second + third)
        await ceiling.open()
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func anInputFailureWhileStoppingFailsTheTurnAndKeepsItsTail() async throws {
        let lost = EngineFailure(
            module: .audioInput, kind: .recoverable, code: "input-device-lost", message: "Synthetic loss")
        let input = ScriptedInput(tail: second, captureFailure: lost)
        let session = try RustSession(modules: EngineModules(audio: input), policy: recordingPolicy())
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.pushAudio(first)
        await session.send(.stopTurn)
        await session.shutdown()

        #expect(
            await trace(of: events) == [
                "started 1", "capturing", "level", "level", "failed 1 input-device-lost", "idle",
            ])
        #expect(await session.takeAudio(for: 1) == first + second)
    }

    @Test(.timeLimit(.minutes(1)))
    func audioOverTheSampleBudgetFailsTheTurnAndKeepsTheAdmittedPrefix() async throws {
        let budget = SampleBudget(limit: first.count + second.count)
        let session = try RustSession(
            modules: EngineModules(audio: ScriptedInput()), policy: recordingPolicy(),
            budget: SessionBudget(samples: budget))
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: false))
        for chunk in [first, second, third] { await session.pushAudio(chunk) }

        #expect(
            await turnFailure(in: events)
                == EngineFailure(
                    module: .audioInput, kind: .recoverable, code: "input-audio-overflow",
                    message: "max_buffered_samples=9600, buffered_samples=9600, asked_samples=4800"))
        #expect(await session.takeAudio(for: 1) == first + second)
        #expect(budget.used == 9_600)

        await session.send(.startTurn(origin: .human, transcribe: false))
        #expect(budget.used == 0)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func sessionsSharingABudgetCountEachOthersRetainedAudio() async throws {
        let process = SampleBudget(limit: 9_600)
        let earlier = try RustSession(
            modules: EngineModules(audio: ScriptedInput()), policy: recordingPolicy(),
            budget: SessionBudget(samples: process.within(limit: 9_600)))
        await earlier.send(.startTurn(origin: .human, transcribe: false))
        await earlier.pushAudio(first)
        await earlier.send(.stopTurn)
        #expect(process.used == 4_800)

        let later = try RustSession(
            modules: EngineModules(audio: ScriptedInput()), policy: recordingPolicy(),
            budget: SessionBudget(samples: process.within(limit: 9_600)))
        let events = await later.events()
        await later.send(.startTurn(origin: .human, transcribe: false))
        for chunk in [second, third] { await later.pushAudio(chunk) }

        #expect(await turnFailure(in: events)?.code == "input-audio-overflow")
        #expect(await later.takeAudio(for: 1) == second)
        #expect(await earlier.takeAudio(for: 1) == first)
        await later.shutdown()
        await earlier.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aStalledRecognizerLosesItsBacklogBeforeTheRecordingDoes() async throws {
        let budget = SampleBudget(limit: 19_200)
        let session = try RustSession(
            modules: EngineModules(audio: ScriptedInput(), stt: ScriptedSTT(.neverReads)), policy: recordingPolicy(),
            budget: SessionBudget(samples: budget))
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: true))
        for chunk in [first, second, third] { await session.pushAudio(chunk) }
        await session.send(.stopTurn)

        let failure = await turnFailure(in: events)
        #expect(failure?.module == .stt)
        #expect(failure?.code == "stt-audio-overflow")
        #expect(await session.takeAudio(for: 1) == first + second + third)
        #expect(budget.used == 14_400)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aStalledSubscriberStillReceivesTheTerminalOfTheLiveTurn() async throws {
        let session = try RustSession(
            modules: EngineModules(audio: ScriptedInput()), policy: recordingPolicy(),
            budget: SessionBudget(eventsPerSubscriber: 2))
        let stalled = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.pushAudio(first)
        await session.send(.stopTurn)
        #expect(
            await trace(of: stalled) == [
                "started 1", "capturing", "level", "error event-subscriber-overflow", "completed 1 ",
            ])

        let resubscribed = await session.events()
        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.shutdown()
        #expect(
            await trace(of: resubscribed) == [
                "started 2", "capturing", "cancelled 2", "error event-subscriber-overflow",
            ])
    }

    @Test(.timeLimit(.minutes(1)), arguments: SpeechEnding.allCases)
    func aStalledSubscriberStillReceivesTheEndOfTheSpeechItSawStart(_ ending: SpeechEnding) async throws {
        let voice = HeldVoice()
        let session = try speakingSession(voice, eventsPerSubscriber: 1)
        let stalled = await session.events()

        await session.speak("first", as: "r1")
        await session.speak("second", as: "r2", mode: .enqueue)
        await session.send(.cancelSpeech(request: "r2"))
        switch ending {
        case .finished: voice.finish("first")
        case .failed: voice.finish("first", throwing: voiceFailure(.recoverable))
        case .fatal: voice.finish("first", throwing: voiceFailure(.fatal))
        case .cancelled: await session.send(.cancelSpeech(request: "r1"))
        case .interrupted: await session.speak("third", as: "r3")
        case .shutdown: await session.shutdown()
        }

        let received = await milestones(all(stalled))
        #expect(received == ["r1 started", "engine event-subscriber-overflow", ending.terminal])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func equivalentRequestIDsPreserveTheOriginalSpeechTerminal() async throws {
        let session = try speakingSession(HeldVoice(), eventsPerSubscriber: 1)
        var limited = mixedPolicy()
        limited.speechQueueLimit = 1
        await session.send(.configure(limited))
        let stalled = await session.events()
        await session.speak("first", as: "\u{e9}")
        await session.speak("waiting", as: "other", mode: .enqueue)
        await session.speak("duplicate", as: "e\u{301}", mode: .enqueue)
        await session.shutdown()
        let received = await milestones(all(stalled))
        #expect(received == ["é started", "engine event-subscriber-overflow", "é cancelled"])
    }

    @Test(.timeLimit(.minutes(1)))
    func equivalentRequestIDsCancelTheOriginalSpeech() async throws {
        let voice = HeldVoice()
        let graph = DuplexGraph()
        let session = try RustSpeechSession(output: graph.output)
        let request = TTSRequest(id: "e\u{301}", text: "first")
        let ticket = try await session.speak(request, using: .engine(voice))
        await session.cancel("\u{e9}")
        voice.finish("first")
        #expect(await ticket.ended().reason == .cancelled)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: OverlapEnding.allCases)
    func aStalledSubscriberReceivesOneTerminalForTheTurnAndOneForTheSpeech(_ ending: OverlapEnding) async throws {
        let voice = HeldVoice()
        let session = try speakingSession(voice, eventsPerSubscriber: 3)
        let stalled = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.speak("first", as: "r1")
        switch ending {
        case .turnFirst:
            await session.send(.cancelTurn(reason: .user))
            await session.send(.startTurn(origin: .human, transcribe: false))
            await session.send(.cancelTurn(reason: .user))
            await session.send(.cancelSpeech(request: "r1"))
            await session.speak("second", as: "r2")
            await session.shutdown()
        case .speechFirst:
            await session.send(.cancelSpeech(request: "r1"))
            await session.speak("second", as: "r2")
            await session.send(.cancelSpeech(request: "r2"))
            await session.send(.cancelTurn(reason: .user))
            await session.send(.startTurn(origin: .human, transcribe: false))
            await session.shutdown()
        case .fatal: voice.finish("first", throwing: voiceFailure(.fatal))
        case .shutdown: await session.shutdown()
        }

        let received = await milestones(all(stalled))
        #expect(
            received == ["turn 1 started", "r1 started", "engine event-subscriber-overflow"] + ending.terminals)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aSubscriberThatJoinedMidSpeechOverflowsWithOnlyTheTerminalOfTheLiveTurn() async throws {
        let session = try speakingSession(HeldVoice(), eventsPerSubscriber: 8)
        var listener = await MixedListener(session)
        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.speak("first", as: "r1")
        _ = await listener.read(through: "level playback")

        let late = await session.events()
        let queued = (2...10).map { "r\($0)" }
        for request in queued {
            await session.speak(request, as: TTSRequestID(rawValue: request), mode: .enqueue)
            await session.send(.cancelSpeech(request: TTSRequestID(rawValue: request)))
        }
        await session.send(.cancelSpeech(request: "r1"))
        await session.shutdown()

        let received = await milestones(all(late))
        #expect(
            received == queued.map { "\($0) cancelled" } + ["engine event-subscriber-overflow", "turn 1 cancelled"])
    }

    @Test func aBridgeFromTheEarlierRevisionIsRefusedByNameBeforeUse() {
        let session = #expect(throws: EngineFailure.self) {
            try BridgeSession(
                hasAudioInput: true, hasAudioOutput: true, stt: nil, hasTTS: true, policy: SessionPolicy(),
                abiRevision: 1)
        }
        let audio = #expect(throws: EngineFailure.self) { try requireAudioBridge(abiRevision: 1) }
        #expect([session?.code, audio?.code] == ["bridge-abi-mismatch", "bridge-abi-mismatch"])
        #expect([session?.kind, audio?.kind] == [.fatal, .fatal])
    }

    @Test(.timeLimit(.minutes(1)))
    func aPoisonedReducerKeepsTheAdmittedPrefixAndReleasesTheInput() async throws {
        let policy = recordingPolicy()
        let input = ScriptedInput(tail: second)
        let bridge = try BridgeSession(hasAudioInput: true, stt: nil, policy: policy)
        let poison = EngineFailure(
            module: .session, kind: .fatal, code: "session-poisoned", message: "Synthetic poison")
        let session = try RustSession(
            modules: EngineModules(audio: input), policy: policy, budget: SessionBudget(), sleep: { _ in },
            reduce: { input, nanoseconds in
                guard case .stopTurn = input else { return bridge.step(input, atNanoseconds: nanoseconds) }
                return [
                    .retainTake(1),
                    .emit(.turnFailed(turn: 1, failure: poison, timing: TurnTiming())),
                    .emit(.engineError(failure: poison)),
                    .emit(.sessionState(.error)),
                    .releaseModules,
                    .finishEvents,
                ]
            })
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.pushAudio(first)
        await session.send(.stopTurn)

        #expect(
            await trace(of: events) == [
                "started 1", "capturing", "level", "level", "failed 1 session-poisoned", "error session-poisoned",
                "error",
            ])
        #expect(await session.takeAudio(for: 1) == first + second)
        #expect(await input.log == ["start", "stop"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func recognitionStartsWhileAudioHardwareIsStillClosing(finishesBeforeClose: Bool) async throws {
        let arbiter = try InputArbiter()
        let closeGate = Gate()
        let sttStarted = Gate()
        let sttRelease = Gate()
        let sttFinished = Gate()
        let (feed, packets) = InputPacketSource.Packets.makeStream()
        let source = InputPacketSource(
            devices: { [desk] }, observeDevices: { _ in return {} },
            route: { _ in InputPacketSource.Route(deviceUID: desk.id) { _ in feed } },
            select: { _ in },
            stop: {
                packets.finish()
                await closeGate.wait()
            },
            now: { 0 })
        let input = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
        let stt = BatchGateSTT(
            started: sttStarted, release: finishesBeforeClose ? nil : sttRelease, finished: sttFinished)
        let session = try RustSession(modules: EngineModules(audio: input, stt: stt), policy: recordingPolicy())
        let events = await session.events()
        let collected = Mutex<[String]>([])
        let collector = Task {
            for await event in events { collected.withLock { $0.append(describe(event)) } }
        }

        await session.send(.startTurn(origin: .human, transcribe: true))
        packets.yield(
            TimestampedInputPacket(
                samples: first, startSample: 0, captureNanoseconds: 0, graphEpoch: 1, deviceUID: desk.id))
        while !collected.withLock({ $0.contains("level") }) { await Task.yield() }

        async let stopping: Void = session.send(.stopTurn)
        await sttStarted.wait()
        if finishesBeforeClose { await sttFinished.wait() }

        let rival = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
        let busyError = await #expect(throws: EngineFailure.self) { _ = try await rival.start() }
        #expect(busyError?.code == "input-busy")
        let beforeClose = collected.withLock { $0 }
        #expect(beforeClose == ["started 1", "capturing", "level"])

        await closeGate.open()
        await stopping
        if !finishesBeforeClose {
            while !collected.withLock({ $0.contains("transcribing") }) { await Task.yield() }
            await sttRelease.open()
        }
        while !collected.withLock({ $0.contains("idle") }) { await Task.yield() }

        #expect(
            collected.withLock { $0 } == [
                "started 1", "capturing", "level", "transcribing", "completed 1 \(first.count)", "idle",
            ])
        let next = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
        _ = try await next.start()
        await next.stop()
        await session.shutdown()
        await collector.value
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingDuringASlowCloseCancelsOverlappedRecognitionWithoutEmittingTranscribing() async throws {
        let arbiter = try InputArbiter()
        let closeGate = Gate()
        let sttStarted = Gate()
        let sttCancelled = Gate()
        let (feed, packets) = InputPacketSource.Packets.makeStream()
        let source = InputPacketSource(
            devices: { [desk] }, observeDevices: { _ in return {} },
            route: { _ in InputPacketSource.Route(deviceUID: desk.id) { _ in feed } },
            select: { _ in },
            stop: {
                packets.finish()
                await closeGate.wait()
            },
            now: { 0 })
        let input = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
        let stt = BatchGateSTT(started: sttStarted, release: Gate(), cancelled: sttCancelled)
        let session = try RustSession(modules: EngineModules(audio: input, stt: stt), policy: recordingPolicy())
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: true))
        packets.yield(
            TimestampedInputPacket(
                samples: first, startSample: 0, captureNanoseconds: 0, graphEpoch: 1, deviceUID: desk.id))

        async let stopping: Void = session.send(.stopTurn)
        await sttStarted.wait()
        async let cancelling: Void = session.send(.cancelTurn(reason: .user))
        await sttCancelled.wait()
        await closeGate.open()
        await stopping
        await cancelling

        #expect(await trace(of: events, through: "idle") == ["started 1", "capturing", "level", "cancelled 1", "idle"])
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: OverlappedCloseOutcome.allCases, [true, false])
    func overlappedCloseOutcomesMatchPreOverlapContractWithAndWithoutCancel(
        outcome: OverlappedCloseOutcome, cancelBeforeClose: Bool
    ) async throws {
        let arbiter = try InputArbiter()
        let closeGate = Gate()
        let sttStarted = Gate()
        let sttFinished = Gate()
        let (feed, packets) = InputPacketSource.Packets.makeStream()
        let source = InputPacketSource(
            devices: { [desk] }, observeDevices: { _ in return {} },
            route: { _ in InputPacketSource.Route(deviceUID: desk.id) { _ in feed } },
            select: { _ in },
            stop: {
                packets.finish()
                await closeGate.wait()
            },
            now: { 0 })
        let input = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
        let stt = ImmediateOutcomeSTT(outcome: outcome, started: sttStarted, finished: sttFinished)
        var policy = recordingPolicy()
        if outcome == .timeout { policy.sttTimeoutSeconds = 0.05 }
        let session = try RustSession(
            modules: EngineModules(audio: input, stt: stt), policy: policy, budget: SessionBudget(),
            sleep: { _ in })
        let events = await session.events()

        await session.send(.startTurn(origin: .human, transcribe: true))
        packets.yield(
            TimestampedInputPacket(
                samples: first, startSample: 0, captureNanoseconds: 0, graphEpoch: 1, deviceUID: desk.id))

        async let stopping: Void = session.send(.stopTurn)
        await sttStarted.wait()
        if outcome != .timeout {
            await sttFinished.wait()
            try? await Task.sleep(for: .milliseconds(25))
        }

        if cancelBeforeClose {
            async let cancelling: Void = session.send(.cancelTurn(reason: .user))
            try? await Task.sleep(for: .milliseconds(10))
            await closeGate.open()
            await stopping
            await cancelling
            #expect(
                await trace(of: events, through: "idle") == [
                    "started 1", "capturing", "level", "cancelled 1", "idle",
                ])
        } else {
            await closeGate.open()
            await stopping
            #expect(
                await trace(of: events, through: "idle") == [
                    "started 1", "capturing", "level", "transcribing", outcome.expectedEvent, "idle",
                ])
        }
        await session.shutdown()
    }
}

enum OverlappedCloseOutcome: CaseIterable, Sendable {
    case immediateFailure
    case finalText
    case emptyText
    case noFinal
    case timeout

    var expectedEvent: String {
        switch self {
        case .immediateFailure: "failed 1 stt-failed"
        case .finalText: "completed 1 hello"
        case .emptyText: "completed 1 "
        case .noFinal: "failed 1 stt-no-final"
        case .timeout: "failed 1 stt-timeout"
        }
    }
}

enum CaptureEnd: CaseIterable, Sendable {
    case stop, ceiling
}

enum SpeechEnding: CaseIterable, Sendable {
    case finished, failed, fatal, cancelled, interrupted, shutdown

    var terminal: String {
        switch self {
        case .finished: "r1 finished"
        case .failed, .fatal: "r1 failed voice-lost"
        case .cancelled, .interrupted, .shutdown: "r1 cancelled"
        }
    }
}

enum OverlapEnding: CaseIterable, Sendable {
    case turnFirst, speechFirst, fatal, shutdown

    var terminals: [String] {
        switch self {
        case .turnFirst, .shutdown: ["turn 1 cancelled", "r1 cancelled"]
        case .speechFirst: ["r1 cancelled", "turn 1 cancelled"]
        case .fatal: ["r1 failed voice-lost", "turn 1 failed voice-lost"]
        }
    }
}

private let first = [Float](repeating: 0.5, count: 4_800)
private let second = [Float](repeating: 0.25, count: 4_800)
private let third = [Float](repeating: -0.5, count: 4_800)

private func recordingPolicy() -> SessionPolicy {
    var policy = SessionPolicy()
    policy.retainTakeAudio = true
    policy.maxTakeSeconds = 0
    policy.sttTimeoutSeconds = 0
    return policy
}

private func speakingSession(_ voice: HeldVoice, eventsPerSubscriber: Int) throws(EngineFailure) -> RustSession {
    let graph = DuplexGraph()
    return try RustSession(
        modules: EngineModules(audio: graph.input, tts: voice, audioOutput: graph.output), policy: recordingPolicy(),
        budget: SessionBudget(eventsPerSubscriber: eventsPerSubscriber))
}

private func voiceFailure(_ kind: EngineFailure.Kind) -> EngineFailure {
    EngineFailure(module: .tts, kind: kind, code: "voice-lost", message: "Synthetic voice failure")
}

private func all(_ events: AsyncStream<EngineEvent>) async -> [EngineEvent] {
    await events.reduce(into: []) { $0.append($1) }
}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor ScriptedInput: CaptureOutcomeReporting {
    nonisolated let captureFailure: EngineFailure?
    nonisolated let startEntered = Gate()
    nonisolated let stopEntered = Gate()
    private(set) var log: [String] = []

    private var startGates: [Gate]
    private let stopGate: Gate?
    private let tail: [Float]
    private var sink: AsyncStream<AudioChunk>.Continuation?
    private var nextSample: Int64 = 0

    init(
        startGates: [Gate] = [], stopGate: Gate? = nil, tail: [Float] = [], captureFailure: EngineFailure? = nil
    ) {
        self.startGates = startGates
        self.stopGate = stopGate
        self.tail = tail
        self.captureFailure = captureFailure
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }

    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        log.append("start")
        await startEntered.open()
        if !startGates.isEmpty { await startGates.removeFirst().wait() }
        let (stream, sink) = AsyncStream<AudioChunk>.makeStream()
        self.sink = sink
        return stream
    }

    func stop() async {
        log.append("stop")
        await stopEntered.open()
        await stopGate?.wait()
        if !tail.isEmpty { _ = await push(tail) }
        sink?.finish()
        sink = nil
    }

    func push(_ samples: [Float]) async -> Bool {
        sink?.yield(AudioChunk(samples: samples, startSample: nextSample))
        nextSample += Int64(samples.count)
        return true
    }
}

private final class ScriptedSTT: STTEngine {
    enum Behavior {
        case countsSamples
        case neverReads
        case fails(URLError)
    }

    let id = ModuleID(rawValue: "scripted-stt")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    private let behavior: Behavior
    private let calls = Mutex<[AsyncThrowingStream<STTResult, Error>.Continuation]>([])

    init(_ behavior: Behavior) {
        self.behavior = behavior
    }

    var callCount: Int { calls.withLock { $0.count } }

    func isAvailable() async -> Bool { true }

    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let (results, continuation) = AsyncThrowingStream<STTResult, Error>.makeStream()
        calls.withLock { $0.append(continuation) }
        switch behavior {
        case .countsSamples:
            guard case .stream(let chunks, _) = audio else { return results }
            Task {
                var count = 0
                for await chunk in chunks { count += chunk.count }
                continuation.yield(STTResult(text: "\(count)", state: .final))
                continuation.finish()
            }
        case .neverReads:
            break
        case .fails(let error):
            continuation.finish(throwing: error)
        }
        return results
    }
}

private final class BatchGateSTT: STTEngine {
    let id = ModuleID(rawValue: "batch-gate-stt")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    private let started: Gate
    private let release: Gate?
    private let finished: Gate?
    private let cancelled: Gate?

    init(started: Gate, release: Gate? = nil, finished: Gate? = nil, cancelled: Gate? = nil) {
        self.started = started
        self.release = release
        self.finished = finished
        self.cancelled = cancelled
    }

    func isAvailable() async -> Bool { true }

    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let count = if case .samples(let samples, _) = audio { samples.count } else { 0 }
        let (started, release, finished, cancelled) = (started, release, finished, cancelled)
        return AsyncThrowingStream { continuation in
            let task = Task {
                await started.open()
                if let release {
                    await withTaskCancellationHandler {
                        await release.wait()
                    } onCancel: {
                        Task {
                            await cancelled?.open()
                            await release.open()
                        }
                    }
                }
                if Task.isCancelled {
                    await cancelled?.open()
                    continuation.finish(throwing: CancellationError())
                    return
                }
                continuation.yield(STTResult(text: "\(count)", state: .final))
                continuation.finish()
                await finished?.open()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private final class ImmediateOutcomeSTT: STTEngine {
    let id = ModuleID(rawValue: "immediate-outcome-stt")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    private let outcome: OverlappedCloseOutcome
    private let started: Gate
    private let finished: Gate

    init(outcome: OverlappedCloseOutcome, started: Gate, finished: Gate) {
        self.outcome = outcome
        self.started = started
        self.finished = finished
    }

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let (outcome, started, finished) = (outcome, started, finished)
        return AsyncThrowingStream { continuation in
            let task = Task {
                await started.open()
                switch outcome {
                case .immediateFailure:
                    continuation.finish(throwing: URLError(.notConnectedToInternet))
                    await finished.open()
                case .finalText:
                    continuation.yield(STTResult(text: "hello", state: .final))
                    continuation.finish()
                    await finished.open()
                case .emptyText:
                    continuation.yield(STTResult(text: "", state: .final))
                    continuation.finish()
                    await finished.open()
                case .noFinal:
                    continuation.finish()
                    await finished.open()
                case .timeout:
                    try? await Task.sleep(for: .seconds(60))
                    continuation.finish(throwing: CancellationError())
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private func trace(of events: AsyncStream<EngineEvent>, through end: String? = nil) async -> [String] {
    var lines: [String] = []
    for await event in events {
        let line = describe(event)
        lines.append(line)
        if line == end { break }
    }
    return lines
}

private func turnFailure(in events: AsyncStream<EngineEvent>) async -> EngineFailure? {
    for await event in events {
        if case .turnFailed(_, let failure, _) = event { return failure }
    }
    return nil
}

private func describe(_ event: EngineEvent) -> String {
    switch event {
    case .sessionState(let state): state.rawValue
    case .audioLevel: "level"
    case .turnStarted(let turn, _): "started \(turn.rawValue)"
    case .turnCompleted(let turn, let transcript, _): "completed \(turn.rawValue) \(transcript.text)"
    case .turnFailed(let turn, let failure, _): "failed \(turn.rawValue) \(failure.code)"
    case .turnCancelled(let turn, _, _): "cancelled \(turn.rawValue)"
    case .engineError(let failure): "error \(failure.code)"
    default: "unexpected \(event)"
    }
}
