import CoreAudio
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

private let builtIn = AudioDevice(id: BuiltInMicrophone.uid, name: "MacBook Pro Microphone")
private let desk = AudioDevice(id: "desk", name: "Desk microphone")
private let airPods = AudioDevice(id: "airpods", name: "AirPods")
private let builtInID: AudioDeviceID = 1
private let deskID: AudioDeviceID = 2
private let aggregateID: AudioDeviceID = 3
private let airPodsID: AudioDeviceID = 4
private let builtInPin = AudioDeviceSelection.device(uid: builtIn.id, modelID: nil)
private let deskPin = AudioDeviceSelection.device(uid: desk.id, modelID: nil)

@Suite("Built-in microphone behind a closed lid", .timeLimit(.minutes(1)))
struct BuiltInMicrophoneTests {
    private let lid = ScriptedLid()

    private func resolve(
        _ selection: AudioDeviceSelection, devices: [AudioDevice], defaultUID: String
    ) throws(EngineFailure) -> String? {
        try AudioDeviceCatalog.resolvedInput(
            for: selection, devices: devices, defaultUID: defaultUID,
            isCutOff: { $0 == builtIn.id && lid.isClosed })?.uid
    }

    @Test("a closed lid refuses only the capture that would have used the built-in microphone")
    func resolution() throws {
        lid.close()
        #expect(throws: BuiltInMicrophone.lidClosedFailure) {
            try resolve(.systemDefault, devices: [], defaultUID: builtIn.id)
        }
        #expect(throws: BuiltInMicrophone.lidClosedFailure) {
            try resolve(builtInPin, devices: [], defaultUID: builtIn.id)
        }
        #expect(try resolve(builtInPin, devices: [desk], defaultUID: desk.id) == desk.id)
        #expect(try resolve(deskPin, devices: [desk], defaultUID: builtIn.id) == desk.id)

        lid.open()
        #expect(try resolve(.systemDefault, devices: [builtIn], defaultUID: builtIn.id) == builtIn.id)
    }

    @Test("a cut-off default is replaced by the first other wired microphone, and refused without one")
    func replacement() throws {
        let devices = devices(hasDesk: true)
        func replacement(for id: AudioDeviceID?, wired: [AudioDeviceID]) throws(EngineFailure) -> AudioDeviceID? {
            try BuiltInMicrophone.replacement(for: id, devices: devices, wiredInputs: { wired })
        }
        #expect(try replacement(for: builtInID, wired: [builtInID, deskID]) == nil)

        lid.close()
        #expect(try replacement(for: builtInID, wired: [builtInID, deskID]) == deskID)
        #expect(try replacement(for: deskID, wired: [builtInID, deskID]) == nil)
        #expect(try replacement(for: nil, wired: [deskID]) == nil)
        #expect(throws: BuiltInMicrophone.lidClosedFailure) { try replacement(for: builtInID, wired: [builtInID]) }
    }

    @Test("an aggregate around the cut-off microphone counts as it")
    func aggregateAroundTheBuiltIn() throws {
        lid.close()
        let devices = devices(hasDesk: true, aggregatesBuiltIn: true)
        #expect(devices.usedUID(aggregateID) == builtIn.id)
        #expect(devices.replacement(for: aggregateID)?.uid == desk.id)
        let replacement = try BuiltInMicrophone.replacement(
            for: aggregateID, devices: devices, wiredInputs: { [builtInID, deskID] })
        #expect(replacement == deskID)
        let alone = self.devices(hasDesk: false, aggregatesBuiltIn: true)
        #expect(alone.replacement(for: aggregateID) == nil)
        lid.open()
        #expect(devices.usedUID(aggregateID) == "aggregate")
    }

    @Test(
        "a running take leaves the cut-off microphone, chosen or default, and reopens on the other one",
        arguments: [AudioDeviceSelection.systemDefault, builtInPin])
    func runningTake(selection: AudioDeviceSelection) throws {
        let devices = devices(hasDesk: true)
        func isBound(_ id: AudioDeviceID, _ uid: String) -> Bool {
            AudioDeviceCatalog.isInputStillBound(id, uid: uid, selection: selection, devices: devices)
        }
        #expect(isBound(builtInID, builtIn.id))
        lid.close()
        #expect(!isBound(builtInID, builtIn.id))
        #expect(isBound(deskID, desk.id))

        let route = TimestampedInputRoute(
            device: ResolvedInputDevice(uid: builtIn.id, selection: selection, match: .exact), capacitySamples: 1,
            onUnboundGraph: { _ in })
        guard selection != .systemDefault else { return }
        #expect(try route.deviceToPin(for: selection, devices: devices) == deskID)
        #expect(route.requiredUID == desk.id)
    }

    @Test("a take with no other microphone stays on the cut-off one", arguments: [.systemDefault, builtInPin])
    func runningTakeAlone(selection: AudioDeviceSelection) {
        let devices = devices(hasDesk: false)
        lid.close()
        #expect(
            AudioDeviceCatalog.isInputStillBound(
                builtInID, uid: builtIn.id, selection: selection, devices: devices))
    }

    @Test(
        "phones, headsets, aggregates and virtual devices never replace the built-in microphone",
        arguments: [
            kAudioDeviceTransportTypeContinuityCaptureWireless, kAudioDeviceTransportTypeContinuityCaptureWired,
            kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAirPlay,
            kAudioDeviceTransportTypeUnknown,
        ])
    func unsuitableTransport(transport: UInt32) {
        #expect(!AudioDeviceCatalog.isWiredTransport(transport))
        #expect(AudioDeviceCatalog.isWiredTransport(kAudioDeviceTransportTypeUSB))
    }

    @Test("a meeting moves off the microphone a closing lid cut off, and stays on the other one when it opens")
    func meetingFollowsTheLid() async throws {
        let opened = AsyncStream<String>.makeStream()
        var microphones = opened.stream.makeAsyncIterator()
        let input = meetingInput(hasDesk: true) { opened.continuation.yield($0) }
        let packets = try await input.startMeetingCapture(device: .systemDefault)
        #expect(await microphones.next() == builtIn.id)
        lid.close()
        #expect(await microphones.next() == desk.id)

        lid.open()
        await input.select(nil)
        #expect(await input.boundDeviceUID() == desk.id)
        await input.stopMeetingCapture()
        withExtendedLifetime(packets) {}
    }

    @Test("a meeting with no other microphone keeps its lane open while the lid is closed")
    func meetingWithoutAnotherMicrophone() async throws {
        let opens = Mutex(0)
        let input = meetingInput(hasDesk: false) { _ in opens.withLock { $0 += 1 } }
        let packets = try await input.startMeetingCapture(device: .systemDefault)
        lid.close()
        await input.select(nil)
        #expect(opens.withLock { $0 } == 1)
        #expect(await input.boundDeviceUID() == builtIn.id)
        await input.stopMeetingCapture()
        withExtendedLifetime(packets) {}
    }

    private func devices(hasDesk: Bool, aggregatesBuiltIn: Bool = false) -> InputDeviceReader {
        let defaultID = aggregatesBuiltIn ? aggregateID : builtInID
        return InputDeviceReader(
            inputUID: { [builtInID: builtIn.id, deskID: desk.id, aggregateID: "aggregate"][$0] },
            deviceID: { [builtIn.id: builtInID, desk.id: deskID][$0] },
            defaultInputID: { hasDesk && lid.isClosed ? deskID : defaultID },
            kind: { $0 == aggregateID ? .aggregate(soleInputUID: builtIn.id) : .device }, isBluetooth: { _ in false },
            isCutOff: { $0 == builtIn.id && lid.isClosed })
    }

    private func meetingInput(
        hasDesk: Bool, onOpen: @escaping @Sendable (String) -> Void
    ) -> AppleAudioInput {
        let devices = devices(hasDesk: hasDesk)
        let list = DeviceListSource(devices: { [] }, addListener: { _ in noErr }, removeListener: { _ in noErr })
        return AppleAudioInput(
            permission: {},
            findDirectInput: { (_, _, _) throws(EngineFailure) in
                guard let id = devices.defaultInputID(), let uid = devices.inputUID(id) else { return nil }
                return DirectInputTarget(
                    deviceID: id, deviceUID: uid, isStillBound: { true },
                    open: { (_, _) throws(EngineFailure) in
                        onOpen(uid)
                        return DirectCapture(beginDelivery: {}, failure: { nil }, stop: {})
                    })
            },
            deviceList: list.following(lid.monitor), devices: devices)
    }

    @Test("moving the lid reports the microphone lost, then the devices changed, and nothing after the end")
    func deviceEvents() {
        let events = Mutex<[AudioDeviceEvent]>([])
        let source = DeviceListSource(
            devices: { lid.isClosed ? [desk] : [builtIn, desk] }, addListener: { _ in noErr },
            removeListener: { _ in noErr })
        let registration = DeviceEventRegistration(
            source: source.following(lid.monitor),
            recipient: { return { event in events.withLock { $0.append(event) } } },
            ended: {})
        #expect(registration.install())

        lid.notify()
        #expect(events.withLock { $0.isEmpty })
        lid.close()
        #expect(events.withLock { $0 } == [.deviceLost(builtIn)])
        lid.open()
        #expect(events.withLock { $0 } == [.deviceLost(builtIn), .devicesChanged])

        registration.finish()
        lid.close()
        #expect(events.withLock { $0.count } == 2)
    }

    @Test("a refused device listener does not follow the lid")
    func refusedListener() {
        let events = Mutex(0)
        let source = DeviceListSource(
            devices: { [] }, addListener: { _ in kAudioHardwareUnspecifiedError }, removeListener: { _ in noErr })
        let registration = DeviceEventRegistration(
            source: source.following(lid.monitor), recipient: { return { _ in events.withLock { $0 += 1 } } }, ended: {}
        )
        #expect(!registration.install())
        lid.close()
        #expect(events.withLock { $0 } == 0)
        registration.finish()
    }

    @Test("a lid that moved while nobody watched is not reported to the next observer")
    func unobservedMove() {
        let changes = Mutex(0)
        let first = lid.monitor.observe {}
        first()
        lid.close()
        let second = lid.monitor.observe { changes.withLock { $0 += 1 } }
        lid.notify()
        #expect(changes.withLock { $0 } == 0)
        lid.open()
        #expect(changes.withLock { $0 } == 1)
        second()
        #expect(lid.listens == 1)
    }

    @Test("a lid listener macOS refused is asked for again by the next observer, and only until it works")
    func refusedLidListener() {
        lid.refuseListening(true)
        lid.monitor.observe {}()
        lid.refuseListening(false)
        lid.monitor.observe {}()
        lid.monitor.observe {}()
        #expect(lid.listens == 2)
    }

    private enum FallbackInput: String, CaseIterable {
        case wired
        case wireless
        case none
    }

    @Test(
        "a per-packet device check reads the lid state at most once and falls back across wired, wireless, or none",
        arguments: [AudioDeviceSelection.systemDefault, builtInPin], [false, true])
    func deviceCheckReadsLidAtMostOnce(selection: AudioDeviceSelection, closed: Bool) {
        if closed { lid.close() } else { lid.open() }
        for fallback in FallbackInput.allCases {
            let lidReads = Mutex(0)
            let wired: [AudioDeviceID] = fallback == .wired ? [builtInID, deskID] : [builtInID]
            let rawDefault: AudioDeviceID = fallback == .wireless ? airPodsID : builtInID
            let reader = InputDeviceReader(
                inputUID: { [builtInID: builtIn.id, deskID: desk.id, airPodsID: airPods.id][$0] },
                deviceID: { [builtIn.id: builtInID, desk.id: deskID, airPods.id: airPodsID][$0] },
                defaultInputID: {
                    switch fallback {
                    case .wired: lid.isClosed ? deskID : builtInID
                    case .wireless: airPodsID
                    case .none: builtInID
                    }
                },
                kind: { _ in .device },
                isBluetooth: { $0 == airPodsID },
                isCutOff: { uid in
                    guard uid == builtIn.id else { return false }
                    lidReads.withLock { $0 += 1 }
                    return lid.isClosed
                },
                rawDefaultInputID: { rawDefault })

            let expectedBuiltInBound: Bool =
                switch (selection, closed, fallback) {
                case (_, true, .wired), (_, true, .wireless): false
                case (.systemDefault, false, .wireless): false
                default: true
                }
            let bound = AudioDeviceCatalog.isInputStillBound(
                builtInID, uid: builtIn.id, selection: selection, devices: reader, wiredInputs: { wired })
            #expect(bound == expectedBuiltInBound)
            #expect(lidReads.withLock { $0 } <= 1)

            if fallback == .wired {
                lidReads.withLock { $0 = 0 }
                let deskBound = AudioDeviceCatalog.isInputStillBound(
                    deskID, uid: desk.id, selection: selection, devices: reader, wiredInputs: { wired })
                #expect(deskBound == (selection != .systemDefault || closed))
                #expect(lidReads.withLock { $0 } <= 1)
            } else if fallback == .wireless {
                lidReads.withLock { $0 = 0 }
                let airPodsBound = AudioDeviceCatalog.isInputStillBound(
                    airPodsID, uid: airPods.id, selection: selection, devices: reader, wiredInputs: { wired })
                #expect(airPodsBound == true)
                #expect(lidReads.withLock { $0 } <= 1)
            }
        }
    }
}

private final class ScriptedLid: Sendable {
    private let state = Mutex((closed: false, listens: 0, refusesListening: false))
    private let watcher = Mutex<LidMonitor?>(nil)

    init() {
        let monitor = LidMonitor(
            isClosed: { [weak self] in self?.isClosed ?? false },
            listen: { [weak self] in
                self?.state.withLock { state in
                    state.listens += 1
                    return !state.refusesListening
                } ?? false
            })
        watcher.withLock { $0 = monitor }
    }

    var isClosed: Bool { state.withLock { $0.closed } }
    var listens: Int { state.withLock { $0.listens } }
    var monitor: LidMonitor { watcher.withLock { $0! } }

    func refuseListening(_ refuses: Bool) { state.withLock { $0.refusesListening = refuses } }
    func close() { move(closed: true) }
    func open() { move(closed: false) }
    func notify() { monitor.lidMayHaveMoved() }

    private func move(closed: Bool) {
        state.withLock { $0.closed = closed }
        notify()
    }
}
