@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import VikyEngineCore

private final class ConversionInputBox: @unchecked Sendable {
    let source: AVAudioPCMBuffer
    private let lock = NSLock()
    private var supplied = false
    init(source: AVAudioPCMBuffer) { self.source = source }
    func provide(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard !supplied else {
            status.pointee = .noDataNow
            return nil
        }
        supplied = true
        status.pointee = .haveData
        return source
    }
}

/// macOS 15 Core Audio process-tap capture. The tap is created only after Viky's process object
/// has been resolved, so a failed exclusion can never silently become a global unfiltered tap.
@available(macOS 15.0, *)
final class CoreAudioProcessTapCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.mikeben.viky-engine.meeting-process-tap", qos: .userInteractive)
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let mailbox = TimestampedCaptureMailbox()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var inputEnd: Double?
    private var heldSeconds = 0.0
    /// Host time the current run of exact-zero buffers began; restarted when a silent run ends
    /// without another process playing audio.
    private var silenceSinceHostTime: UInt64?
    private var deliveredSignal = false
    private let otherProcessIsPlayingAudio: @Sendable () -> Bool
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var stopped = false

    /// Parrot measured 15 seconds for an unauthorized process tap to reveal itself through its
    /// steady zero buffers (`Parrot/Parrot/Services/AudioCaptureManager.swift:376-396`).
    private static let silentSignalDeadlineSeconds = 15.0

    /// - Parameter otherProcessIsPlayingAudio: asked when a tap has delivered only exact zeros for
    ///   the deadline. An unauthorized tap and an idle Mac both deliver zeros; only the first
    ///   coincides with another process playing audio, so only then is the tap declared silent.
    init(
        otherProcessIsPlayingAudio: @escaping @Sendable () -> Bool = CoreAudioProcessActivity.otherProcessIsPlayingAudio
    ) {
        self.otherProcessIsPlayingAudio = otherProcessIsPlayingAudio
    }

    func start() async throws -> AsyncThrowingStream<MeetingCapturePacket, Error> {
        try setup()
        return packets()
    }

    /// The capture's packet stream; ends with the capture's terminal failure, if any.
    func packets() -> AsyncThrowingStream<MeetingCapturePacket, Error> {
        AsyncThrowingStream<MeetingCapturePacket, Error>(unfolding: { [mailbox] in
            try await mailbox.next()
        })
    }

    func stop() async {
        queue.sync { teardownLocked() }
        mailbox.finish()
    }

    private func setup() throws {
        let process = try Self.resolveProcessObject()
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: [process])
        description.name = "Viky Meeting System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var newTap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTap)
        guard status == noErr, newTap != kAudioObjectUnknown else {
            throw Self.failure(
                code: "meeting-process-tap-create-failed", message: "Core Audio process tap creation failed")
        }
        tapID = newTap
        do {
            var formatAddress = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            status = AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &size, &asbd)
            guard status == noErr, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0,
                let source = AVAudioFormat(streamDescription: &asbd),
                let converter = AVAudioConverter(from: source, to: targetFormat)
            else {
                throw Self.failure(
                    code: "meeting-process-tap-format-failed",
                    message: "Core Audio process tap format could not be converted")
            }
            sourceFormat = source
            self.converter = converter
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Viky Meeting System Audio",
                kAudioAggregateDeviceUIDKey: "com.mikeben.viky-engine.meeting.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
                ],
            ]
            status = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregateID)
            guard status == noErr, aggregateID != kAudioObjectUnknown else {
                throw Self.failure(
                    code: "meeting-process-tap-aggregate-failed",
                    message: "Core Audio private aggregate device creation failed")
            }
            status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) {
                [weak self] _, inputData, inputTime, _, _ in
                self?.deliver(inputData, timestamp: inputTime.pointee)
            }
            guard status == noErr, ioProcID != nil else {
                throw Self.failure(
                    code: "meeting-process-tap-ioproc-failed", message: "Core Audio process tap IOProc creation failed")
            }
            status = AudioDeviceStart(aggregateID, ioProcID)
            guard status == noErr else {
                throw Self.failure(
                    code: "meeting-process-tap-start-failed", message: "Core Audio process tap device start failed")
            }
            let routeListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.runtimeRouteChanged() }
            let aggregateRateAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            addListener(objectID: aggregateID, address: aggregateRateAddress, listener: routeListener)
            let tapFormatAddress = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            addListener(objectID: tapID, address: tapFormatAddress, listener: routeListener)
            let defaultOutputAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            addListener(
                objectID: AudioObjectID(kAudioObjectSystemObject), address: defaultOutputAddress,
                listener: routeListener)
        } catch {
            queue.sync { teardownLocked() }
            throw error
        }
    }

    static func acquisitionHostTime(_ timestamp: AudioTimeStamp) -> UInt64? {
        guard timestamp.mFlags.contains(.hostTimeValid), timestamp.mHostTime > 0 else { return nil }
        return timestamp.mHostTime
    }

    private func deliver(_ list: UnsafePointer<AudioBufferList>, timestamp: AudioTimeStamp) {
        guard !stopped else { return }
        guard let hostTime = Self.acquisitionHostTime(timestamp), hostTime <= mach_absolute_time() else {
            stopped = true
            mailbox.finish(
                error: Self.failure(
                    code: "meeting-process-tap-invalid-timestamp",
                    message: "Core Audio process tap did not supply a valid input host timestamp"))
            return
        }
        guard let sourceFormat, let converter,
            let source = AVAudioPCMBuffer(
                pcmFormat: sourceFormat, bufferListNoCopy: UnsafeMutablePointer(mutating: list), deallocator: nil),
            source.frameLength > 0
        else { return }
        let start = Self.hostSeconds(hostTime)
        let duration = Double(source.frameLength) / sourceFormat.sampleRate
        if let inputEnd, abs(inputEnd - start) > 1 / targetFormat.sampleRate {
            converter.reset()
            heldSeconds = 0
        }
        let lead = max(0, heldSeconds)
        let capacity = AVAudioFrameCount(ceil((duration + lead) * targetFormat.sampleRate) + 32)
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        let input = ConversionInputBox(source: source)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, status in input.provide(status) }
        guard status != .error, conversionError == nil else {
            converter.reset()
            inputEnd = nil
            heldSeconds = 0
            return
        }
        let end = start + duration
        inputEnd = end
        heldSeconds += duration - Double(output.frameLength) / targetFormat.sampleRate
        guard output.frameLength > 0, let values = output.floatChannelData?[0] else { return }
        deliver(
            samples: Array(UnsafeBufferPointer(start: values, count: Int(output.frameLength))),
            hostTime: hostTime, lead: lead, inputEnd: end)
    }

    /// The converted half of the IOProc path: the silent-tap verdict and the mailbox hand-off.
    func deliver(samples: [Float], hostTime: UInt64, lead: Double = 0, inputEnd: Double? = nil) {
        guard !stopped else { return }
        let start = Self.hostSeconds(hostTime) - lead
        let end = max(inputEnd ?? start, start + Double(samples.count) / targetFormat.sampleRate)
        if silenceSinceHostTime == nil { silenceSinceHostTime = hostTime }
        if samples.contains(where: { $0 != 0 }) { deliveredSignal = true }
        if !deliveredSignal,
            let silenceSinceHostTime,
            hostTime >= silenceSinceHostTime,
            Self.hostSeconds(hostTime - silenceSinceHostTime) >= Self.silentSignalDeadlineSeconds
        {
            guard otherProcessIsPlayingAudio() else {
                self.silenceSinceHostTime = hostTime
                offer(samples, start: start, end: end)
                return
            }
            stopped = true
            mailbox.finish(
                error: Self.failure(
                    code: "meeting-process-tap-silent",
                    message:
                        "Core Audio process tap delivered buffers for 15 s with no signal while another process played audio"
                ))
            return
        }
        offer(samples, start: start, end: end)
    }

    private func offer(_ samples: [Float], start: Double, end: Double) {
        let packet = MeetingCapturePacket(
            chunk: AudioChunk(samples: samples, startSample: 0),
            captureStartSeconds: start,
            captureEndSeconds: end)
        guard mailbox.offer(packet) else {
            mailbox.finish(
                error: mailbox.lastFailure
                    ?? EngineFailure(
                        module: .audioInput, kind: .recoverable, code: "meeting-audio-mailbox-overflow",
                        message:
                            "max_buffered_samples=\(mailbox.capacitySamples), buffered_samples=\(mailbox.bufferedSamples), asked_samples=\(samples.count)"
                    ))
            return
        }
    }

    private func runtimeRouteChanged() {
        // HAL route changes invalidate the aggregate's format. End this generation explicitly;
        // AppleSystemAudioInput's generation owner can then retry tap-first and fall back to SCK.
        mailbox.finish(
            error: Self.failure(
                code: "meeting-process-tap-route-changed",
                message: "Core Audio process tap route or format changed; capture must rebuild"))
    }

    private func addListener(
        objectID: AudioObjectID, address: AudioObjectPropertyAddress,
        listener: @escaping AudioObjectPropertyListenerBlock
    ) {
        var address = address
        guard AudioObjectAddPropertyListenerBlock(objectID, &address, queue, listener) == noErr else { return }
        listeners.append((objectID, address, listener))
    }

    private func teardownLocked() {
        stopped = true
        for (objectID, address, listener) in listeners.reversed() {
            var address = address
            AudioObjectRemovePropertyListenerBlock(objectID, &address, queue, listener)
        }
        listeners.removeAll()
        if let ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        converter = nil
        sourceFormat = nil
    }

    private static func resolveProcessObject() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = ProcessInfo.processInfo.processIdentifier
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &pid) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), $0, &size, &object)
        }
        guard status == noErr, object != kAudioObjectUnknown else {
            throw failure(
                code: "meeting-process-object-unavailable",
                message: "Could not identify the current process for exclusion from system audio capture.")
        }
        return object
    }

    private static func hostSeconds(_ hostTime: UInt64) -> Double {
        var time = mach_timebase_info_data_t()
        mach_timebase_info(&time)
        return Double(hostTime) * Double(time.numer) / Double(time.denom) / 1_000_000_000
    }

    private static func failure(code: String, message: String) -> EngineFailure {
        EngineFailure(module: .audioInput, kind: .recoverable, code: code, message: message)
    }
}

