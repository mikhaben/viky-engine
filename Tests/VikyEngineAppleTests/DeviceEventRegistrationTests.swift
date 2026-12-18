import CoreAudio
import Dispatch
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

private let mic = AudioDevice(id: "mic", name: "Mic")
private let missingPin = AudioDevice(id: "missing", name: "missing")
private let missingSelection = AudioDeviceSelection.device(uid: missingPin.id, modelID: nil)
private let refusal = EngineFailure(
    module: .audioInput, kind: .recoverable, code: "test-open-refused", message: "the microphone did not open")

@Suite("Device event registration", .timeLimit(.minutes(1)))
struct DeviceEventRegistrationTests {
    enum HandlerAction: CaseIterable, Sendable {
        case cancel, replace, release
    }

    enum Ending: CaseIterable, Sendable {
        case cancel, stop, replace, release
    }

    private let deviceList = ScriptedDeviceList()

    @Test("a refused default listener cannot keep delivering changes to a pinned graph")
    func refusedDefaultListener() throws {
        let token = Mutex<UInt?>(nil)
        let changed = Mutex(false)
        let source = DeviceListSource(
            devices: { [] },
            addListener: { value in
                token.withLock { $0 = value }
                return kAudioHardwareUnspecifiedError
            },
            removeListener: { _ in
                Issue.record("An unregistered listener cannot be removed")
                return noErr
            })
        let observation = DefaultInputObservation(source: source) { changed.withLock { $0 = true } }
        do {
            try observation.requireInstallation()
            Issue.record("A pin cannot follow System Default without an active listener")
        } catch {
            #expect(error.kind == .recoverable)
            #expect(error.code == "input-device-changed")
        }
        let refused = try #require(token.withLock { $0 })
        DeviceEventRegistration.receiveCallback(for: refused)
        #expect(!changed.withLock { $0 })
        withExtendedLifetime(observation) {}
    }

    @Test(
        "releasing an input that never started retires its listener, even when CoreAudio keeps it",
        arguments: [noErr, kAudioHardwareUnspecifiedError])
    func releaseWithoutStart(removalStatus: OSStatus) throws {
        deviceList.answerRemovals(with: removalStatus)
        let received = EventLog()
        let (token, cancel) = try observeOnceThenRelease(received)
        #expect(deviceList.removals == [token])

        deviceList.notify(token)
        cancel()
        cancel()

        #expect(received.events == [.devicesChanged])
        #expect(deviceList.removals == [token])
    }

    @Test("releasing an input finishes its event stream")
    func releaseFinishesStream() async {
        let events = AppleAudioInput(permission: {}, deviceList: deviceList.source).deviceEvents()
        var received: [AudioDeviceEvent] = []
        for await event in events { received.append(event) }
        #expect(received.isEmpty)
        #expect(deviceList.listening.isEmpty)
    }

    @Test("a replaced observer hears nothing from its late callback, and the new one hears its own")
    func replacement() throws {
        let input = AppleAudioInput(permission: {}, deviceList: deviceList.source)
        let first = EventLog()
        let second = EventLog()
        let cancelFirst = input.observeDeviceEvents { return { first.append($0) } }
        let firstToken = try #require(deviceList.listening.first)
        let cancelSecond = input.observeDeviceEvents { return { second.append($0) } }
        let secondToken = try #require(deviceList.listening.subtracting([firstToken]).first)
        #expect(deviceList.listening == [secondToken])

        cancelFirst()
        deviceList.notify(firstToken)
        deviceList.notify(secondToken)
        #expect(first.events.isEmpty)
        #expect(second.events == [.devicesChanged])

        cancelSecond()
        deviceList.notify(secondToken)
        #expect(second.events == [.devicesChanged])
        #expect(deviceList.removals == [firstToken, secondToken])
        withExtendedLifetime(input) {}
    }

    @Test("a handler can end its own observation without deadlocking", arguments: HandlerAction.allCases)
    func endingInsideHandler(action: HandlerAction) throws {
        let input = Mutex<AppleAudioInput?>(AppleAudioInput(permission: {}, deviceList: deviceList.source))
        let cancellation = Mutex<(@Sendable () -> Void)?>(nil)
        let received = EventLog()
        let cancel = input.withLock { $0 }?.observeDeviceEvents {
            return { event in
                received.append(event)
                switch action {
                case .cancel:
                    let cancel = cancellation.withLock { $0 }
                    cancel?()
                case .replace:
                    let current = input.withLock { $0 }
                    _ = current?.observeDeviceEvents { nil }
                case .release:
                    _ = input.withLock { $0.take() }
                }
            }
        }
        cancellation.withLock { $0 = cancel }
        let token = try #require(deviceList.listening.first)

        deviceList.notify(token)
        deviceList.notify(token)

        #expect(received.events == [.devicesChanged])
        #expect(deviceList.removals == [token])
        _ = input.withLock { $0.take() }
    }

