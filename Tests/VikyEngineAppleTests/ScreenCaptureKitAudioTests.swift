import AVFoundation
import CoreMedia
import Testing

@testable import VikyEngineAppleMeeting

@Suite struct ScreenCaptureKitAudioTests {
    @Test func postStopSampleCallbacksAreRejectedByTheSynchronizedState() {
        let state = ScreenCaptureStopState()
        #expect(state.isStopped)
        state.begin()
        #expect(!state.isStopped)
        state.stop()
        #expect(state.isStopped)
    }

    @Test func converterDownmixesIntegerStereoNativeRateToFloat32Mono() throws {
        let sourceFormat = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true))
        let frameCount = 480
        let source = try #require(
            AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(frameCount)))
        source.frameLength = AVAudioFrameCount(frameCount)
        let values = source.mutableAudioBufferList.pointee.mBuffers.mData!.assumingMemoryBound(to: Int16.self)
        for frame in 0..<frameCount {
            values[frame * 2] = frame.isMultiple(of: 2) ? 32_767 : -32_768
            values[frame * 2 + 1] = frame.isMultiple(of: 2) ? 0 : 32_767
        }

        let converted = try #require(ScreenCaptureKitAudioConverter().convert(source, startingAt: 1)).buffer
        #expect(converted.format.commonFormat == .pcmFormatFloat32)
        #expect(converted.format.sampleRate == 16_000)
        #expect(converted.format.channelCount == 1)
        #expect(converted.frameLength > 0)
        #expect(converted.floatChannelData?[0] != nil)
    }

    @Test func delayedFirstPacketUsesAcquisitionTimeAcrossFormatChanges() throws {
        let capture = ScreenCaptureKitAudioCapture()
        let clock = CMClock.hostTimeClock
        let acquiredWhilePaused = clock.time - CMTime(seconds: 3, preferredTimescale: 1)
        let acquiredAfterResume = acquiredWhilePaused + CMTime(seconds: 2, preferredTimescale: 1)
        let resumed = acquiredWhilePaused.seconds + 1
        let canonical = try signal(rate: 16_000, frames: 160)
        let native = try signal(rate: 48_000, frames: 480)
        let first = try #require(
            capture.packet(from: canonical, presentationTime: acquiredWhilePaused, clock: clock))
        let next = try #require(
            capture.packet(from: native, presentationTime: acquiredAfterResume, clock: clock))

        #expect(first.captureStartSeconds == acquiredWhilePaused.seconds)
        #expect(first.captureEndSeconds < resumed)
        #expect(first.chunk.samples.count == 160)
        #expect(next.captureStartSeconds == acquiredAfterResume.seconds)
        #expect(next.captureStartSeconds > resumed)
        #expect(next.captureEndSeconds >= acquiredAfterResume.seconds + 0.01)
    }

    @Test func packetsWithUnknownOrFutureCaptureTimeAreExcluded() throws {
        let capture = ScreenCaptureKitAudioCapture()
        let clock = CMClock.hostTimeClock
        let valid = clock.time - CMTime(seconds: 1, preferredTimescale: 1)
        let future = clock.time + CMTime(seconds: 10, preferredTimescale: 1)
        let pcm = try signal(rate: 16_000, frames: 160)

        #expect(capture.packet(from: pcm, presentationTime: valid, clock: nil) == nil)
        for timestamp in [CMTime.invalid, .indefinite, .zero, future] {
            #expect(capture.packet(from: pcm, presentationTime: timestamp, clock: clock) == nil)
        }
        let packet = try #require(capture.packet(from: pcm, presentationTime: valid, clock: clock))
        #expect(packet.captureStartSeconds == valid.seconds)
        #expect(packet.chunk.samples == Array(repeating: 0.5, count: 160))
    }

    @Test func nativeRatePacketsKeepTheirConvertedFramesOnOneTimeline() throws {
        let capture = ScreenCaptureKitAudioCapture()
        let clock = CMClock.hostTimeClock
        let origin = clock.time - CMTime(seconds: 2, preferredTimescale: 1)
        let inputFrames = 1_024
        let inputRate: CMTimeScale = 48_000
        let pcm = try signal(rate: Double(inputRate), frames: inputFrames)
        var framesDelivered = 0
        var firstPacketLag = 0.0

        for index in 0..<12 {
            let pts = origin + CMTime(value: Int64(index * inputFrames), timescale: inputRate)
            let packet = try #require(capture.packet(from: pcm, presentationTime: pts, clock: clock))
            let expectedStart = origin.seconds + Double(framesDelivered) / 16_000
            #expect(abs(packet.captureStartSeconds - expectedStart) < 0.5 / 16_000)
            framesDelivered += packet.chunk.samples.count
            if index == 0 { firstPacketLag = Double(inputFrames) / 3 - Double(framesDelivered) }
        }
        #expect(abs(Double(framesDelivered) + firstPacketLag - 4_096) <= 1)
    }

    @Test func nativeRateAudioDoesNotCarryAcrossAnAcquisitionGap() throws {
        let capture = ScreenCaptureKitAudioCapture()
        let clock = CMClock.hostTimeClock
        let first = clock.time - CMTime(seconds: 2, preferredTimescale: 1)
        let afterGap = first + CMTime(seconds: 1, preferredTimescale: 1)
        let audible = try signal(rate: 48_000, frames: 480)
        let silent = try signal(rate: 48_000, frames: 480, value: 0)
        _ = try #require(capture.packet(from: audible, presentationTime: first, clock: clock))
        let next = try #require(capture.packet(from: silent, presentationTime: afterGap, clock: clock))
        #expect(next.captureStartSeconds == afterGap.seconds)
        #expect(next.chunk.samples.allSatisfy { $0 == 0 })
    }

    private func signal(rate: Double, frames: Int, value: Float = 0.5) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channel = try #require(buffer.floatChannelData?[0])
        for frame in 0..<frames { channel[frame] = value }
        return buffer
    }
}
