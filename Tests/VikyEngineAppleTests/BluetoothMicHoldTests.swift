import Dispatch
import Testing
import os

@testable import VikyEngineAppleAudio

@MainActor
struct BluetoothMicHoldTests {
    @Test func persistentStreamsDoNotMaskNewOrRestartedPlayback() {
        let browser = BluetoothMicHoldHAL.Playback([1])
        #expect(browser.permitsHold([1]))
        #expect(!browser.permitsHold([1, 2]))
        #expect(browser.permitsHold([]))
        #expect(!browser.permitsHold([1]))
        #expect(!BluetoothMicHoldHAL.Playback([]).permitsHold(nil))
    }

    @Test func ordinaryStopWithoutArmDoesNotStartHardware() async {
        let fixture = HoldFixture()

        fixture.hold.beginIdle()
        await fixture.drain()

        #expect(fixture.hardware.requestedUIDs.isEmpty)
        #expect(!fixture.hold.isHolding)
    }

    @Test(arguments: [true, false])
    func defaultChangedBeforeHardwareAdmission(requiresSystemDefault: Bool) async {
        let fixture = HoldFixture()
        defer { fixture.hold.cancel() }
        fixture.queue.suspend()
        fixture.hold.arm(deviceUID: "headset", requiresSystemDefault: requiresSystemDefault)
        fixture.hardware.defaultInputID.withLock { $0 = 2 }
        fixture.queue.resume()
        await fixture.drain()

        #expect(fixture.hardware.requestedUIDs == ["headset"])
        #expect(fixture.hold.isHolding == !requiresSystemDefault)
    }

    @Test func defaultChangedDuringNativeStartDiscardsLateOpen() async {
        let fixture = HoldFixture()
        let hardware = fixture.hardware
        let defaultInputID = hardware.defaultInputID
        hardware.onStart.withLock { $0 = { defaultInputID.withLock { $0 = 2 } } }
        var changes: [Bool] = []
        fixture.hold.onChange = { changes.append($0) }
        fixture.hold.arm(deviceUID: "headset", requiresSystemDefault: true)
        await fixture.drain()

        #expect(hardware.closeCount == 1)
        #expect(fixture.hold.isHolding == false)
        #expect(changes.isEmpty)
    }

    @Test func changedDefaultClosesAnExistingIdleHold() async throws {
        let fixture = HoldFixture()
        let hold = fixture.hold
        defer { hold.cancel() }
        hold.arm(deviceUID: "headset", requiresSystemDefault: true)
        await fixture.drain()
        try #require(hold.isHolding)
        hold.beginIdle()
        fixture.hardware.defaultInputID.withLock { $0 = 2 }
        try await waitForRelease(hold)
        #expect(fixture.hardware.closeCount == 1)
    }

    @Test func aSameUIDRepeatCannotKeepAnIdleHoldAfterTheDefaultChanges() async throws {
        let fixture = HoldFixture()
        let hold = fixture.hold
        defer { hold.cancel() }
        hold.arm(deviceUID: "headset", requiresSystemDefault: true)
        await fixture.drain()
        try #require(hold.isHolding)
        hold.beginIdle()
        await fixture.drain()

        fixture.hardware.defaultInputID.withLock { $0 = 2 }
        hold.arm(deviceUID: "headset", requiresSystemDefault: true)
        await fixture.drain()

        #expect(hold.isHolding == false)
        #expect(fixture.hardware.closeCount == 1)
    }

    @Test func sameDeviceRepeatKeepsOnePhysicalHoldAndGetsItsOwnIdleWindow() async throws {
        let fixture = HoldFixture()
        let hold = fixture.hold
        var changes: [Bool] = []
        hold.onChange = { changes.append($0) }
        defer { hold.cancel() }

        hold.arm(deviceUID: "headset")
        hold.arm(deviceUID: "headset")
        await fixture.drain()
        try #require(hold.isHolding)
        hold.beginIdle()
        fixture.advance(seconds: 19)
        await fixture.drain()
        try #require(hold.isHolding)

        hold.arm(deviceUID: "headset")
        await fixture.drain()
        hold.beginIdle()
        fixture.advance(seconds: 1)
        await fixture.drain()
        #expect(hold.isHolding)
        #expect(fixture.hardware.requestedUIDs == ["headset"])
        #expect(fixture.hardware.closeCount == 0)

        fixture.advance(seconds: 19)
        try await waitForRelease(hold)
        await fixture.drain()
        #expect(fixture.hardware.requestedUIDs == ["headset"])
        #expect(fixture.hardware.closeCount == 1)
        #expect(changes == [true, false])
    }

