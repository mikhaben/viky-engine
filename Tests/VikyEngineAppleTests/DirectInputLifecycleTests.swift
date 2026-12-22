import AVFoundation
import AudioToolbox
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

private let builtIn = AudioDeviceSelection.device(uid: "built-in", modelID: nil)
private let otherBuiltIn = AudioDeviceSelection.device(uid: "other-built-in", modelID: nil)
private let startupLevel: Float = 0.25
private let sessionFailure = EngineFailure(
    module: .audioInput, kind: .recoverable, code: "test-session-failure", message: "the session failed")
private let replacementFailure = EngineFailure(
    module: .audioInput, kind: .recoverable, code: "test-replacement-failure", message: "the replacement did not open")

@Suite("Direct microphone lifecycle", .timeLimit(.minutes(1)))
struct DirectInputLifecycleTests {
    private let hardware = SyntheticHardware()
    private let input: AppleAudioInput
    private let device = ResolvedInputDevice(uid: "built-in", selection: builtIn, match: .exact)

    init() {
        input = AppleAudioInput(permission: {}, findDirectInput: hardware.find)
    }

    private func runQueuedLifecycleWork() async {
        for _ in 0..<50 { await input.setPreferredDevice(builtIn) }
    }

    private func ending(
        of packets: inout AsyncThrowingStream<TimestampedInputPacket, any Error>.Iterator
    ) async -> (delivered: [Int64], failure: EngineFailure?) {
        var delivered: [Int64] = []
        do {
            while let packet = try await packets.next() { delivered.append(packet.startSample) }
            return (delivered, nil)
        } catch {
            return (delivered, error as? EngineFailure)
        }
    }

    @Test("timestamped packets come from the direct microphone, starting with its first buffer")
    func attributedPackets() async throws {
        var packets = try await input.startTimestamped(on: device, capacitySamples: 16_000).makeAsyncIterator()
        await runQueuedLifecycleWork()
        let capture = try #require(hardware.captures.first)
        capture.hear(0.5, milliseconds: 100)

        let first = try await packets.next()
        let second = try await packets.next()
        #expect(first?.samples == Array(repeating: startupLevel, count: 1_600))
        #expect(first?.startSample == 0)
        #expect(first?.deviceUID == "built-in")
        #expect(first?.captureNanoseconds == AudioConvertHostTimeToNanos(hostTime(milliseconds: 0)))
        #expect(second?.samples == Array(repeating: 0.5, count: 1_600))
        #expect(second?.startSample == 1_600)
        #expect(second?.captureNanoseconds == AudioConvertHostTimeToNanos(hostTime(milliseconds: 100)))
        #expect(second?.graphEpoch == first?.graphEpoch)
        #expect(hardware.captures.count == 1)
        #expect(capture.isStopped == false)
        await input.stop()
    }

    @Test(
        "a capture that replaces a missing pin with the system default reports the pin as lost",
        arguments: zip(
            [ResolvedInputDevice.Match.systemDefault, .sameModel],
            [[AudioDevice(id: "missing", name: "missing", modelID: "model")], []]))
    func missingPinReport(match: ResolvedInputDevice.Match, lost: [AudioDevice]) async throws {
        let missing = AudioDeviceSelection.device(uid: "missing", modelID: "model")
        let events = input.deviceEvents()
        var packets = try await input.startTimestamped(
            on: ResolvedInputDevice(uid: "built-in", selection: missing, match: match), capacitySamples: 16_000
        ).makeAsyncIterator()
        let first = try await packets.next()
        await input.stop()

        var reported: [AudioDevice] = []
        for await event in events {
            if case .deviceLost(let device) = event { reported.append(device) }
        }
        #expect(first?.deviceUID == "built-in")
        #expect(reported == lost)
    }

