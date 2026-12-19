import AudioToolbox
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

private let builtIn: AudioDeviceID = 10
private let headset: AudioDeviceID = 20
private let defaultAggregate: AudioDeviceID = 30
private let speakers: AudioDeviceID = 40
private let builtInUID = "BuiltInMicrophoneDevice"
private let headsetUID = "headset"
private let aggregateUID = "CADefaultDeviceAggregate-74662-0"
private let builtInPin = AudioDeviceSelection.device(uid: builtInUID, modelID: nil)

@Suite("Input unit binding")
struct InputUnitBindingTests {
    private let hardware = SyntheticInputUnit()

    private func route(
        uid: String = builtInUID, selection: AudioDeviceSelection = .systemDefault,
        onUnboundGraph: @escaping @Sendable (UInt64) -> Void = { _ in }
    ) -> TimestampedInputRoute {
        TimestampedInputRoute(
            device: ResolvedInputDevice(uid: uid, selection: selection, match: .systemDefault),
            capacitySamples: 16_000, onUnboundGraph: onUnboundGraph)
    }

    private func open(
        _ route: TimestampedInputRoute, pinning requestedID: AudioDeviceID? = nil
    ) throws -> (binding: InputUnitBinding, graph: TimestampedInputRoute.Graph) {
        let binding = try InputUnitBinding.bind(
            hardware.unit, pinning: requestedID, selection: route.selection, timestamped: route,
            devices: hardware.devices)
        return (binding, try route.graph(boundUID: binding.deviceUID, isStillBound: binding.isStillBound))
    }

    @Test("the default capture opens on the built-in microphone after the headset goes away")
    func defaultAggregateAfterHeadset() throws {
        hardware.update { $0.kind = .aggregate(soleInputUID: builtInUID) }
        let (binding, graph) = try open(route())
        #expect(graph.deviceUID == builtInUID)
        #expect(graph.isStillBound())
        #expect(binding.deviceID == builtIn)
        #expect(!binding.needsVoiceProcessing)
        #expect(hardware.pins.isEmpty)
    }