    @Test func onlyTheLiveHardwareUIDCanUseTheDirectPath() async throws {
        let fixture = HoldFixture()
        let hold = fixture.hold
        #expect(!hold.holds("headset"))
        hold.arm(deviceUID: "headset")
        await fixture.drain()
        try #require(hold.isHolding)
        hold.beginIdle()
        #expect(hold.holds("headset"))
        #expect(!hold.holds("different"))
        hold.arm(deviceUID: "headset")
        await fixture.drain()
        hold.cancel()
        #expect(!hold.holds("headset"))
        await fixture.drain()
        #expect(!hold.isHolding)
    }

    @Test func aTakeWithoutReadyAudioDoesNotExtendPreviousIdleDeadline() async throws {
        let fixture = HoldFixture()
        let hold = fixture.hold
        defer { hold.cancel() }
        hold.arm(deviceUID: "headset")
        await fixture.drain()
        try #require(hold.isHolding)
        hold.beginIdle()
        fixture.advance(seconds: 19)
        await fixture.drain()
        try #require(hold.isHolding)

        hold.beginIdle()
        fixture.advance(seconds: 1)
        try await waitForRelease(hold)
        #expect(!hold.holds("headset"))
        #expect(fixture.hardware.requestedUIDs == ["headset"])
        #expect(fixture.hardware.closeCount == 1)
    }

    @Test func stopBeforeNativeStartRevokesQueuedSetup() async {
        let fixture = HoldFixture()
        let hold = fixture.hold
        fixture.queue.suspend()

        hold.arm(deviceUID: "headset")
        hold.beginIdle()
        fixture.queue.resume()
        await fixture.drain()

        #expect(fixture.hardware.requestedUIDs.isEmpty)
        #expect(!hold.isHolding)
    }

    @Test func stopDuringNativeStartDiscardsLateOpen() async {
        let fixture = HoldFixture()
        let hold = fixture.hold
        let returnedFromStart = DispatchSemaphore(value: 0)
        let observedStart = AsyncStream<Void>.makeStream()
        fixture.hardware.onStart.withLock {
            $0 = {
                observedStart.continuation.yield(())
                observedStart.continuation.finish()
                _ = returnedFromStart.wait(timeout: .now() + .seconds(2))
            }
        }
        var changes: [Bool] = []
        hold.onChange = { changes.append($0) }
        var startEvents = observedStart.stream.makeAsyncIterator()
        hold.arm(deviceUID: "headset")
        fixture.queue.async { observedStart.continuation.finish() }
        let enteredStart: Void? = await startEvents.next()
        hold.beginIdle()
        returnedFromStart.signal()
        await fixture.drain()

        #expect(enteredStart != nil)
        #expect(fixture.hardware.requestedUIDs == ["headset"])
        #expect(fixture.hardware.closeCount == 1)
        #expect(!hold.isHolding)
        #expect(changes.isEmpty)
    }

    @Test func competingPlaybackOrRouteLossClosesWhileIdleWithoutRetry() async throws {
        let fixture = HoldFixture()
        let hold = fixture.hold
        defer { hold.cancel() }
        hold.arm(deviceUID: "headset")
        await fixture.drain()
        try #require(hold.isHolding)
        hold.beginIdle()

        fixture.hardware.valid.withLock { $0 = false }
        try await waitForRelease(hold)
        fixture.hardware.valid.withLock { $0 = true }
        hold.beginIdle()
        await fixture.drain()

        #expect(fixture.hardware.requestedUIDs == ["headset"])
        #expect(fixture.hardware.closeCount == 1)
    }

