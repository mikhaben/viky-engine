#if os(macOS)
    import AVFoundation
    import AudioToolbox
    import CoreAudio
    import CoreMedia
    import Foundation
    import Synchronization
    import VikyEngineCore

    final class DirectAudioInput: @unchecked Sendable {
        private let session: AVCaptureSession
        private let output: AVCaptureAudioDataOutput
        private let receiver: Receiver
        private let failures: FailureReport
        private let notBefore: CMTime?
        private let queue = DispatchQueue(label: "com.mikeben.viky-engine.direct-audio-input")
        private let observers: [any NSObjectProtocol]
        private let didStopDelivery = Atomic<Bool>(false)

        static func shouldUse(
            pinnedTransport: UInt32?, defaultInputTransport: UInt32?, meetingCapture: Bool
        ) -> Bool {
            !meetingCapture && pinnedTransport == kAudioDeviceTransportTypeBuiltIn
                && AudioDeviceCatalog.isBluetoothTransport(defaultInputTransport)
        }

        init(
            deviceUID: String, tap: CaptureTap, notBefore: CMTime? = nil,
            onFailure: @escaping @Sendable (EngineFailure) -> Void
        ) throws(EngineFailure) {
            guard let device = AVCaptureDevice(uniqueID: deviceUID), device.hasMediaType(.audio) else {
                throw Self.failure("AVCaptureSession could not find the selected microphone")
            }
            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: device)
            } catch {
                throw Self.failure(
                    "AVCaptureSession could not open the selected microphone (code \((error as NSError).code))")
            }
            let session = AVCaptureSession()
            let output = AVCaptureAudioDataOutput()
            guard session.canAddInput(input) else {
                throw Self.failure("AVCaptureSession could not add the selected microphone")
            }
            session.addInput(input)
            guard session.canAddOutput(output) else {
                throw Self.failure("AVCaptureSession could not add the audio data output")
            }
            session.addOutput(output)
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: true,
                AVLinearPCMIsBigEndianKey: false,
            ]
            self.session = session
            self.output = output
            self.notBefore = notBefore
            let failures = FailureReport(onFirst: onFailure)
            self.failures = failures
            self.receiver = Receiver(tap: tap, failures: failures)
            let center = NotificationCenter.default
            self.observers = [
                center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) {
                    notification in
                    let error = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
                    let underlying = error.map { String(describing: $0) }
                    failures.report(Self.failure("AVCaptureSession runtime error", underlying: underlying))
                },
                center.addObserver(forName: AVCaptureSession.didStopRunningNotification, object: session, queue: nil) {
                    _ in
                    failures.report(Self.failure("AVCaptureSession stopped unexpectedly"))
                },
            ]
        }

        var readFailure: @Sendable () -> EngineFailure? { { [failures] in failures.first } }

        func start() throws(EngineFailure) {
            guard !Task.isCancelled else { throw Self.failure("direct microphone capture was cancelled") }
            output.setSampleBufferDelegate(receiver, queue: queue)
            session.startRunning()
            guard session.isRunning else { throw Self.failure("AVCaptureSession could not start microphone capture") }
            guard !Task.isCancelled else { throw Self.failure("direct microphone capture was cancelled") }
            guard let clock = session.synchronizationClock else {
                throw Self.failure("AVCaptureSession did not provide an audio synchronization clock")
            }
            let admissionTime = notBefore.map {
                CMSyncConvertTime($0, from: CMClockGetHostTimeClock(), to: clock)
            }
            if let admissionTime, !admissionTime.isNumeric {
                throw Self.failure("AVCaptureSession could not synchronize the microphone open time")
            }
            queue.sync { receiver.synchronize(to: clock, notBefore: admissionTime) }
        }

        func beginDelivery() {
            queue.sync { receiver.beginDelivery() }
        }

        func stopDelivery() {
            guard !didStopDelivery.exchange(true, ordering: .relaxed) else { return }
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            output.setSampleBufferDelegate(nil, queue: nil)
            queue.sync { receiver.disable() }
        }

        func stop() {
            stopDelivery()
            if session.isRunning { session.stopRunning() }
        }

        deinit { stop() }

        static func admitPCM(
            _ buffer: AVAudioPCMBuffer, timestamp: CMTime, notBefore: CMTime
        ) throws(EngineFailure) -> CMTime? {
            guard timestamp.isNumeric, notBefore.isNumeric, timestamp.epoch == notBefore.epoch,
                timestamp.timescale > 0, notBefore.timescale > 0
            else { throw failure("AVCaptureSession delivered an invalid microphone timestamp") }
            guard timestamp < notBefore else { return timestamp }
            guard let rate = CMTimeScale(exactly: buffer.format.sampleRate), rate > 0 else {
                throw failure("AVCaptureSession could not time microphone PCM at \(buffer.format.sampleRate) Hz")
            }
            let timestampScale = Int128(timestamp.timescale)
            let edgeScale = Int128(notBefore.timescale)
            let durationNumerator = Int128(notBefore.value) * timestampScale - Int128(timestamp.value) * edgeScale
            let durationDenominator = edgeScale * timestampScale
            let frameNumerator = durationNumerator * Int128(rate)
            let firstFrame = (frameNumerator + durationDenominator - 1) / durationDenominator
            guard firstFrame < Int128(buffer.frameLength) else { return nil }
            let offset = Int(firstFrame)
            let remaining = Int(buffer.frameLength) - offset
            let bytesPerFrame = Int(buffer.format.streamDescription.pointee.mBytesPerFrame)
            for audio in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
                guard let data = audio.mData else { throw failure("AVCaptureSession delivered invalid microphone PCM") }
                memmove(data, data.advanced(by: offset * bytesPerFrame), remaining * bytesPerFrame)
            }
            buffer.frameLength = AVAudioFrameCount(remaining)
            return CMTimeAdd(timestamp, CMTime(value: Int64(offset), timescale: rate))
        }

        private static func failure(_ message: String, underlying: String? = nil) -> EngineFailure {
            EngineFailure(
                module: .audioInput, kind: .recoverable, code: "direct-audio-input", message: message,
                underlying: underlying)
        }

        private final class FailureReport: Sendable {
            private let recorded = Mutex<EngineFailure?>(nil)
            private let onFirst: @Sendable (EngineFailure) -> Void

            init(onFirst: @escaping @Sendable (EngineFailure) -> Void) {
                self.onFirst = onFirst
            }

            var first: EngineFailure? { recorded.withLock { $0 } }

            func report(_ failure: EngineFailure) {
                let isFirst = recorded.withLock { recorded in
                    guard recorded == nil else { return false }
                    recorded = failure
                    return true
                }
                if isFirst { onFirst(failure) }
            }
        }

        private final class Receiver: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
            let tap: CaptureTap
            let failures: FailureReport
            private var clock: CMClock?
            private var notBefore: CMTime?
            private var pending: [(AVAudioPCMBuffer, CMTime)] = []
            private var receiving = true
            private var delivering = false

            init(tap: CaptureTap, failures: FailureReport) {
                self.tap = tap
                self.failures = failures
            }

            func synchronize(to clock: CMClock, notBefore: CMTime?) {
                guard receiving else { return }
                self.clock = clock
                self.notBefore = notBefore
            }

            func beginDelivery() {
                guard receiving, let clock else { return }
                delivering = true
                let buffered = pending
                pending.removeAll()
                for (buffer, timestamp) in buffered {
                    guard receiving else { return }
                    deliver(buffer, timestamp: timestamp, clock: clock)
                }
            }

            func disable() {
                receiving = false
                clock = nil
                pending.removeAll()
            }

            func captureOutput(
                _ output: AVCaptureOutput, didOutput data: CMSampleBuffer, from connection: AVCaptureConnection
            ) {
                guard receiving, data.numSamples > 0 else { return }
                guard let description = data.formatDescription,
                    let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description),
                    let format = AVAudioFormat(streamDescription: streamDescription),
                    format.commonFormat == .pcmFormatFloat32,
                    let frames = Int32(exactly: data.numSamples),
                    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
                else {
                    fail("AVCaptureSession delivered invalid microphone PCM")
                    return
                }
                buffer.frameLength = AVAudioFrameCount(frames)
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    data, at: 0, frameCount: frames, into: buffer.mutableAudioBufferList)
                guard status == noErr else {
                    fail("AVCaptureSession could not copy microphone PCM (OSStatus \(status))")
                    return
                }
                if delivering, let clock {
                    deliver(buffer, timestamp: data.presentationTimeStamp, clock: clock)
                } else {
                    pending.append((buffer, data.presentationTimeStamp))
                }
            }

            private func deliver(_ buffer: AVAudioPCMBuffer, timestamp: CMTime, clock: CMClock) {
                let admittedAt: CMTime
                if let notBefore {
                    do throws(EngineFailure) {
                        guard
                            let start = try DirectAudioInput.admitPCM(
                                buffer, timestamp: timestamp, notBefore: notBefore)
                        else { return }
                        admittedAt = start
                    } catch {
                        disable()
                        failures.report(error)
                        return
                    }
                } else {
                    admittedAt = timestamp
                }
                let hostTime = CMSyncConvertTime(admittedAt, from: clock, to: CMClockGetHostTimeClock())
                guard hostTime.isNumeric, hostTime.value > 0 else {
                    fail("AVCaptureSession delivered an invalid microphone timestamp")
                    return
                }
                tap.consume(buffer, hostTime: CMClockConvertHostTimeToSystemUnits(hostTime))
            }

            private func fail(_ reason: String) {
                disable()
                failures.report(DirectAudioInput.failure(reason))
            }
        }
    }
#endif