    @Test("a device observer hears the missing pin before the capture opens, and nothing after it cancels")
    func missingPinObserver() async throws {
        let missing = AudioDeviceSelection.device(uid: "missing", modelID: "model")
        let replacement = ResolvedInputDevice(uid: "built-in", selection: missing, match: .systemDefault)
        let lost = AudioDevice(id: "missing", name: "missing", modelID: "model")
        let reported = Mutex<[AudioDevice]>([])
        let cancel = input.observeDeviceEvents {
            return { event in
                if case .deviceLost(let device) = event { reported.withLock { $0.append(device) } }
            }
        }

        _ = try await input.startTimestamped(on: replacement, capacitySamples: 16_000)
        #expect(reported.withLock { $0 } == [lost])
        cancel()
        _ = try await input.startTimestamped(on: replacement, capacitySamples: 16_000)
        #expect(reported.withLock { $0 } == [lost])
        await input.stop()
    }

    @Test("a lost direct graph reopens on its own device, and a failed reopen keeps the sample position")
    func reopenAfterFailure() async throws {
        var packets = try await input.startTimestamped(on: device, capacitySamples: 16_000).makeAsyncIterator()
        await input.setPreferredDevice(builtIn)
        let first = try await packets.next()
        let capture = try #require(hardware.captures.first)
        capture.hear(0.9, milliseconds: 100)
        hardware.failNextOpen()
        hardware.loseOpenDevices()

        let reopened = try await packets.next()
        #expect(reopened?.samples == Array(repeating: startupLevel, count: 1_600))
        #expect(reopened?.startSample == 3_200)
        #expect(reopened?.deviceUID == "built-in")
        let firstEpoch = try #require(first?.graphEpoch)
        let reopenedEpoch = try #require(reopened?.graphEpoch)
        #expect(reopenedEpoch > firstEpoch)
        #expect(capture.isStopped)
        await input.stop()
    }

    @Test("a filtered dictation keeps its stream and sample position across a failed direct switch")
    func failedSwitch() async throws {
        await input.setPreferredDevice(builtIn)
        let stream = try await input.start(filter: { chunk, hostTime in hostTime > 0 ? chunk : nil })
        var chunks = stream.makeAsyncIterator()
        let first = await chunks.next()
        hardware.failNextOpen()
        await input.setPreferredDevice(otherBuiltIn)
        let second = await chunks.next()

        #expect(first?.startSample == 0)
        #expect(second?.startSample == 1_600)
        #expect(hardware.captures.map(\.deviceUID) == ["built-in", "other-built-in"])
        #expect(hardware.captures.map(\.isStopped) == [true, false])
        await input.stop()
        let afterStop = await chunks.next()
        #expect(afterStop == nil)
    }

    @Test(
        "a direct failure follows the audio accepted before it, even when stop wins the race",
        arguments: [true, false])
    func failurePropagation(isReportedBeforeStop: Bool) async throws {
        var packets = try await input.startTimestamped(on: device, capacitySamples: 16_000).makeAsyncIterator()
        let capture = try #require(hardware.captures.first)
        capture.hear(0.5, milliseconds: 100)
        capture.fail(sessionFailure, isReported: isReportedBeforeStop)
        if !isReportedBeforeStop { await input.stop() }

        let end = await ending(of: &packets)
        #expect(end.delivered == [0, 1_600])
        #expect(end.failure == sessionFailure)
        #expect(capture.isStopped)
    }

    @Test("a late failure from a replaced direct capture leaves its successor running")
    func replacedCaptureIsolation() async throws {
        var replaced = try await input.startTimestamped(on: device, capacitySamples: 16_000).makeAsyncIterator()
        var current = try await input.startTimestamped(on: device, capacitySamples: 16_000).makeAsyncIterator()
        let captures = hardware.captures
        try #require(captures.count == 2)
        captures[0].fail(sessionFailure, isReported: true)
        await runQueuedLifecycleWork()
        captures[1].hear(0.5, milliseconds: 100)

        let replacedEnd = await ending(of: &replaced)
        #expect(replacedEnd.failure == TimestampedInputFailure.superseded)
        let first = try await current.next()
        let second = try await current.next()
        #expect(first?.startSample == 1_600)
        #expect(second?.startSample == 3_200)
        #expect(captures.map(\.isStopped) == [true, false])
        await input.stop()
    }

