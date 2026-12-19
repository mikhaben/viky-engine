import CoreAudio
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

private let builtIn = AudioDevice(id: BuiltInMicrophone.uid, name: "MacBook Pro Microphone")
private let desk = AudioDevice(id: "desk", name: "Desk microphone")
private let builtInPin = AudioDeviceSelection.device(uid: builtIn.id, modelID: nil)
private let deskPin = AudioDeviceSelection.device(uid: desk.id, modelID: nil)

@Suite("Built-in microphone behind a closed lid")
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
