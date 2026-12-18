import Synchronization
import Testing
import VikyEngineCore

@testable import VikyRustCore

struct DeviceEventLeaseTests {
    private let arbiter: InputArbiter
    private let microphone = ScriptedMicrophone()
    private let source: InputPacketSource

    init() throws {
        arbiter = try InputArbiter()
        source = microphone.makeSource()
    }

    @Test(.timeLimit(.minutes(1)))
    func aBusyRivalNeitherTakesNorReceivesTheHoldersEvents() async throws {
        let holder = try take()
        let held = holder.deviceEvents()
        _ = try await holder.start()

        let rivalInput = try take()
        let waiting = rivalInput.deviceEvents()
        #expect(await startFailure(of: rivalInput)?.code == "input-busy")
        microphone.announce(.deviceLost(desk))
        await rivalInput.stop()
        await holder.stop()

        #expect(await everyEvent(in: held) == [.deviceLost(desk)])
        #expect(await everyEvent(in: waiting).isEmpty)
        #expect(microphone.deviceSubscriptions == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aBusySessionLeavesTheHoldersSessionListening() async throws {
        let holder = try makeSession(on: try take())
        let held = await holder.events()
        await holder.send(.startTurn(origin: .human, transcribe: false))

        let rival = try makeSession(on: try take())
        let refused = await rival.events()
        await rival.send(.startTurn(origin: .human, transcribe: false))
        microphone.announce(.deviceLost(desk))

        #expect(await nextDeviceEvent(in: held) == .deviceLost(desk))
        await rival.shutdown()
        await holder.shutdown()
        let reported = await everyEvent(in: refused)
        #expect(reported.contains { $0.failureCode == "input-busy" })
        #expect(reported.contains { $0.deviceEvent != nil } == false)
        #expect(microphone.deviceSubscriptions == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func eventsFollowTheLeaseToATakeOnTheSameDevice() async throws {
        let first = try take()
        let successor = try take()
        let earlier = first.deviceEvents()
        let later = successor.deviceEvents()

        _ = try await first.start()
        microphone.announce(.devicesChanged)
        await first.stop()
        _ = try await successor.start()
        let stale = first.deviceEvents()
        microphone.announce(.deviceLost(desk))
        await first.stop()
        await successor.stop()

        #expect(await everyEvent(in: earlier) == [.devicesChanged])
        #expect(await everyEvent(in: later) == [.deviceLost(desk)])
        #expect(await everyEvent(in: stale).isEmpty)
        #expect(microphone.deviceSubscriptions == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusedTakeReceivesEventsOnceItHoldsTheMicrophone() async throws {
        let holder = try take()
        let retried = try take()
        let events = retried.deviceEvents()
        _ = try await holder.start()
        #expect(await startFailure(of: retried)?.code == "input-busy")
        await holder.stop()

        _ = try await retried.start()
        microphone.announce(.deviceLost(desk))
        await retried.stop()

        #expect(await everyEvent(in: events) == [.deviceLost(desk)])
    }

