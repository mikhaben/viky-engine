import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import VikyEngineCore

/// Converts the format ScreenCaptureKit actually delivered, rather than trusting the requested
/// configuration. SCStream may provide native-rate integer/interleaved audio even when a 16 kHz mono
/// Float32 configuration was requested.
final class ScreenCaptureKitAudioConverter: @unchecked Sendable {
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var sourceFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var inputEnd: Double?
    private var heldSeconds = 0.0

    func reset() {
        converter?.reset()
        inputEnd = nil
        heldSeconds = 0
    }

    func convert(_ source: AVAudioPCMBuffer, startingAt start: Double) -> (buffer: AVAudioPCMBuffer, start: Double)? {
        guard source.frameLength > 0 else { return nil }
        if source.format.isEqual(targetFormat) {
            if sourceFormat != nil {
                converter = nil
                sourceFormat = nil
                reset()
            }
            return (source, start)
        }
        if sourceFormat == nil || sourceFormat?.isEqual(source.format) == false {
            reset()
            sourceFormat = source.format
            converter = AVAudioConverter(from: source.format, to: targetFormat)
        } else if let inputEnd, abs(inputEnd - start) > 1 / targetFormat.sampleRate {
            reset()
        }
        guard let converter else { return nil }
        let duration = Double(source.frameLength) / source.format.sampleRate
        let lead = max(0, heldSeconds)
        let capacity = AVAudioFrameCount(ceil((duration + lead) * targetFormat.sampleRate)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }
        let input = ScreenCaptureConversionInput(source: source)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, status in
            input.provide(status)
        }
        guard status != .error, conversionError == nil else {
            reset()
            return nil
        }
        inputEnd = start + duration
        heldSeconds += duration - Double(output.frameLength) / targetFormat.sampleRate
        guard output.frameLength > 0 else { return nil }
        return (output, start - lead)
    }
}

private final class ScreenCaptureConversionInput: @unchecked Sendable {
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

final class ScreenCaptureStopState: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = true

    var isStopped: Bool { lock.withLock { stopped } }
    func begin() { lock.withLock { stopped = false } }
    func stop() { lock.withLock { stopped = true } }
}

final class ScreenCaptureKitAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "viky.meeting.system-audio", qos: .userInitiated)
    private let mailbox = TimestampedCaptureMailbox()
    private let converter = ScreenCaptureKitAudioConverter()
    private let stopState = ScreenCaptureStopState()
    private var stream: SCStream?

    func start() async throws -> AsyncThrowingStream<MeetingCapturePacket, Error> {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw EngineFailure(
                module: .audioInput, kind: .recoverable, code: "meeting-no-display",
                message: "no display is available for system-audio capture")
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 16_000
        config.channelCount = 1
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        // Register screen output only to discard it; no video frames enter the meeting pipeline.
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        stopState.begin()
        return AsyncThrowingStream<MeetingCapturePacket, Error>(unfolding: { [mailbox] in
            try await mailbox.next()
        })
    }

    func stop() async {
        stopState.stop()
        try? await stream?.stopCapture()
        stream = nil
        mailbox.finish()
    }

    func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType
    ) {
        guard outputType == .audio, !stopState.isStopped,
            let buffer = pcmBuffer(from: sampleBuffer),
            let packet = packet(
                from: buffer, presentationTime: sampleBuffer.presentationTimeStamp, clock: stream.synchronizationClock)
        else { return }
        guard mailbox.offer(packet) else {
            mailbox.finish(
                error: mailbox.lastFailure
                    ?? EngineFailure(
                        module: .audioInput, kind: .recoverable, code: "meeting-audio-mailbox-overflow",
                        message:
                            "max_buffered_samples=\(mailbox.capacitySamples), buffered_samples=\(mailbox.bufferedSamples), asked_samples=\(packet.chunk.samples.count)"
                    ))
            return
        }
    }

    func packet(from buffer: AVAudioPCMBuffer, presentationTime: CMTime, clock: CMClock?) -> MeetingCapturePacket? {
        guard let clock, presentationTime.isNumeric, presentationTime.epoch == 0 else {
            converter.reset()
            return nil
        }
        let hostClock = CMClock.hostTimeClock
        let hostTime = clock.convertTime(presentationTime, to: hostClock)
        let start = hostTime.seconds
        let inputEnd = start + Double(buffer.frameLength) / buffer.format.sampleRate
        guard hostTime.isNumeric, hostTime.epoch == 0, start > 0, inputEnd <= hostClock.time.seconds else {
            converter.reset()
            return nil
        }
        guard let converted = converter.convert(buffer, startingAt: start),
            let channel = converted.buffer.floatChannelData?[0]
        else { return nil }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.buffer.frameLength)))
        return MeetingCapturePacket(
            chunk: AudioChunk(samples: samples, startSample: 0),
            captureStartSeconds: converted.start,
            captureEndSeconds: max(inputEnd, converted.start + Double(samples.count) / 16_000))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        mailbox.finish(
            error: EngineFailure(
                module: .audioInput, kind: .recoverable, code: "meeting-system-audio-stopped",
                message: "system audio stream stopped", underlying: "\(error)"))
    }

    private func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
            let ptr = CMAudioFormatDescriptionGetStreamBasicDescription(desc)
        else { return nil }
        var asbd = ptr.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }
        buffer.frameLength = frameCount
        guard
            CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer, at: 0, frameCount: Int32(frameCount), into: buffer.mutableAudioBufferList) == noErr
        else { return nil }
        return buffer
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