    @Test("cancelling from another thread waits for a delivery in progress")
    func cancelDrainsDelivery() async throws {
        let input = AppleAudioInput(permission: {}, deviceList: deviceList.source)
        let order = Mutex<[String]>([])
        let cancel = input.observeDeviceEvents {
            return { _ in order.withLock { $0.append("delivered") } }
        }
        let token = try #require(deviceList.listening.first)
        let lookup = AsyncStream<Void>.makeStream()
        let listenerRemoved = DispatchSemaphore(value: 0)
        deviceList.duringLookup {
            lookup.continuation.finish()
            listenerRemoved.wait()
        }
        deviceList.afterRemoval { listenerRemoved.signal() }

        DispatchQueue.global().async { [deviceList] in deviceList.notify(token) }
        for await _ in lookup.stream {}
        await withCheckedContinuation { (cancelled: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                cancel()
                order.withLock { $0.append("cancelled") }
                cancelled.resume()
            }
        }

        #expect(order.withLock { $0 } == ["delivered", "cancelled"])
        withExtendedLifetime(input) {}
    }

    @Test(
        "cancelling waits for a delivery even when another caller is already ending the observation",
        arguments: Ending.allCases)
    func cancelJoinsEnding(ending: Ending) async throws {
        let input = Mutex<AppleAudioInput?>(AppleAudioInput(permission: {}, deviceList: deviceList.source))
        let order = Mutex<[String]>([])
        let cancel = input.withLock { $0 }?.observeDeviceEvents {
            return { _ in order.withLock { $0.append("delivered") } }
        }
        let token = try #require(deviceList.listening.first)
        let lookup = AsyncStream<Void>.makeStream()
        let listenerRemoved = AsyncStream<Void>.makeStream()
        let resumeLookup = DispatchSemaphore(value: 0)
        deviceList.duringLookup {
            lookup.continuation.finish()
            resumeLookup.wait()
        }
        deviceList.afterRemoval { listenerRemoved.continuation.finish() }

        let delivering = BackgroundCall { [deviceList] in deviceList.notify(token) }
        for await _ in lookup.stream {}
        let end = BackgroundCall {
            switch ending {
            case .cancel: cancel?()
            case .stop: Task { await input.withLock { $0 }?.stop() }
            case .replace: _ = input.withLock { $0 }?.observeDeviceEvents { nil }
            case .release: _ = input.withLock { $0.take() }
            }
        }
        for await _ in listenerRemoved.stream {}
        let cancelling = BackgroundCall {
            cancel?()
            order.withLock { $0.append("cancelled") }
        }

        #expect(try await cancelling.returnsEarly() == false)
        resumeLookup.signal()
        await cancelling.finish()
        await end.finish()
        await delivering.finish()

        #expect(order.withLock { $0 } == ["delivered", "cancelled"])
        #expect(deviceList.removals == [token])
        _ = input.withLock { $0.take() }
    }

    @Test("handlers on two threads can cancel each other's observation", arguments: [1, 2])
    func mutualCancel(observers: Int) async throws {
        let inputs = (0..<observers).map { _ in AppleAudioInput(permission: {}, deviceList: deviceList.source) }
        let cancellations = Mutex<[@Sendable () -> Void]>([])
        let arrivals = Mutex(0)
        let bothDelivering = DispatchSemaphore(value: 0)
        for input in inputs {
            let cancel = input.observeDeviceEvents {
                return { _ in
                    let isFirst = arrivals.withLock { count -> Bool in
                        count += 1
                        return count == 1
                    }
                    if isFirst { bothDelivering.wait() } else { bothDelivering.signal() }
                    for cancel in cancellations.withLock({ $0 }) { cancel() }
                }
            }
            cancellations.withLock { $0.append(cancel) }
        }
        let tokens = deviceList.listening
        let firstToken = try #require(tokens.min())
        let lastToken = try #require(tokens.max())

        let first = BackgroundCall { [deviceList] in deviceList.notify(firstToken) }
        let last = BackgroundCall { [deviceList] in deviceList.notify(lastToken) }
        await first.finish()
        await last.finish()

        #expect(arrivals.withLock { $0 } == 2)
        #expect(deviceList.removals.sorted() == tokens.sorted())
        withExtendedLifetime(inputs) {}
    }