    @Test func failedStartStaysClosedUntilASeparateTakeArms() async {
        let fixture = HoldFixture()
        let hold = fixture.hold
        defer { hold.cancel() }
        fixture.hardware.supportsOpen.withLock { $0 = false }
        hold.arm(deviceUID: "headset")
        await fixture.drain()
        hold.arm(deviceUID: "headset")
        hold.beginIdle()
        await fixture.drain()
        #expect(!hold.isHolding)
        #expect(fixture.hardware.requestedUIDs == ["headset"])

        fixture.hardware.supportsOpen.withLock { $0 = true }
        hold.arm(deviceUID: "headset")
        await fixture.drain()
        #expect(hold.isHolding)
        #expect(fixture.hardware.requestedUIDs == ["headset", "headset"])
    }

    @Test func deviceChangeAndCancelClosePhysicalHold() async throws {
        let fixture = HoldFixture()
        let hold = fixture.hold
        defer { hold.cancel() }
        hold.arm(deviceUID: "first")
        await fixture.drain()
        try #require(hold.isHolding)
        hold.beginIdle()
        hold.arm(deviceUID: "second")
        await fixture.drain()
        #expect(fixture.hardware.requestedUIDs == ["first", "second"])
        #expect(fixture.hardware.closeCount == 1)
        #expect(hold.isHolding)

        hold.cancel()
        await fixture.drain()
        #expect(fixture.hardware.closeCount == 2)
        #expect(!hold.isHolding)
    }

    private func waitForRelease(_ hold: BluetoothMicHold) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while hold.isHolding, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!hold.isHolding)
    }
}

@MainActor
private struct HoldFixture {
    let hardware = FakeBluetoothMicHardware()
    let queue = DispatchQueue(label: "test.bluetooth-mic-hold")
    let hold: BluetoothMicHold
    private let time = OSAllocatedUnfairLock(initialState: DispatchTime.now())

    init() {
        let time = self.time
        hold = BluetoothMicHold(hardware: hardware, queue: queue, now: { time.withLock { $0 } })
    }

    func advance(seconds: Int) {
        time.withLock { $0 = $0 + .seconds(seconds) }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            queue.async {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}

private final class FakeBluetoothMicHardware: BluetoothMicHoldHardware, Sendable {
    let defaultInputID = OSAllocatedUnfairLock(initialState: UInt32(1))
    let valid = OSAllocatedUnfairLock(initialState: true)
    let supportsOpen = OSAllocatedUnfairLock(initialState: true)
    let onStart = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let requests = OSAllocatedUnfairLock(initialState: [String]())
    private let closes = OSAllocatedUnfairLock(initialState: 0)

    var requestedUIDs: [String] { requests.withLock { $0 } }
    var closeCount: Int { closes.withLock { $0 } }

    func open(deviceUID: String, requiresSystemDefault: Bool, mayStart: @Sendable () -> Bool)
        -> (any BluetoothMicHoldConnection)?
    {
        requests.withLock { $0.append(deviceUID) }
        guard supportsOpen.withLock({ $0 }), mayStart(),
            BluetoothMicHoldHAL.inputMatches(
                device: 1, requiresSystemDefault: requiresSystemDefault, defaultInput: defaultInputID.withLock { $0 })
        else { return nil }
        onStart.withLock { $0 }?()
        return Connection(
            valid: valid, closes: closes, defaultInputID: defaultInputID, requiresSystemDefault: requiresSystemDefault)
    }

    private struct Connection: BluetoothMicHoldConnection {
        let valid: OSAllocatedUnfairLock<Bool>
        let closes: OSAllocatedUnfairLock<Int>
        let defaultInputID: OSAllocatedUnfairLock<UInt32>
        let requiresSystemDefault: Bool

        func canContinue() -> Bool {
            valid.withLock { $0 }
                && BluetoothMicHoldHAL.inputMatches(
                    device: 1, requiresSystemDefault: requiresSystemDefault,
                    defaultInput: defaultInputID.withLock { $0 })
        }
        func close() { closes.withLock { $0 += 1 } }
    }
}