    @Test(
        "System Default preserves the aggregate path and processes direct Bluetooth input", arguments: [true, false])
    func bluetoothDefault(isAggregate: Bool) throws {
        hardware.update {
            $0.defaultID = headset
            $0.boundID = isAggregate ? defaultAggregate : headset
            $0.kind = .aggregate(soleInputUID: headsetUID)
        }
        let (binding, graph) = try open(route(uid: headsetUID))
        #expect(graph.deviceUID == headsetUID)
        #expect(binding.needsVoiceProcessing == !isAggregate)
        #expect(hardware.pins.isEmpty)

        hardware.update { $0.processingInputID = headset }
        let startedUnit = hardware.reader(voiceProcessing: !isAggregate)
        try binding.confirmStarted(startedUnit)
        #expect(graph.isStillBound())
        hardware.update {
            $0.boundID = builtIn
            $0.processingInputID = builtIn
        }
        #expect(throws: TimestampedInputFailure.deviceChanged(expected: headsetUID, bound: builtInUID)) {
            try binding.confirmStarted(startedUnit)
        }
    }

    @Test("a closed lid refuses the built-in microphone by name, and leaves a headset alone", arguments: [true, false])
    func closedLid(onHeadset: Bool) throws {
        hardware.update {
            $0.lidIsClosed = true
            $0.defaultID = onHeadset ? headset : builtIn
            $0.boundID = defaultAggregate
            $0.kind = .aggregate(soleInputUID: onHeadset ? headsetUID : builtInUID)
        }
        if onHeadset {
            #expect(try open(route(uid: headsetUID)).graph.deviceUID == headsetUID)
        } else {
            #expect(throws: BuiltInMicrophone.lidClosedFailure) { try open(route()) }
        }
    }

    @Test("voice processing pins its microphone and leaves its output device alone")
    func voiceProcessingPin() throws {
        let selection = AudioDeviceSelection.device(uid: headsetUID, modelID: nil)
        let (binding, _) = try open(route(uid: headsetUID, selection: selection), pinning: headset)
        #expect(binding.needsVoiceProcessing)
        try hardware.processingUnit.pin(to: try #require(binding.pinnedID))
        #expect(hardware.processingOutputID == speakers)
        try binding.confirmStarted(hardware.reader(voiceProcessing: true))
    }

    @Test("a pinned default rebuilds when the default moves, even if its device has gone quiet")
    func pinnedDefaultFollowsChange() async throws {
        let (rebuilds, sink) = AsyncStream<UInt64>.makeStream()
        let rebuilt = Mutex<[UInt64]>([])
        let route = route { epoch in
            rebuilt.withLock { $0.append(epoch) }
            sink.yield(epoch)
        }
        let (_, graph) = try open(route)
        route.activate(graph, followsDefault: true)
        let listener = Mutex<UInt?>(nil)
        let source = DeviceListSource(
            devices: { [] },
            addListener: { token in
                listener.withLock { $0 = token }
                return noErr
            },
            removeListener: { _ in
                listener.withLock { $0 = nil }
                return noErr
            })
        let observation = route.observeDefaultInput(for: graph, source: source)
        let token = try #require(listener.withLock { $0 })

        route.recheck(graph)
        #expect(rebuilt.withLock { $0 }.isEmpty)
        hardware.update { $0.defaultID = headset }
        DeviceEventRegistration.receiveCallback(for: token)
        var rebuild = rebuilds.makeAsyncIterator()
        #expect(await rebuild.next() == graph.epoch)
        #expect(rebuilt.withLock { $0 } == [graph.epoch])
        hardware.update { $0.boundID = defaultAggregate }
        #expect(try open(route).graph.deviceUID == headsetUID)
        withExtendedLifetime(observation) {}
    }

    @Test("releasing a pinned default's observation removes its listener")
    func releasedObservation() throws {
        let removed = Mutex(false)
        let route = route()
        let source = DeviceListSource(
            devices: { [] }, addListener: { _ in noErr },
            removeListener: { _ in
                removed.withLock { $0 = true }
                return noErr
            })
        var observation: DefaultInputObservation? = route.observeDefaultInput(
            for: try open(route).graph, source: source)
        #expect(observation != nil)
        #expect(!removed.withLock { $0 })
        observation = nil
        #expect(removed.withLock { $0 })
    }

    @Test(
        "a started unit keeps the authorized microphone or the capture is refused",
        arguments: [builtIn, headset], [builtIn, defaultAggregate])
    func movedDuringStart(microphone: AudioDeviceID, boundBeforeStart: AudioDeviceID) throws {
        let uid = microphone == headset ? headsetUID : builtInUID
        let other = microphone == headset ? builtIn : headset
        hardware.update {
            $0.defaultID = microphone
            $0.boundID = boundBeforeStart == defaultAggregate ? defaultAggregate : microphone
        }
        let (binding, _) = try open(route(uid: uid))
        let reader = hardware.reader(voiceProcessing: false)
        try binding.confirmStarted(reader)

        hardware.update { $0.boundID = other }
        #expect(
            throws: TimestampedInputFailure.deviceChanged(
                expected: uid, bound: other == headset ? headsetUID : builtInUID)
        ) { try binding.confirmStarted(reader) }

        hardware.update { $0.boundID = defaultAggregate }
        #expect(throws: TimestampedInputFailure.deviceChanged(expected: uid, bound: aggregateUID)) {
            try binding.confirmStarted(reader)
        }
        hardware.update { $0.kind = .aggregate(soleInputUID: uid) }
        try binding.confirmStarted(reader)
    }

    @Test(
        "audio queued from a started aggregate is dropped once its inputs change, before any notification",
        arguments: [builtIn, headset], [InputDeviceKind.unverifiedAggregate, .aggregate(soleInputUID: "other")])
    func startedAggregateChanges(microphone: AudioDeviceID, changed: InputDeviceKind) async throws {
        let live = try startedOnAggregate(microphone)
        live.offer(0.5)
        let verified = try #require(try await live.route.next())
        #expect(verified.deviceUID == live.graph.deviceUID)

        live.offer(0.9)
        hardware.update { $0.kind = changed }
        #expect(try await live.route.next() == nil)
        live.offer(0.9)
        #expect(live.rebuilds.epochs == [live.graph.epoch])

        let stopped = try startedOnAggregate(microphone)
        stopped.offer(0.9)
        hardware.update { $0.kind = changed }
        stopped.route.finish { stopped.binding.invalidate() }
        await #expect(throws: TimestampedInputFailure.deviceLost(stopped.graph.deviceUID)) {
            try await stopped.route.next()
        }
        #expect(stopped.rebuilds.epochs.isEmpty)
    }

    @Test(
        "live reads and Stop discard audio when the running unit moves or cannot be read before notification",
        arguments: [false, true], [false, true])
    func runningUnitChanges(isAggregate: Bool, becomesUnreadable: Bool) async throws {
        let live = try startedDefaultHeadset(isAggregate: isAggregate)
        live.offer(0.5)
        let verified = try #require(try await live.route.next())
        #expect(verified.samples == [0.5])
        #expect(verified.deviceUID == headsetUID)

        changeRunningUnit(isAggregate: isAggregate, becomesUnreadable: becomesUnreadable)
        live.offer(0.9)
        #expect(try await live.route.next() == nil)
        live.offer(0.9)
        #expect(live.rebuilds.epochs == [live.graph.epoch])

        let stopped = try startedDefaultHeadset(isAggregate: isAggregate)
        changeRunningUnit(isAggregate: isAggregate, becomesUnreadable: becomesUnreadable)
        stopped.offer(0.9)
        stopped.route.finish { stopped.binding.invalidate() }
        await #expect(throws: TimestampedInputFailure.deviceLost(headsetUID)) {
            try await stopped.route.next()
        }
        #expect(stopped.rebuilds.epochs.isEmpty)
    }

    @Test("Stop drains the verified tail after the unit closes and drops late callbacks", arguments: [false, true])
    func stableStopDrain(isAggregate: Bool) async throws {
        let stopped = try startedDefaultHeadset(isAggregate: isAggregate)
        stopped.offer(0.5)
        stopped.route.finish {
            stopped.binding.invalidate()
            hardware.update { $0.readStatus = kAudioUnitErr_InvalidProperty }
            stopped.offer(0.9)
        }
        let readsAtClose = hardware.deviceReads
        #expect(stopped.graph.isStillBound() == false)
        let tail = try #require(try await stopped.route.next())
        #expect(tail.samples == [0.5])
        #expect(tail.deviceUID == headsetUID)
        #expect(tail.graphEpoch == stopped.graph.epoch)
        #expect(try await stopped.route.next() == nil)
        #expect(hardware.deviceReads == readsAtClose)
        #expect(stopped.rebuilds.epochs.isEmpty)
    }

    private func startedDefaultHeadset(isAggregate: Bool) throws -> StartedCapture {
        hardware.update {
            $0.defaultID = headset
            $0.boundID = isAggregate ? defaultAggregate : headset
            $0.kind = .aggregate(soleInputUID: headsetUID)
            $0.processingInputID = headset
            $0.readStatus = noErr
        }
        let rebuilds = RebuildLog()
        let route = route(uid: headsetUID) { rebuilds.record($0) }
        rebuilds.finishOnRebuild(route)
        let (binding, graph) = try open(route)
        try binding.confirmStarted(hardware.reader(voiceProcessing: !isAggregate))
        route.activate(graph, followsDefault: true)
        return StartedCapture(route: route, graph: graph, binding: binding, rebuilds: rebuilds)
    }

    private func changeRunningUnit(isAggregate: Bool, becomesUnreadable: Bool) {
        hardware.update {
            if becomesUnreadable {
                $0.readStatus = kAudioUnitErr_InvalidProperty
            } else if isAggregate {
                $0.boundID = builtIn
            } else {
                $0.processingInputID = builtIn
            }
        }
    }

    @Test("a unit that starts on its microphone outlives the aggregate it opened on", arguments: [builtIn, headset])
    func retiredAggregate(microphone: AudioDeviceID) async throws {
        let uid = microphone == headset ? headsetUID : builtInUID
        hardware.update {
            $0.defaultID = microphone
            $0.boundID = defaultAggregate
            $0.kind = .aggregate(soleInputUID: uid)
        }
        let route = route(uid: uid)
        let (binding, graph) = try open(route)
        hardware.update {
            $0.boundID = microphone
            $0.processingInputID = microphone
        }
        try binding.confirmStarted(hardware.reader(voiceProcessing: binding.needsVoiceProcessing))
        route.activate(graph, followsDefault: true)
        route.sink(for: graph)(AudioChunk(samples: [0.5], startSample: 0), 0)
        hardware.update { $0.kind = .device }
        route.finish()
        #expect(try await route.next()?.deviceUID == uid)
    }

    private func startedOnAggregate(_ microphone: AudioDeviceID) throws -> StartedCapture {
        let uid = microphone == headset ? headsetUID : builtInUID
        hardware.update {
            $0.boundID = microphone
            $0.kind = .aggregate(soleInputUID: uid)
        }
        let rebuilds = RebuildLog()
        let route = route(uid: uid, selection: .device(uid: uid, modelID: nil)) { rebuilds.record($0) }
        rebuilds.finishOnRebuild(route)
        let (binding, graph) = try open(route, pinning: microphone)
        #expect(binding.deviceID == microphone)
        hardware.update {
            $0.boundID = defaultAggregate
            $0.processingInputID = defaultAggregate
        }
        try binding.confirmStarted(hardware.reader(voiceProcessing: binding.needsVoiceProcessing))
        route.activate(graph, followsDefault: false)
        return StartedCapture(route: route, graph: graph, binding: binding, rebuilds: rebuilds)
    }

    @Test("the authorized device replaces a default aggregate whose inputs cannot be verified")
    func unverifiedDefaultAggregate() throws {
        let (binding, graph) = try open(route())
        #expect(graph.deviceUID == builtInUID)
        #expect(binding.pinnedID == builtIn)
    }

    @Test("an aggregate that stays bound is accepted only for its one authorized input", arguments: [true, false])
    func aggregateAfterPin(isDefault: Bool) throws {
        hardware.update {
            $0.ignoresPin = true
            $0.kind = .aggregate(soleInputUID: builtInUID)
        }
        let route = route(selection: isDefault ? .systemDefault : builtInPin)
        let (binding, graph) = try open(route, pinning: isDefault ? nil : builtIn)
        #expect(hardware.boundID == defaultAggregate)
        #expect(binding.deviceID == builtIn)
        #expect(graph.deviceUID == builtInUID)
        #expect(graph.isStillBound())

        hardware.update { $0.kind = .aggregate(soleInputUID: headsetUID) }
        #expect(!graph.isStillBound())
    }

    @Test(
        "an aggregate that may carry another microphone is refused",
        arguments: [InputDeviceKind.unverifiedAggregate, .aggregate(soleInputUID: headsetUID)])
    func refusedAggregate(kind: InputDeviceKind) throws {
        hardware.update {
            $0.ignoresPin = true
            $0.kind = kind
        }
        let refusal = TimestampedInputFailure.deviceChanged(expected: builtInUID, bound: aggregateUID)
        #expect(throws: refusal) { try open(route()) }
        #expect(throws: refusal) { try open(route(selection: builtInPin), pinning: builtIn) }

        let following = route()
        following.activate(try following.graph(boundUID: builtInUID) { true }, followsDefault: true)
        #expect(throws: refusal) { try open(following) }
    }

    @Test("a different microphone is refused without moving the unit")
    func differentMicrophone() throws {
        hardware.update { $0.boundID = headset }
        #expect(throws: TimestampedInputFailure.deviceChanged(expected: builtInUID, bound: headsetUID)) {
            try open(route())
        }
        #expect(hardware.pins.isEmpty)
    }

    @Test("a default that moved after authorization is refused, then followed by the rebuild")
    func movedDefault() throws {
        hardware.update {
            $0.defaultID = headset
            $0.kind = .aggregate(soleInputUID: headsetUID)
        }
        let route = route()
        #expect(throws: TimestampedInputFailure.deviceChanged(expected: builtInUID, bound: aggregateUID)) {
            try open(route)
        }
        #expect(hardware.pins.isEmpty)

        route.activate(try route.graph(boundUID: builtInUID) { true }, followsDefault: true)
        let (binding, graph) = try open(route)
        #expect(graph.deviceUID == headsetUID)
        #expect(binding.deviceID == headset)
        #expect(!binding.needsVoiceProcessing)
        #expect(graph.isStillBound())

        hardware.update { $0.defaultID = builtIn }
        #expect(!graph.isStillBound())
    }

    @Test("a default aggregate the user chose is captured as itself")
    func chosenAggregate() throws {
        hardware.update { $0.defaultID = defaultAggregate }
        let (_, graph) = try open(route(uid: aggregateUID))
        #expect(graph.deviceUID == aggregateUID)
        #expect(graph.isStillBound())
    }

    @Test("a refused pin reports the CoreAudio status")
    func failedPin() {
        hardware.update { $0.pinStatus = kAudioUnitErr_InvalidPropertyValue }
        do {
            _ = try open(route())
            Issue.record("capture opened on a device CoreAudio refused")
        } catch {
            #expect((error as? EngineFailure)?.code == "coreaudio-current-device")
        }
    }

    @Test("an aggregate is verified only when one known member supplies every input")
    func aggregateMembers() {
        func kind(_ members: [String?], taps: Int = 0) -> InputDeviceKind {
            AudioDeviceCatalog.aggregateKind(memberUIDs: members, tapCount: taps) {
                [builtInUID: 1, headsetUID: 1, "speakers": 0][$0]
            }
        }
        #expect(kind([builtInUID, "speakers"]) == .aggregate(soleInputUID: builtInUID))
        #expect(kind([builtInUID, headsetUID]) == .unverifiedAggregate)
        #expect(kind([builtInUID, nil]) == .unverifiedAggregate)
        #expect(kind([builtInUID, "unreadable"]) == .unverifiedAggregate)
        #expect(kind([builtInUID], taps: 1) == .unverifiedAggregate)
        #expect(kind(["speakers"]) == .unverifiedAggregate)
        #expect(kind([]) == .unverifiedAggregate)
    }
}

