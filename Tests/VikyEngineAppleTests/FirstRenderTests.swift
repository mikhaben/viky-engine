import AVFoundation
import AudioToolbox
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

private let sampleRate = 48_000.0
private let oneSecond = 48_000

@Suite("First render observation")
struct FirstRenderTests {
    private func buffer(_ samples: [Float]) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = try #require(buffer.floatChannelData)[0]
        for (index, sample) in samples.enumerated() { channel[index] = sample }
        return buffer
    }

    private func hostTime(milliseconds: UInt64) -> AVAudioTime {
        AVAudioTime(hostTime: AudioConvertNanosToHostTime(1_000_000_000 + milliseconds * 1_000_000))
    }

    @Test("leading silence is skipped and the first non-silent sample keeps its own render time")
    func firstNonSilentSample() throws {
        let observation = FirstRenderObservation()
        observation.arm(generation: 7)
        let silence = [Float](repeating: 0, count: 4_800)
        observation.consume(try buffer(silence), at: hostTime(milliseconds: 0))
        #expect(observation.renderedFrame == nil)

        let delayed = hostTime(milliseconds: 100)
        let onset = [Float](repeating: 0, count: 480) + [Float](repeating: -0.25, count: 480)
        observation.consume(try buffer(onset), at: delayed)
        observation.consume(try buffer([0.9]), at: hostTime(milliseconds: 200))
        observation.end()

        let frame = try #require(observation.renderedFrame)
        #expect(frame.utteranceGeneration == 7)
        #expect(frame.renderNanoseconds == AudioConvertHostTimeToNanos(delayed.hostTime) + 10_000_000)
    }

    @Test("a render without a valid host time is reported without inventing one")
    func missingHostTime() throws {
        let observation = FirstRenderObservation()
        observation.arm(generation: 1)
        observation.consume(try buffer([0.5]), at: AVAudioTime(sampleTime: 0, atRate: sampleRate))
        #expect(observation.renderedFrame == FirstRenderedFrame(utteranceGeneration: 1, renderNanoseconds: nil))
    }

    @Test("scheduling audio reports nothing until the output renders it", .timeLimit(.minutes(1)))
    func delayedRender() async throws {
        let output = try OfflineOutput()
        let observation = try output.beginObserved()
        try await output.core.enqueue([Float](repeating: 0.5, count: oneSecond), sampleRate: sampleRate)
        #expect(observation.renderedFrame == nil)

        try output.render(frames: oneSecond)
        let frame = try #require(await observation.firstFrame())
        _ = await output.core.flush()

        let next = try output.beginObserved()
        try await output.core.enqueue([Float](repeating: 0.5, count: oneSecond), sampleRate: sampleRate)
        #expect(next.renderedFrame == nil)
        try output.render(frames: oneSecond)
        let nextFrame = try #require(await next.firstFrame())
        #expect(nextFrame.utteranceGeneration > frame.utteranceGeneration)
        await output.core.stop()
    }

    @Test("an utterance cut before rendering never reports, even when its buffer arrives late", .timeLimit(.minutes(1)))
    func supersededBeforeRender() async throws {
        let output = try OfflineOutput()
        let first = try output.beginObserved()
        try await output.core.enqueue([Float](repeating: 0.5, count: oneSecond), sampleRate: sampleRate)
        _ = await output.core.flush()
        let second = try output.beginObserved()
        try await output.core.enqueue([Float](repeating: 0.25, count: oneSecond), sampleRate: sampleRate)
        try output.render(frames: oneSecond)
        first.consume(try buffer([0.5]), at: hostTime(milliseconds: 0))

        #expect(await first.firstFrame() == nil)
        #expect(await second.firstFrame() != nil)
        await output.core.stop()
    }

    @Test("audio rendered before a cut is not credited to the silent utterance after it", .timeLimit(.minutes(1)))
    func supersededAfterRender() async throws {
        let output = try OfflineOutput()
        let first = try output.beginObserved()
        try await output.core.enqueue([Float](repeating: 0.5, count: oneSecond * 2), sampleRate: sampleRate)
        try output.render(frames: oneSecond)
        let rendered = try #require(await first.firstFrame())
        _ = await output.core.flush()

        let second = try output.beginObserved()
        try await output.core.enqueue([Float](repeating: 0, count: oneSecond * 2), sampleRate: sampleRate)
        try output.render(frames: oneSecond)
        _ = await output.core.flush()

        #expect(await second.firstFrame() == nil)
        #expect(await first.firstFrame() == rendered)
        await output.core.stop()
    }

    @Test("levels and first render share one tap, and the next plain utterance keeps levels", .timeLimit(.minutes(1)))
    func sharedTap() async throws {
        let output = try OfflineOutput()
        var levels = output.core.levelEvents().makeAsyncIterator()
        let observation = try output.beginObserved()
        try await output.core.enqueue([Float](repeating: 0.5, count: oneSecond), sampleRate: sampleRate)
        try output.render(frames: oneSecond)
        _ = try #require(await observation.firstFrame())
        while let level = await levels.next(), level.peak == 0 {}
        _ = await output.core.flush()

        try output.core.beginUtteranceNow(sampleRate: sampleRate)
        try await output.core.enqueue([Float](repeating: 0.25, count: oneSecond), sampleRate: sampleRate)
        try output.render(frames: oneSecond)
        var plainPeak: Float = 0
        while let level = await levels.next() {
            plainPeak = level.peak
            if abs(plainPeak - 0.25) < 0.01 { break }
        }
        #expect(abs(plainPeak - 0.25) < 0.01)
        await output.core.stop()
    }
}

private final class OfflineOutput {
    let core: PlaybackCore
    private let engine: AVAudioEngine
    private let rendered: AVAudioPCMBuffer

    init() throws {
        let engine = AVAudioEngine()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4_800)
        let rendered = try #require(
            AVAudioPCMBuffer(
                pcmFormat: engine.manualRenderingFormat, frameCapacity: engine.manualRenderingMaximumFrameCount))
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        self.engine = engine
        self.rendered = rendered
        core = PlaybackCore(engine: engine)
        core.adoptPreparedGraph(playerNode: player, mixerNode: engine.mainMixerNode, connectedRate: sampleRate)
    }

    func beginObserved() throws -> FirstRenderObservation {
        let observation = FirstRenderObservation()
        try core.beginUtteranceNow(sampleRate: sampleRate, observation: observation)
        return observation
    }

    func render(frames: Int) throws {
        var remaining = AVAudioFrameCount(frames)
        while remaining > 0 {
            let count = min(remaining, rendered.frameCapacity)
            let status = try engine.renderOffline(count, to: rendered)
            try #require(status == .success)
            remaining -= count
        }
    }
}
