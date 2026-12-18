import AVFoundation
import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

private func oneShotOutputCount(_ buffer: AVAudioPCMBuffer, outFormat: AVAudioFormat) async -> Int? {
    let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
    let tap = CaptureTap(outFormat: outFormat, sink: continuation, startSample: 0)
    tap.consume(buffer)
    continuation.finish()

    var count = 0
    for await chunk in stream { count += chunk.samples.count }
    return count > 0 ? count : nil
}

private func denyAfterProbe(
    _ probe: PermissionProbe, failure: EngineFailure
) async throws(EngineFailure) {
    await probe.enter()
    await probe.leave()
    throw failure
}

/// Records the one permission request without calling TCC, and wakes a test when it happens.
private final class PermissionRequesterRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func record() {
        let waiter: CheckedContinuation<Void, Never>?
        lock.lock()
        count += 1
        waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume()
    }

    func waitUntilCalled() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if count > 0 {
                lock.unlock()
                continuation.resume()
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    var calls: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private actor PermissionProbe {
    private var active = 0
    private var maximumActive = 0
    private var firstReady = false
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private var firstRelease: CheckedContinuation<Void, Never>?

    func enter() async {
        active += 1
        maximumActive = max(maximumActive, active)
        if !firstReady {
            firstReady = true
            firstWaiter?.resume()
            firstWaiter = nil
            await withCheckedContinuation { firstRelease = $0 }
        }
    }

    func leave() {
        active -= 1
    }

    func waitForFirst() async {
        if firstReady { return }
        await withCheckedContinuation { firstWaiter = $0 }
    }

    func releaseFirst() {
        firstRelease?.resume()
        firstRelease = nil
    }

    func peak() -> Int { maximumActive }
}

/// CI-safe by construction: nothing here opens a capture graph, so nothing here can prompt for
/// microphone access or depend on a machine having a microphone at all. Device enumeration reads HAL
/// properties (no TCC involvement) and tolerates an empty list; the detector is pure; the input is
/// only ever constructed and asked questions that do not touch hardware.
struct AppleAudioTests {

    // MARK: - Device catalog

    @Test func enumeratedDevicesAreAllIdentifiable() throws {
        // An empty list is a legitimate answer on a headless runner, so the assertion is about the
        // shape of what comes back rather than how much of it there is.
        for device in try AudioDeviceCatalog.devices() {
            #expect(device.id.isEmpty == false)
            #expect(device.name.isEmpty == false)
        }
    }

    @Test func aPresentDeviceUIDResolvesToAHALIdentifier() throws {
        guard let device = try AudioDeviceCatalog.devices().first else { return }  // headless
        #expect(AudioDeviceCatalog.audioDeviceID(forUID: device.id) != nil)
    }

    @Test func anAbsentDeviceUIDResolvesToNil() {
        #expect(AudioDeviceCatalog.audioDeviceID(forUID: "viky-engine-no-such-device") == nil)
    }

    @Test func seededDeviceDiffReportsTheRemovedDevice() {
        let previous = [AudioDevice(id: "mic", name: "Mic"), AudioDevice(id: "other", name: "Other")]
        let current = [AudioDevice(id: "other", name: "Other")]
        #expect(
            AppleAudioInput.deviceEvent(previous: previous, current: current)
                == .deviceLost(AudioDevice(id: "mic", name: "Mic")))
    }

    @Test func aSecondDeviceSubscriberFinishesTheFirstAndStopFinishesTheLast() async {
        let input = AppleAudioInput()
        let first = input.deviceEvents()
        let firstFinished = Task { () -> Bool in
            for await _ in first {}
            return true
        }
        _ = input.deviceEvents()
        await input.stop()
        #expect(await firstFinished.value)
    }

    // MARK: - AppleAudioInput

    @Test func constructingAndConfiguringNeverTouchesTheGraph() async {
        let input = AppleAudioInput()
        // The engine is built in `start()`, which this suite never calls: setting a preference on a
        // stopped input records it and nothing more, and stopping one that never started is a no-op.
        await input.setPreferredDevice(.device(uid: "viky-engine-no-such-device", modelID: "nope"))
        await input.stop()
        await input.stop()
    }

    /// `ClaimedAudioInput.start()` re-asserts the preference on every start, so "the same device
    /// again" is the common call, not the rare one. Rebuilding on it tears down a live graph,
    /// reopens the device, and rewires the new graph to the outgoing take's sink.
    @Test func reselectingTheSameDeviceDoesNotRebuildTheGraph() {
        let same = AudioDeviceSelection.device(uid: "mic-a", modelID: "model-a")
        let other = AudioDeviceSelection.device(uid: "mic-b", modelID: "model-b")

        #expect(
            !AppleAudioInput.rebuildIsRequired(
                selection: same, current: same, built: same, hasLiveGraph: true))
        #expect(
            AppleAudioInput.rebuildIsRequired(
                selection: other, current: same, built: same, hasLiveGraph: true))
        #expect(
            !AppleAudioInput.rebuildIsRequired(
                selection: .systemDefault, current: .systemDefault, built: .systemDefault,
                hasLiveGraph: true))
        // Nothing to rebuild before `start()` has opened one.
        #expect(
            !AppleAudioInput.rebuildIsRequired(
                selection: other, current: same, built: same, hasLiveGraph: false))
        // A rebuild that failed cleared `built`; re-selecting the same device must recover it.
        #expect(
            AppleAudioInput.rebuildIsRequired(
                selection: same, current: same, built: nil, hasLiveGraph: true))
    }

    @Test func pushedSamplesAreRefused() async {
        // Hardware-owned: the refusal is what the session turns into `push-rejected`.
        #expect(await AppleAudioInput().push([0, 0, 0]) == false)
    }

    @Test func aTapCountsAsDeliveringOnlyOnceAChunkReachesTheSink() {
        // The capture watchdog rebuilds a graph that has delivered no chunks, so the count has to
        // mean "a chunk went downstream", not "a buffer arrived". A graph whose buffers all fail to
        // convert produces no audio and must still be rebuilt, not mistaken for a live silent room.
        guard let inFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
            let outFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { return }
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        let tap = CaptureTap(
            outFormat: outFormat, sink: continuation, startSample: 0)
        #expect(tap.deliveredChunks == 0)

        guard let empty = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 4_096) else { return }
        empty.frameLength = 0
        tap.consume(empty)
        #expect(tap.deliveredChunks == 0)

        guard let buffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 4_096),
            let channel = buffer.floatChannelData
        else { return }
        buffer.frameLength = 4_096
        for frame in 0..<4_096 { channel[0][frame] = 0.25 }
        tap.consume(buffer)
        #expect(tap.deliveredChunks > 0)

        continuation.finish()
        _ = stream
    }

    @Test func aTapForwardingOnlyZeroesReportsNoSignal() {
        // The other half of the watchdog's test. A muted device and a closed-lid built-in microphone
        // both keep the tap running while every sample is zero, which is how a meeting recorded 21 s
        // of digital silence; treating those chunks as signal would leave the graph unrebuilt and
        // the failure unreported.
        guard let inFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
            let outFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { return }
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        let tap = CaptureTap(
            outFormat: outFormat, sink: continuation, startSample: 0)

        guard let silence = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 4_096) else { return }
        silence.frameLength = 4_096  // freshly allocated buffers are already zero-filled
        tap.consume(silence)
        tap.consume(silence)
        #expect(tap.deliveredChunks > 0)
        #expect(tap.hasSignal == false)

        // A single non-zero sample anywhere in a chunk is enough: a live microphone's noise floor
        // clears this on the first real callback, so a quiet room is never mistaken for a dead one.
        guard let voiced = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 4_096),
            let channel = voiced.floatChannelData
        else { return }
        voiced.frameLength = 4_096
        channel[0][2_048] = 0.001
        tap.consume(voiced)
        #expect(tap.hasSignal)

        continuation.finish()
        _ = stream
    }

    @Test("a tap converts buffers whose format changes mid-capture")
    func aTapRebuildsItsConverterWhenTheBufferFormatChanges() async throws {
        guard let firstFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
            let secondFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
            let outFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { return }
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        let tap = CaptureTap(outFormat: outFormat, sink: continuation, startSample: 0)

        guard let first = AVAudioPCMBuffer(pcmFormat: firstFormat, frameCapacity: 48_000),
            let firstChannel = first.floatChannelData,
            let second = AVAudioPCMBuffer(pcmFormat: secondFormat, frameCapacity: 44_100),
            let secondChannel = second.floatChannelData
        else { return }
        first.frameLength = 48_000
        second.frameLength = 44_100
        for frame in 0..<48_000 { firstChannel[0][frame] = 0.25 }
        for frame in 0..<44_100 { secondChannel[0][frame] = 0.25 }

        let expectedFirst = await oneShotOutputCount(first, outFormat: outFormat)
        let expectedSecond = await oneShotOutputCount(second, outFormat: outFormat)
        #expect(expectedFirst != nil)
        #expect(expectedSecond != nil)
        guard let expectedFirst, let expectedSecond else { return }

        tap.consume(first)
        tap.consume(second)
        continuation.finish()

        var chunks: [AudioChunk] = []
        for await chunk in stream { chunks.append(chunk) }
        #expect(chunks.count == 2)
        // Each one-second input has a 16,000-frame resample ratio. Fresh converters establish the
        // platform's filter priming for each source format, so the main tap must match both counts.
        #expect(chunks.map(\.samples.count) == [expectedFirst, expectedSecond])
    }

    @Test func dictationStartNeverArmsTheCaptureWatchdog() async throws {
        let input = AppleAudioInput(permission: {}, opensGraph: false)
        _ = try await input.start()
        #expect(input.captureWatchdogArmCount == 0)
        await input.stop()

        _ = try await input.startMeetingCapture(device: .systemDefault)
        #expect(input.captureWatchdogArmCount == 1)
        await input.stopMeetingCapture()
    }

    @Test("switching the device under a meeting keeps the capture watchdog on the new graph")
    func aMeetingDeviceSwitchRearmsTheCaptureWatchdog() async throws {
        let input = AppleAudioInput(permission: {}, opensGraph: false)
        _ = try await input.startMeetingCapture(device: .systemDefault)
        await input.setPreferredDevice(.device(uid: "headset", modelID: nil))
        #expect(input.captureWatchdogArmCount == 2)
        await input.stopMeetingCapture()

        _ = try await input.start()
        await input.setPreferredDevice(.systemDefault)
        #expect(input.captureWatchdogArmCount == 2)
        await input.stop()
    }

    @Test func onlyMeetingCaptureGivesVoiceProcessingARenderPath() async throws {
        let input = AppleAudioInput(permission: {}, opensGraph: false)
        _ = try await input.startMeetingCapture(device: .systemDefault)
        #expect(input.connectsVoiceProcessingRenderPath)
        await input.stopMeetingCapture()

        _ = try await input.start()
        #expect(input.connectsVoiceProcessingRenderPath == false)
        await input.stop()
    }

    @Test func concurrentStartsSerializePermissionBeforeGraphMutation() async {
        let probe = PermissionProbe()
        let denied = EngineFailure(
            module: .audioInput, kind: .recoverable, code: "test-permission-denied", message: "denied")
        let permission: @Sendable () async throws(EngineFailure) -> Void = {
            try await denyAfterProbe(probe, failure: denied)
        }
        let input = AppleAudioInput(permission: permission)

        let first = Task { () -> Bool in
            do {
                _ = try await input.start()
                return false
            } catch {
                return true
            }
        }
        await probe.waitForFirst()
        let second = Task { () -> Bool in
            do {
                _ = try await input.start()
                return false
            } catch {
                return true
            }
        }
        await probe.releaseFirst()

        #expect(await first.value)
        #expect(await second.value)
        #expect(await probe.peak() == 1)
    }

    @Test(arguments: [AVAuthorizationStatus.denied, .restricted])
    func deniedPermissionReportsAnEngineFact(status: AVAuthorizationStatus) async throws {
        let requester = PermissionRequesterRecorder()
        do {
            try await MicPermission.ensure(status: { status }, requester: { _, _ in requester.record() })
            Issue.record("unavailable microphone access should fail")
        } catch let failure as EngineFailure {
            #expect(failure.module == .audioInput)
            #expect(failure.kind == .recoverable)
            #expect(failure.code == "mic-denied")
            let message = failure.message.lowercased()
            #expect(message.contains("microphone"))
            #expect(message.contains("denied"))
            #expect(message.contains("settings") == false)
            #expect(message.contains("hotkey") == false)
        }
        #expect(requester.calls == 0)
    }

    @Test func permissionWaitAbortsOnCancellation() async {
        let plainRecorder = PermissionRequesterRecorder()
        let duplexRecorder = PermissionRequesterRecorder()
        let plain = Task {
            try await MicPermission.ensure(
                status: { .notDetermined }, requester: { _, _ in plainRecorder.record() })
        }
        let duplex = Task {
            try await MicPermission.ensure(
                status: { .notDetermined }, requester: { _, _ in duplexRecorder.record() })
        }

        await plainRecorder.waitUntilCalled()
        await duplexRecorder.waitUntilCalled()
        plain.cancel()
        duplex.cancel()

        do {
            try await plain.value
            Issue.record("plain microphone permission wait ignored cancellation")
        } catch is CancellationError {
        } catch {
            Issue.record("plain permission returned an unexpected error: \(error)")
        }
        do {
            try await duplex.value
            Issue.record("duplex microphone permission wait ignored cancellation")
        } catch is CancellationError {
        } catch {
            Issue.record("duplex permission returned an unexpected error: \(error)")
        }
        #expect(plainRecorder.calls <= 1)
        #expect(duplexRecorder.calls <= 1)
    }

    @Test func grantedStatusShortCircuitsWithoutRequest() async throws {
        let plainRecorder = PermissionRequesterRecorder()
        let duplexRecorder = PermissionRequesterRecorder()
        try await MicPermission.ensure(
            status: { .authorized }, requester: { _, _ in plainRecorder.record() })
        try await MicPermission.ensure(
            status: { .authorized }, requester: { _, _ in duplexRecorder.record() })
        #expect(plainRecorder.calls == 0)
        #expect(duplexRecorder.calls == 0)
    }

    @Test func theContractSeesTheSameDevicesAsTheCatalog() async throws {
        let viaContract = try await AppleAudioInput().devices()
        let viaCatalog = try AudioDeviceCatalog.devices()
        #expect(viaContract == viaCatalog)
    }

    // MARK: - AppleAudioOutput

    @Test func constructingAndStoppingOutputNeverTouchesTheGraph() async {
        let output = AppleAudioOutput()
        await output.setPreferredDevice(.device(uid: "viky-engine-no-such-output", modelID: "nope"))
        await output.stop()
        await output.stop()
    }

    @Test func outputEnqueueBeforeBeginIsNamedWithoutOpeningAGraph() async {
        do {
            try await AppleAudioOutput().enqueue([0], sampleRate: 16_000)
            Issue.record("output enqueue before begin unexpectedly succeeded")
        } catch {
            let failure = error
            #expect(failure.module == .audioOutput)
            #expect(failure.code == "audio-output-no-utterance")
        }
    }

    @Test func outputFlushBeforeBeginIsIdempotentAndReturnsZero() async {
        let output = AppleAudioOutput()
        #expect(await output.flush() == 0)
        #expect(await output.flush() == 0)
        await output.stop()
    }

    @Test func outputDevicesUseTheOutputCatalogAndTolerateEmptyHardware() async throws {
        // macOS materializes transient `CADefaultDeviceAggregate-…` devices between two live HAL
        // reads, so the comparison filters them: the signal here is scope routing (output, never
        // input), not agreement about ephemeral system artifacts.
        func stable(_ devices: [AudioDevice]) -> [AudioDevice] {
            devices.filter { !$0.id.hasPrefix("CADefaultDeviceAggregate") }
        }
        let viaContract = try await AppleAudioOutput().devices()
        let viaCatalog = try AudioDeviceCatalog.devices(scope: .output)
        #expect(stable(viaContract) == stable(viaCatalog))
        for device in viaCatalog {
            #expect(!device.id.isEmpty)
            #expect(!device.name.isEmpty)
        }
    }

    @Test func outputRateValidationIsAvailableWithoutOpeningAGraph() {
        do {
            try AudioOutputValidation.validateRate(.nan)
            Issue.record("NaN output rate unexpectedly succeeded")
        } catch {
            #expect(error.code == "audio-output-rate")
            #expect(error.module == .audioOutput)
        }
    }

    // MARK: - AppleVoiceProcessingAudio

    @Test func constructingAndStoppingDuplexNeverTouchesTheGraph() async {
        let duplex = AppleVoiceProcessingAudio()
        await duplex.input.setPreferredDevice(.device(uid: "viky-engine-no-such-input", modelID: "nope"))
        await duplex.output.setPreferredDevice(.device(uid: "viky-engine-no-such-output", modelID: "nope"))
        await duplex.input.stop()
        await duplex.output.stop()
        await duplex.input.stop()
        await duplex.output.stop()
    }

    @Test func duplexInputIsHardwareOwnedAndRefusesPushes() async {
        #expect(await AppleVoiceProcessingAudio().input.push([0, 0, 0]) == false)
    }

    @Test func duplexConfigChangeVerdictIgnoresBenignEcho() {
        let unchanged = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let changed = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        #expect(
            ConfigChangeVerdict.evaluate(
                tapFormat: unchanged, currentFormat: unchanged, engineIsRunning: true,
                captureActive: true) == .ignore)
        #expect(
            ConfigChangeVerdict.evaluate(
                tapFormat: unchanged, currentFormat: changed, engineIsRunning: true,
                captureActive: true) == .endStream)
    }

    /// A notification already queued on the observer's private queue still runs after
    /// `removeObserver`. With no live consumer it must not restart a graph that was just stopped.
    @Test func configChangeVerdictIgnoresAStoppedGraphWithNoLiveConsumer() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        #expect(
            ConfigChangeVerdict.evaluate(
                tapFormat: format, currentFormat: format, engineIsRunning: false,
                captureActive: false) == .ignore)
        #expect(
            ConfigChangeVerdict.evaluate(
                tapFormat: format, currentFormat: format, engineIsRunning: false,
                captureActive: true) == .restart)
    }

    @Test func duplexOutputEnqueueBeforeBeginIsNamedWithoutOpeningAVPIOGraph() async {
        let duplex = AppleVoiceProcessingAudio()
        do {
            try await duplex.output.enqueue([0], sampleRate: 16_000)
            Issue.record("duplex output enqueue before begin unexpectedly succeeded")
        } catch {
            #expect(error.module == .audioOutput)
            #expect(error.code == "audio-output-no-utterance")
        }
    }

    @Test func duplexSidesAreDistinctAndExposeTheirCatalogScopes() async throws {
        // HAL device lists can change while an audio object is being created. Inject one snapshot
        // so this contract test checks scope routing rather than racing live hardware enumeration.
        let snapshot = AudioDeviceCatalogSnapshot(
            input: try AudioDeviceCatalog.devices(scope: .input),
            output: try AudioDeviceCatalog.devices(scope: .output))
        let duplex = AppleVoiceProcessingAudio(deviceSnapshot: snapshot)
        let input: any AudioInput = duplex.input
        let output: any AudioOutput = duplex.output
        let inputID = ObjectIdentifier(input as AnyObject)
        let outputID = ObjectIdentifier(output as AnyObject)
        #expect(inputID != outputID)
        let inputDevices = try await input.devices()
        let outputDevices = try await output.devices()
        #expect(inputDevices == snapshot.input)
        #expect(outputDevices == snapshot.output)
    }
}