private struct StartedCapture {
    let route: TimestampedInputRoute
    let graph: TimestampedInputRoute.Graph
    let binding: InputUnitBinding
    let rebuilds: RebuildLog

    func offer(_ level: Float) {
        route.sink(for: graph)(AudioChunk(samples: [level], startSample: 0), 0)
    }
}

private final class RebuildLog: Sendable {
    private struct State {
        var epochs: [UInt64] = []
        weak var route: TimestampedInputRoute?
    }

    private let state = Mutex(State())

    var epochs: [UInt64] { state.withLock { $0.epochs } }

    func finishOnRebuild(_ route: TimestampedInputRoute) { state.withLock { $0.route = route } }

    func record(_ epoch: UInt64) {
        let route = state.withLock { state in
            state.epochs.append(epoch)
            return state.route
        }
        route?.finish()
    }
}

private final class SyntheticInputUnit: Sendable {
    struct State {
        var boundID = defaultAggregate
        var defaultID = builtIn
        var kind = InputDeviceKind.unverifiedAggregate
        var ignoresPin = false
        var pinStatus = noErr
        var readStatus = noErr
        var lidIsClosed = false
        var deviceReads = 0
        var pins: [AudioDeviceID] = []
        var processingInputID = builtIn
        var processingOutputID = speakers
    }