    @Test(.timeLimit(.minutes(1)))
    func aLossWhileOpeningWaitsForTheFirstReader() async throws {
        let input = try take()
        microphone.loseWhileOpening(headset)

        _ = try await input.start()
        var events = input.deviceEvents().makeAsyncIterator()

        #expect(await events.next() == .deviceLost(headset))
        await input.stop()
        #expect(await events.next() == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [0, 1])
    func aSessionReportsALossThatPreventsOpening(afterTurns earlierTurns: Int) async throws {
        let session = try makeSession(on: try take())
        let events = await session.events()
        for _ in 0..<earlierTurns {
            await session.send(.startTurn(origin: .human, transcribe: false))
            await session.send(.stopTurn)
        }

        microphone.loseWhileOpening(headset)
        microphone.refuseToOpen(
            EngineFailure(module: .audioInput, kind: .recoverable, code: "mic-denied", message: "denied"))
        await session.send(.startTurn(origin: .human, transcribe: false))

        #expect(await nextDeviceEvent(in: events) == .deviceLost(headset))
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppingWhileOpeningEndsTheEventsAndFreesThemForTheNextTake() async throws {
        let opening = AudioGate()
        let microphone = ScriptedMicrophone(openGate: opening)
        let source = microphone.makeSource()
        let stopped = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
        let events = stopped.deviceEvents()

        async let failure = startFailure(of: stopped)
        await microphone.openEntered.wait()
        async let stopping: Void = stopped.stop()
        while stopped.setPaused(false) { await Task.yield() }
        await opening.open()
        await stopping
        #expect(await failure?.code == "input-start-stopped")
        #expect(await everyEvent(in: events).isEmpty)

        let next = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
        let nextEvents = next.deviceEvents()
        _ = try await next.start()
        microphone.announce(.deviceLost(desk))
        await next.stop()
        #expect(await everyEvent(in: nextEvents) == [.deviceLost(desk)])
    }

    @Test(.timeLimit(.minutes(1)))
    func anArmedMonitorKeepsEventsFromARivalUntilItDisarms() async throws {
        let monitor = try makeMonitor()
        var edges = try await monitor.arm(on: .systemDefault).makeAsyncIterator()
        microphone.send(320, amplitude: 0.5)
        let opened = await nextUtterance(&edges)
        let utterance = try #require(opened)
        let heard = utterance.deviceEvents()

        let dictation = try take()
        let dictated = dictation.deviceEvents()
        #expect(await startFailure(of: dictation)?.code == "input-busy")
        microphone.announce(.deviceLost(desk))
        await monitor.disarm()
        #expect(await everyEvent(in: heard) == [.deviceLost(desk)])

        _ = try await dictation.start()
        let stale = utterance.deviceEvents()
        microphone.announce(.devicesChanged)
        await dictation.stop()
        #expect(await everyEvent(in: dictated) == [.devicesChanged])
        #expect(await everyEvent(in: stale).isEmpty)
        #expect(microphone.deviceSubscriptions == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func aFinishedUtteranceCannotTakeTheNextOnesEvents() async throws {
        let monitor = try makeMonitor()
        var edges = try await monitor.arm(on: .systemDefault).makeAsyncIterator()
        microphone.send(320, amplitude: 0.5)
        let firstOpened = await nextUtterance(&edges)
        let first = try #require(firstOpened)
        let earlier = first.deviceEvents()
        await first.stop()

        microphone.send(320, amplitude: 0.5)
        let secondOpened = await nextUtterance(&edges)
        let second = try #require(secondOpened)
        let later = second.deviceEvents()
        let stale = first.deviceEvents()
        microphone.announce(.deviceLost(desk))
        await monitor.disarm()
        await second.stop()

        #expect(await everyEvent(in: later) == [.deviceLost(desk)])
        #expect(await everyEvent(in: earlier).isEmpty)
        #expect(await everyEvent(in: stale).isEmpty)
        #expect(microphone.deviceSubscriptions == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aLossHeldUntilTheNextUtteranceNeverReachesIt(raisedDuringTheFirst: Bool) async throws {
        let monitor = try makeMonitor()
        var edges = try await monitor.arm(on: .systemDefault).makeAsyncIterator()
        microphone.send(320, amplitude: 0.5)
        let firstOpened = await nextUtterance(&edges)
        let first = try #require(firstOpened)
        let earlier = first.deviceEvents()
        let raisedInFirst = raisedDuringTheFirst ? microphone.holdDelivery(of: .deviceLost(desk)) : nil
        await first.stop()
        let deliverStale = raisedInFirst ?? microphone.holdDelivery(of: .deviceLost(desk))

        microphone.send(320, amplitude: 0.5)
        let secondOpened = await nextUtterance(&edges)
        let second = try #require(secondOpened)
        let later = second.deviceEvents()
        #expect(await second.boundDeviceUID() == desk.id)
        microphone.announce(.devicesChanged)
        deliverStale()
        microphone.announce(.deviceLost(desk))
        await monitor.disarm()
        await second.stop()

        #expect(await everyEvent(in: later) == [.devicesChanged, .deviceLost(desk)])
        #expect(await everyEvent(in: earlier).isEmpty)
        #expect(microphone.deviceSubscriptions == 1)
        #expect(microphone.log == ["open desk", "stop"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aLossHeldPastATakeNeverReachesTheNextTakeOnTheSameInput() async throws {
        let input = try take()
        _ = try await input.start()
        let deliverStale = microphone.holdDelivery(of: .deviceLost(desk))
        await input.stop()

        let later = input.deviceEvents()
        _ = try await input.start()
        deliverStale()
        microphone.announce(.devicesChanged)
        await input.stop()

        #expect(await everyEvent(in: later) == [.devicesChanged])
    }

    @Test(.timeLimit(.minutes(1)))
    func aLossStillInDeliveryWhenTheTakeStopsReachesIt() async throws {
        let delivering = InputPacketSource(
            devices: source.devices,
            observeDevices: { recipient in
                let deliver = recipient()
                return { deliver?(.deviceLost(desk)) }
            },
            route: source.route, select: source.select, stop: source.stop, now: source.now)
        let input = try LeasedAudioInput(arbiter: arbiter, source: delivering, capacitySamples: 16_000)
        let heard = input.deviceEvents()

        _ = try await input.start()
        await input.stop()

        #expect(await everyEvent(in: heard) == [.deviceLost(desk)])
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnleasedInputIsObservedAgainAfterEachOpening() async throws {
        let session = try makeSession(on: UnleasedInput())
        let events = await session.events()
        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.send(.stopTurn)
        await session.send(.startTurn(origin: .human, transcribe: false))

        var reported: AudioDeviceEvent?
        repeat { reported = await nextDeviceEvent(in: events) } while reported == UnleasedInput.event(forOpening: 1)
        #expect(reported == UnleasedInput.event(forOpening: 2))
        await session.shutdown()
    }

    private func take() throws -> LeasedAudioInput {
        try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
    }

    private func makeSession(on input: any AudioInput) throws -> RustSession {
        try RustSession(modules: EngineModules(audio: input))
    }

    private func makeMonitor() throws -> SpeechMonitor {
        try SpeechMonitor(
            arbiter: arbiter, source: source, capacitySamples: 16_000,
            policy: ActivationPolicy(
                speechThresholdDBFS: -40, windowSamples: 160, attackSamples: 320, hangoverSamples: 320))
    }

    private func startFailure(of input: LeasedAudioInput) async -> EngineFailure? {
        do throws(EngineFailure) {
            _ = try await input.start()
            return nil
        } catch {
            return error
        }
    }

    private func nextUtterance(_ edges: inout AsyncStream<SpeechEdge>.Iterator) async -> SpeechUtterance? {
        while let edge = await edges.next() {
            if case .started(let utterance, _) = edge { return utterance }
        }
        return nil
    }
}

private final class UnleasedInput: AudioInput {
    private struct State {
        var openings = 0
        var isOpen = false
        var chunks: AsyncStream<AudioChunk>.Continuation?
        var listener: AsyncStream<AudioDeviceEvent>.Continuation?
    }

    private let state = Mutex(State())

    static func event(forOpening opening: Int) -> AudioDeviceEvent {
        .deviceLost(AudioDevice(id: "opening-\(opening)", name: "Opening \(opening)"))
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }

    func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        let (stream, listener) = AsyncStream<AudioDeviceEvent>.makeStream()
        state.withLock { state in
            state.listener?.finish()
            state.listener = listener
            if state.isOpen { listener.yield(Self.event(forOpening: state.openings)) }
        }
        return stream
    }

    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        let (stream, chunks) = AsyncStream<AudioChunk>.makeStream()
        state.withLock { state in
            state.openings += 1
            state.isOpen = true
            state.chunks = chunks
        }
        return stream
    }

    func stop() async {
        state.withLock { state in
            state.isOpen = false
            state.chunks?.finish()
            state.listener?.finish()
            state.listener = nil
        }
    }

    func push(_ samples: [Float]) async -> Bool { false }
}

private func everyEvent<Event: Sendable>(in events: AsyncStream<Event>) async -> [Event] {
    var read: [Event] = []
    for await event in events { read.append(event) }
    return read
}

private func nextDeviceEvent(in events: AsyncStream<EngineEvent>) async -> AudioDeviceEvent? {
    for await event in events {
        if let reported = event.deviceEvent { return reported }
    }
    return nil
}

extension EngineEvent {
    fileprivate var deviceEvent: AudioDeviceEvent? {
        guard case .inputDeviceEvent(let event) = self else { return nil }
        return event
    }

    fileprivate var failureCode: String? {
        guard case .turnFailed(_, let failure, _) = self else { return nil }
        return failure.code
    }
}