    @Test("cancelling a packet reader releases the direct microphone")
    func cancelledReader() async throws {
        let packets = try await input.startTimestamped(on: device, capacitySamples: 16_000)
        let capture = try #require(hardware.captures.first)
        let reader = Task { for try await _ in packets {} }
        reader.cancel()
        await capture.waitUntilStopped()
        #expect(capture.isStopped)
        _ = await reader.result
    }

    @Test("dropping the packet stream releases the direct microphone")
    func droppedStream() async throws {
        _ = try await input.startTimestamped(on: device, capacitySamples: 16_000)
        let capture = try #require(hardware.captures.first)
        await capture.waitUntilStopped()
        #expect(capture.isStopped)
    }

    @Test(
        "a quiet direct default follows the hardware default through a failed open and ignores old callbacks",
        arguments: [false, true])
    func quietDefaultChange(cancel: Bool) async throws {
        let stream = try await input.startTimestamped(on: hardware.defaultDevice, capacitySamples: 16_000)
        var packets = stream.makeAsyncIterator()
        let originalToken = try #require(hardware.defaultListener)
        let original = try #require(hardware.captures.first)
        let initial = try #require(try await packets.next())
        hardware.failNextOpen()
        hardware.changeDefault(to: "other-built-in", notifying: true)
        await original.waitUntilStopped()
        original.fail(sessionFailure, isReported: true)
        let switched = try #require(try await packets.next())
        let successor = try #require(hardware.captures.last)
        #expect(switched.deviceUID == "other-built-in")
        #expect(switched.startSample == 1_600)
        #expect(switched.graphEpoch > initial.graphEpoch)
        #expect(original.isStopped)
        #expect(hardware.defaultListener != nil)
        #expect(hardware.defaultListener != originalToken)

        original.fail(sessionFailure, isReported: true)
        DeviceEventRegistration.receiveCallback(for: originalToken)
        successor.hear(0.5, milliseconds: 100)
        let continuing = try #require(try await packets.next())
        #expect(continuing.graphEpoch == switched.graphEpoch)
        if cancel {
            let reader = Task { for try await _ in stream {} }
            reader.cancel()
            _ = await reader.result
            await successor.waitUntilStopped()
        } else {
            await input.stop()
        }
        #expect(await input.boundDeviceUID() == nil)
        #expect(hardware.defaultListener == nil)
        #expect(successor.isStopped)
    }

    @Test("a failed default listener refuses to start the microphone")
    func defaultListenerFailure() async {
        hardware.refuseDefaultListener()
        do {
            _ = try await input.startTimestamped(on: hardware.defaultDevice, capacitySamples: 16_000)
            Issue.record("direct System Default opened without observing the default")
            await input.stop()
        } catch {
            #expect(error.code == "input-device-changed")
        }
        #expect(hardware.captures.isEmpty)
    }

    @Test("a default change during listener installation refuses the stale microphone before it starts")
    func defaultChangedDuringInstall() async {
        hardware.changeDefaultOnInstall(to: "other-built-in")
        do {
            _ = try await input.startTimestamped(on: hardware.defaultDevice, capacitySamples: 16_000)
            Issue.record("the replaced default microphone opened")
            await input.stop()
        } catch {
            #expect(error == TimestampedInputFailure.deviceLost("built-in"))
        }
        #expect(hardware.captures.isEmpty)
        #expect(hardware.defaultListener == nil)
    }

    @Test("a direct failure caused by the default change rebuilds before the notification")
    func failureBeforeDefaultNotice() async throws {
        var packets = try await input.startTimestamped(
            on: hardware.defaultDevice, capacitySamples: 16_000
        ).makeAsyncIterator()
        let original = try #require(hardware.captures.first)
        let initial = try #require(try await packets.next())
        hardware.failNextOpen(replacementFailure)
        hardware.changeDefault(to: "other-built-in", notifying: false)
        original.fail(sessionFailure, isReported: true)
        let switched = try #require(try await packets.next())
        #expect(switched.deviceUID == "other-built-in")
        #expect(switched.graphEpoch > initial.graphEpoch)
        await input.stop()
        #expect(try await packets.next() == nil)
    }