    private static let uids = [builtIn: builtInUID, headset: headsetUID, defaultAggregate: aggregateUID]
    private let state = Mutex(State())

    var boundID: AudioDeviceID { state.withLock { $0.boundID } }
    var processingOutputID: AudioDeviceID { state.withLock { $0.processingOutputID } }
    var deviceReads: Int { state.withLock { $0.deviceReads } }
    var pins: [AudioDeviceID] { state.withLock { $0.pins } }

    func update(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    func reader(voiceProcessing: Bool) -> InputUnitBinding.DeviceReader {
        { () throws(EngineFailure) in
            try (voiceProcessing ? self.processingUnit : self.unit).device()
        }
    }

    var unit: InputUnit {
        InputUnit(
            isVoiceProcessing: false,
            readDevice: { _ in
                self.state.withLock {
                    $0.deviceReads += 1
                    return ($0.boundID, $0.readStatus)
                }
            },
            pinDevice: { id, _ in
                self.state.withLock { state in
                    state.pins.append(id)
                    if state.pinStatus == noErr, !state.ignoresPin { state.boundID = id }
                    return state.pinStatus
                }
            })
    }

    var processingUnit: InputUnit {
        InputUnit(
            isVoiceProcessing: true,
            readDevice: { element in
                self.state.withLock {
                    $0.deviceReads += 1
                    return (element == 1 ? $0.processingInputID : $0.processingOutputID, $0.readStatus)
                }
            },
            pinDevice: { id, element in
                self.state.withLock { state in
                    if element == 1 { state.processingInputID = id } else { state.processingOutputID = id }
                    return noErr
                }
            })
    }

    var devices: InputDeviceReader {
        InputDeviceReader(
            inputUID: { Self.uids[$0] },
            deviceID: { uid in Self.uids.first { $0.value == uid }?.key },
            defaultInputID: { self.state.withLock { $0.defaultID } },
            kind: { id in id == defaultAggregate ? self.state.withLock { $0.kind } : .device },
            isBluetooth: { $0 == headset },
            isCutOff: { uid in uid == builtInUID && self.state.withLock { $0.lidIsClosed } })
    }
}