    @Test("a rebuild still resolving a missing pin never asks a cancelled observer who owns the event")
    func cancelDuringRebuildLookup() async throws {
        let lookup = AsyncStream<Void>.makeStream()
        let resumeLookup = DispatchSemaphore(value: 0)
        let input = makeInputThatOpens {
            lookup.continuation.finish()
            resumeLookup.wait()
        }
        let asked = Mutex(0)
        let cancel = input.observeDeviceEvents {
            asked.withLock { $0 += 1 }
            return nil
        }
        let audio = try await input.start()

        let rebuild = Task { await input.setPreferredDevice(missingSelection) }
        for await _ in lookup.stream {}
        cancel()
        resumeLookup.signal()
        await rebuild.value

        #expect(asked.withLock { $0 } == 0)
        await input.stop()
        withExtendedLifetime(audio) {}
    }

    @Test("cancelling waits while a rebuild asks who owns a missing pin, and the event is then dropped")
    func cancelDuringRebuildRecipient() async throws {
        let input = makeInputThatOpens {}
        let asking = AsyncStream<Void>.makeStream()
        let listenerRemoved = AsyncStream<Void>.makeStream()
        let resumeRecipient = DispatchSemaphore(value: 0)
        let received = EventLog()
        let cancel = input.observeDeviceEvents {
            asking.continuation.finish()
            resumeRecipient.wait()
            return { received.append($0) }
        }
        deviceList.afterRemoval { listenerRemoved.continuation.finish() }
        let audio = try await input.start()

        let rebuild = Task { await input.setPreferredDevice(missingSelection) }
        for await _ in asking.stream {}
        let cancelling = BackgroundCall { cancel() }
        for await _ in listenerRemoved.stream {}
        #expect(try await cancelling.returnsEarly() == false)
        resumeRecipient.signal()
        await cancelling.finish()
        await rebuild.value

        #expect(received.events.isEmpty)
        await input.stop()
        withExtendedLifetime(audio) {}
    }

    @Test("a callback belongs to the owner it interrupted, not the one after the device lookup")
    func ownerBeforeLookup() throws {
        let input = AppleAudioInput(permission: {}, deviceList: deviceList.source)
        let owner = Mutex("first")
        let received = Mutex<[String: [AudioDeviceEvent]]>([:])
        let cancel = input.observeDeviceEvents {
            let name = owner.withLock { $0 }
            return { event in received.withLock { $0[name, default: []].append(event) } }
        }
        let token = try #require(deviceList.listening.first)
        deviceList.duringLookup { owner.withLock { $0 = "second" } }
        deviceList.loseEveryDevice()

        deviceList.notify(token)

        #expect(received.withLock { $0 } == ["first": [.deviceLost(mic)]])
        cancel()
        withExtendedLifetime(input) {}
    }

    @Test("a missing pin belongs to the owner at that moment, even when opening then fails")
    func missingPinOwner() async {
        let owner = Mutex("first")
        let received = Mutex<[String: [AudioDeviceEvent]]>([:])
        let input = makeInputThatRefusesToOpen { owner.withLock { $0 = "second" } }
        let cancel = input.observeDeviceEvents {
            let name = owner.withLock { $0 }
            return { event in received.withLock { $0[name, default: []].append(event) } }
        }

        await #expect(throws: refusal) { try await startWithoutPin(input) }

        #expect(received.withLock { $0 } == ["first": [.deviceLost(missingPin)]])
        cancel()
    }

    @Test("a handler can cancel from the missing pin event")
    func cancelInsideMissingPin() async {
        let input = makeInputThatRefusesToOpen {}
        let cancellation = Mutex<(@Sendable () -> Void)?>(nil)
        let received = EventLog()
        let cancel = input.observeDeviceEvents {
            return { event in
                received.append(event)
                let cancel = cancellation.withLock { $0 }
                cancel?()
            }
        }
        cancellation.withLock { $0 = cancel }

        await #expect(throws: refusal) { try await startWithoutPin(input) }
        await #expect(throws: refusal) { try await startWithoutPin(input) }

        #expect(received.events == [.deviceLost(missingPin)])
        #expect(deviceList.listening.isEmpty)
    }