    @Test(
        "Stop reports the failed handoff while waiting to reopen a direct default",
        arguments: [RetryInterruption.failureFirst, .defaultFirst, .onlyReplacementFailed])
    func stopDuringRetry(_ interruption: RetryInterruption) async throws {
        var packets = try await input.startTimestamped(
            on: hardware.defaultDevice, capacitySamples: 16_000
        ).makeAsyncIterator()
        let original = try #require(hardware.captures.first)
        #expect(try await packets.next()?.deviceUID == "built-in")

        hardware.failNextOpen(replacementFailure)
        hardware.changeDefault(to: "other-built-in", notifying: interruption != .failureFirst)
        if interruption == .failureFirst { original.fail(sessionFailure, isReported: true) }
        await hardware.waitForFailedOpen()
        if interruption == .defaultFirst { original.fail(sessionFailure, isReported: true) }
        await input.stop()

        let stopped = await ending(of: &packets)
        #expect(stopped.delivered.isEmpty)
        #expect(stopped.failure == (interruption == .onlyReplacementFailed ? replacementFailure : sessionFailure))
        #expect(hardware.captures.count == 1)

        var next = try await input.startTimestamped(
            on: hardware.defaultDevice, capacitySamples: 16_000
        ).makeAsyncIterator()
        #expect(try await next.next()?.deviceUID == "other-built-in")
        await input.stop()
        #expect(try await next.next() == nil)
    }

    @Test("Stop reports a failed replacement even when there was no detached direct capture")
    func stopDuringEngineRetry() async throws {
        let attempts = Mutex(0)
        let engineInput = AppleAudioInput(
            permission: {},
            findDirectInput: { (_, _, _) throws(EngineFailure) in
                let attempt = attempts.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 2 { throw replacementFailure }
                return nil
            }, opensGraph: false)
        var packets = try await engineInput.startTimestamped(
            on: hardware.defaultDevice, capacitySamples: 16_000
        ).makeAsyncIterator()
        await engineInput.setPreferredDevice(otherBuiltIn)
        await engineInput.stop()
        #expect(attempts.withLock { $0 } == 2)
        let stopped = await ending(of: &packets)
        #expect(stopped.failure == replacementFailure)
    }

    @Test("a replacement that fails verification stays unpublished and Stop reports its loss")
    func failedReplacementVerification() async throws {
        var packets = try await input.startTimestamped(
            on: hardware.defaultDevice, capacitySamples: 16_000
        ).makeAsyncIterator()
        #expect(try await packets.next()?.deviceUID == "built-in")
        hardware.failNextAdoption()
        hardware.changeDefault(to: "other-built-in", notifying: true)
        await hardware.waitForFailedAdoption()
        await input.stop()

        let replacement = try #require(hardware.captures.last)
        #expect(replacement.deviceUID == "other-built-in")
        #expect(replacement.isDelivering == false)
        #expect(replacement.isStopped)
        let stopped = await ending(of: &packets)
        #expect(stopped.delivered.isEmpty)
        #expect(stopped.failure == TimestampedInputFailure.deviceLost("other-built-in"))
    }

    @Test("stop drains direct packets before slow hardware teardown finishes")
    func stopDrainsBeforeSlowHardwareClose() async throws {
        let teardownStarted = AsyncStream<Void>.makeStream()
        let teardownGate = DispatchSemaphore(value: 0)
        hardware.blockDirectStop(
            entered: { teardownStarted.continuation.finish() },
            wait: { teardownGate.wait() })
        var packets = try await input.startTimestamped(on: device, capacitySamples: 16_000).makeAsyncIterator()
        await runQueuedLifecycleWork()
        let capture = try #require(hardware.captures.first)
        capture.hear(0.5, milliseconds: 100)

        let stopTask = Task { await input.stop() }
        for await _ in teardownStarted.stream {}
        let drained = await ending(of: &packets)
        #expect(drained.delivered == [0, 1_600])
        #expect(drained.failure == nil)
        #expect(capture.isStopped == false)

        teardownGate.signal()
        await stopTask.value
        #expect(capture.isStopped)
    }