/// Whether any process other than this one is playing audio, read from the Core Audio process
/// objects (the same walk the app's `MeetingAppDetector` does to find a running call).
enum CoreAudioProcessActivity {
    static func otherProcessIsPlayingAudio() -> Bool {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return processObjects().contains { object in
            guard let pid = processID(for: object), pid != ownPID else { return false }
            return isRunningOutput(for: object) == true
        }
    }

    private static func processObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var dataSize: UInt32 = 0
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &dataSize) == noErr,
            dataSize > 0
        else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        guard count > 0 else { return [] }
        var objects = Array(repeating: AudioObjectID(kAudioObjectUnknown), count: count)
        var resultSize = dataSize
        let status: OSStatus? = objects.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return nil }
            return AudioObjectGetPropertyData(systemObject, &address, 0, nil, &resultSize, baseAddress)
        }
        guard status == noErr else { return [] }
        return Array(objects.prefix(Int(resultSize) / MemoryLayout<AudioObjectID>.stride))
    }

    private static func processID(for objectID: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var result: pid_t = 0
        var dataSize = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &result)
        return status == noErr ? result : nil
    }

    private static func isRunningOutput(for objectID: AudioObjectID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var result: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &result)
        return status == noErr ? result != 0 : nil
    }
}

@available(macOS 15.0, *)
enum CoreAudioProcessTapBackend {
    static func startProduction() async throws -> (
        MeetingCaptureBackend, AsyncThrowingStream<MeetingCapturePacket, Error>, @Sendable () async -> Void
    ) {
        let capture = CoreAudioProcessTapCapture()
        let stream = try await capture.start()
        return (.coreAudioProcessTap, stream, { await capture.stop() })
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