    private func observeOnceThenRelease(
        _ received: EventLog
    ) throws -> (token: UInt, cancel: @Sendable () -> Void) {
        let input = AppleAudioInput(permission: {}, deviceList: deviceList.source)
        let cancel = input.observeDeviceEvents { return { received.append($0) } }
        let token = try #require(deviceList.listening.first)
        withExtendedLifetime(input) { deviceList.notify(token) }
        return (token, cancel)
    }

    private func makeInputThatRefusesToOpen(
        opening: @escaping @Sendable () -> Void
    ) -> AppleAudioInput {
        AppleAudioInput(
            permission: {},
            findDirectInput: { (_, _, _) throws(EngineFailure) in
                DirectInputTarget(
                    deviceID: 1, deviceUID: "built-in", isStillBound: { true },
                    open: { (_, _) throws(EngineFailure) in
                        opening()
                        throw refusal
                    })
            },
            deviceList: deviceList.source)
    }

    private func makeInputThatOpens(
        resolvingMissingPin: @escaping @Sendable () -> Void
    ) -> AppleAudioInput {
        AppleAudioInput(
            permission: {},
            findDirectInput: { (selection, _, _) throws(EngineFailure) in
                if selection == missingSelection { resolvingMissingPin() }
                return DirectInputTarget(
                    deviceID: 1, deviceUID: "built-in", isStillBound: { true },
                    open: { (_, _) throws(EngineFailure) in
                        DirectCapture(beginDelivery: {}, failure: { nil }, stop: {})
                    })
            },
            deviceList: deviceList.source)
    }

    private func startWithoutPin(_ input: AppleAudioInput) async throws {
        let replacement = ResolvedInputDevice(
            uid: "built-in", selection: missingSelection, match: .systemDefault)
        _ = try await input.startTimestamped(on: replacement, capacitySamples: 16_000)
    }
}

private final class BackgroundCall: Sendable {
    private let hasReturned = Mutex(false)
    private let returned = AsyncStream<Void>.makeStream()

    init(_ work: @escaping @Sendable () -> Void) {
        DispatchQueue.global().async { [self] in
            work()
            hasReturned.withLock { $0 = true }
            returned.continuation.finish()
        }
    }

    func returnsEarly() async throws -> Bool {
        try await Task.sleep(for: .milliseconds(100))
        return hasReturned.withLock { $0 }
    }

    func finish() async {
        for await _ in returned.stream {}
    }
}

private final class EventLog: Sendable {
    private let recorded = Mutex<[AudioDeviceEvent]>([])

    var events: [AudioDeviceEvent] { recorded.withLock { $0 } }

    func append(_ event: AudioDeviceEvent) { recorded.withLock { $0.append(event) } }
}

private final class ScriptedDeviceList: Sendable {
    private struct State {
        var devices = [mic]
        var listening: Set<UInt> = []
        var removals: [UInt] = []
        var removalStatus = noErr
        var duringLookup: (@Sendable () -> Void)?
        var afterRemoval: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    var listening: Set<UInt> { state.withLock { $0.listening } }
    var removals: [UInt] { state.withLock { $0.removals } }

    var source: DeviceListSource {
        DeviceListSource(
            devices: { self.lookUp() },
            addListener: { token in
                self.state.withLock { _ = $0.listening.insert(token) }
                return noErr
            },
            removeListener: { self.remove($0) })
    }

    func answerRemovals(with status: OSStatus) { state.withLock { $0.removalStatus = status } }

    func duringLookup(_ action: @escaping @Sendable () -> Void) { state.withLock { $0.duringLookup = action } }

    func afterRemoval(_ action: @escaping @Sendable () -> Void) { state.withLock { $0.afterRemoval = action } }

    func loseEveryDevice() { state.withLock { $0.devices = [] } }

    func notify(_ token: UInt) { DeviceEventRegistration.receiveCallback(for: token) }

    private func lookUp() -> [AudioDevice] {
        let action = state.withLock { $0.duringLookup.take() }
        action?()
        return state.withLock { $0.devices }
    }

    private func remove(_ token: UInt) -> OSStatus {
        let (status, action) = state.withLock { state in
            state.removals.append(token)
            if state.removalStatus == noErr { state.listening.remove(token) }
            return (state.removalStatus, state.afterRemoval)
        }
        action?()
        return status
    }
}