    enum RetryInterruption {
        case failureFirst
        case defaultFirst
        case onlyReplacementFailed
    }
}

private func hostTime(milliseconds: UInt64) -> UInt64 {
    AudioConvertNanosToHostTime(1_000_000_000 + milliseconds * 1_000_000)
}

private final class SyntheticHardware: Sendable {
    private struct State {
        var captures: [SyntheticCapture] = []
        var targets = 0
        var lostTargets = 0
        var failingOpens: [EngineFailure] = []
        var failNextAdoption = false
        var defaultUID = "built-in"
        var defaultListener: UInt?
        var defaultListenerStatus: OSStatus = noErr
        var defaultOnInstall: String?
        var stopHook: (entered: @Sendable () -> Void, wait: @Sendable () -> Void)?
    }

    private let state = Mutex(State())
    private let failedOpens = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private let failedAdoptions = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))

    var captures: [SyntheticCapture] { state.withLock { $0.captures } }
    var defaultListener: UInt? { state.withLock { $0.defaultListener } }
    var defaultDevice: ResolvedInputDevice {
        ResolvedInputDevice(uid: state.withLock { $0.defaultUID }, selection: .systemDefault, match: .systemDefault)
    }

    func changeDefault(to uid: String, notifying: Bool) {
        let listener = state.withLock { state in
            state.defaultUID = uid
            return state.defaultListener
        }
        if notifying, let listener { DeviceEventRegistration.receiveCallback(for: listener) }
    }

    func refuseDefaultListener() { state.withLock { $0.defaultListenerStatus = kAudioUnitErr_InvalidProperty } }
    func changeDefaultOnInstall(to uid: String) { state.withLock { $0.defaultOnInstall = uid } }

    var defaultInputSource: DeviceListSource {
        DeviceListSource(
            devices: { [] },
            addListener: { token in
                self.state.withLock { state in
                    if state.defaultListenerStatus == noErr {
                        state.defaultListener = token
                        if let uid = state.defaultOnInstall { state.defaultUID = uid }
                        state.defaultOnInstall = nil
                    }
                    return state.defaultListenerStatus
                }
            },
            removeListener: { token in
                self.state.withLock { state in
                    if state.defaultListener == token { state.defaultListener = nil }
                    return noErr
                }
            })
    }

    func failNextOpen(_ error: EngineFailure = sessionFailure) { state.withLock { $0.failingOpens.append(error) } }

    func waitForFailedOpen() async {
        for await _ in failedOpens.stream { return }
    }

    func failNextAdoption() { state.withLock { $0.failNextAdoption = true } }

    func waitForFailedAdoption() async {
        for await _ in failedAdoptions.stream { return }
    }

    func loseOpenDevices() { state.withLock { $0.lostTargets = $0.targets } }

    func blockDirectStop(entered: @escaping @Sendable () -> Void, wait: @escaping @Sendable () -> Void) {
        state.withLock { $0.stopHook = (entered, wait) }
    }

    func find(
        _ selection: AudioDeviceSelection, _ meetingCapture: Bool, _ timestamped: TimestampedInputRoute?
    ) throws(EngineFailure) -> DirectInputTarget? {
        let uid =
            switch selection {
            case .device(let uid, _): uid
            case .systemDefault: state.withLock { $0.defaultUID }
            }
        guard !meetingCapture else {
            throw EngineFailure(
                module: .audioInput, kind: .recoverable, code: "test-no-hardware",
                message: "this test input has only direct microphones")
        }
        let (target, failsAdoption) = state.withLock { state in
            state.targets += 1
            defer { state.failNextAdoption = false }
            return (state.targets, state.failNextAdoption)
        }
        let bindingChecks = Mutex(0)
        let boundUID = uid == "missing" ? "built-in" : uid
        return DirectInputTarget(
            deviceID: 1,
            deviceUID: boundUID,
            isStillBound: {
                if failsAdoption {
                    let checks = bindingChecks.withLock { count in
                        count += 1
                        return count
                    }
                    if checks == 3 {
                        self.failedAdoptions.continuation.yield(())
                        return false
                    }
                }
                return self.state.withLock {
                    target > $0.lostTargets && (selection != .systemDefault || $0.defaultUID == boundUID)
                }
            },
            open: { (tap, onFailure) throws(EngineFailure) in
                try self.open(uid: boundUID, tap: tap, hasStartupPCM: !failsAdoption, onFailure: onFailure)
            }, defaultInputSource: defaultInputSource)
    }

    private func open(
        uid: String, tap: CaptureTap, hasStartupPCM: Bool, onFailure: @escaping @Sendable (EngineFailure) -> Void
    ) throws(EngineFailure) -> DirectCapture {
        let failure = state.withLock { state in
            state.failingOpens.isEmpty ? nil : state.failingOpens.removeFirst()
        }
        if let failure {
            failedOpens.continuation.yield(())
            throw failure
        }
        let hook = state.withLock { $0.stopHook }
        let capture = SyntheticCapture(deviceUID: uid, tap: tap, onFailure: onFailure)
        if hasStartupPCM { capture.hear(startupLevel, milliseconds: 0) }
        state.withLock { $0.captures.append(capture) }
        return DirectCapture(
            beginDelivery: { capture.beginDelivery() },
            failure: { capture.failure },
            stopDelivery: { capture.stopDelivery() },
            stop: {
                capture.stopDelivery()
                hook?.entered()
                hook?.wait()
                capture.stop()
            })
    }
}

private final class SyntheticCapture: Sendable {
    private struct Sound {
        let level: Float
        let hostTime: UInt64
    }

    private struct State {
        var pending: [Sound] = []
        var isDelivering = false
        var isStopped = false
        var failure: EngineFailure?
    }

    let deviceUID: String
    private let tap: CaptureTap
    private let onFailure: @Sendable (EngineFailure) -> Void
    private let state = Mutex(State())
    private let stopSignal = AsyncStream<Void>.makeStream()

    init(deviceUID: String, tap: CaptureTap, onFailure: @escaping @Sendable (EngineFailure) -> Void) {
        self.deviceUID = deviceUID
        self.tap = tap
        self.onFailure = onFailure
    }

    var isStopped: Bool { state.withLock { $0.isStopped } }
    var isDelivering: Bool { state.withLock { $0.isDelivering } }
    var failure: EngineFailure? { state.withLock { $0.failure } }

    func hear(_ level: Float, milliseconds: UInt64) {
        let sound = Sound(level: level, hostTime: hostTime(milliseconds: milliseconds))
        let isDelivering = state.withLock { state in
            if !state.isDelivering { state.pending.append(sound) }
            return state.isDelivering
        }
        if isDelivering { deliver(sound) }
    }

    func beginDelivery() {
        let pending = state.withLock { state in
            state.isDelivering = true
            defer { state.pending.removeAll() }
            return state.pending
        }
        for sound in pending { deliver(sound) }
    }

    func fail(_ failure: EngineFailure, isReported: Bool) {
        state.withLock { $0.failure = failure }
        if isReported { onFailure(failure) }
    }

    func stopDelivery() {
        state.withLock { $0.isDelivering = false }
    }

    func stop() {
        state.withLock { $0.isStopped = true }
        stopSignal.continuation.finish()
    }

    func waitUntilStopped() async {
        for await _ in stopSignal.stream {}
    }

    private func deliver(_ sound: Sound) {
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600),
            let data = buffer.floatChannelData
        else { preconditionFailure("the 16 kHz mono format always builds a buffer") }
        buffer.frameLength = 1_600
        for frame in 0..<1_600 { data[0][frame] = sound.level }
        tap.consume(buffer, hostTime: sound.hostTime)
    }
}
