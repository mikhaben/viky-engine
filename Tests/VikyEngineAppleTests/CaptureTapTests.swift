import AVFoundation
import AudioToolbox
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

/// The capture tap must deliver the microphone signal whatever channel layout the input node hands
/// it. On macOS 26.6 a voice-processed input node emits nine discrete channels (layout
/// `DiscreteInOrder|9`, all carrying the processed voice); a converter built blind from that format
/// to 16 kHz mono produced exact digital silence — every take was discarded as too quiet.
struct CaptureTapTests {
    private static func discreteFormat(rate: Double, channels: AVAudioChannelCount) -> AVAudioFormat {
        let tag = kAudioChannelLayoutTag_DiscreteInOrder | channels
        let layout = AVAudioChannelLayout(layoutTag: tag)!
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: layout)
    }

    private static func sineBuffer(format: AVAudioFormat, frames: AVAudioFrameCount, amplitude: Float)
        -> AVAudioPCMBuffer
    {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let data = buffer.floatChannelData!
        for channel in 0..<Int(format.channelCount) {
            for i in 0..<Int(frames) {
                data[channel][i] = amplitude * sin(Float(i) * 2 * .pi * 440 / Float(format.sampleRate))
            }
        }
        return buffer
    }

    private static func runTap(inputFormat: AVAudioFormat, buffer: AVAudioPCMBuffer) async -> [Float] {
        let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        let tap = CaptureTap(outFormat: outFormat, sink: continuation, startSample: 0)
        tap.consume(buffer)
        continuation.finish()
        var out: [Float] = []
        for await chunk in stream { out += chunk.samples }
        return out
    }

    @Test func nineDiscreteVoiceProcessedChannelsReachTheSinkAsMonoSignal() async {
        let format = Self.discreteFormat(rate: 48_000, channels: 9)
        let buffer = Self.sineBuffer(format: format, frames: 4_096, amplitude: 0.5)
        let out = await Self.runTap(inputFormat: format, buffer: buffer)
        let peak = out.reduce(0) { max($0, abs($1)) }
        #expect(out.count > 1_000)
        #expect(peak > 0.3, "peak \(peak): the voice channel was lost in the channel fold")
    }

    @Test func threeChannelBuiltInMicrophoneReachesTheSink() async {
        let format = Self.discreteFormat(rate: 48_000, channels: 3)
        let buffer = Self.sineBuffer(format: format, frames: 4_096, amplitude: 0.5)
        let out = await Self.runTap(inputFormat: format, buffer: buffer)
        let peak = out.reduce(0) { max($0, abs($1)) }
        #expect(peak > 0.3, "peak \(peak)")
    }

    @Test func monoInputIsUnchanged() async {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let buffer = Self.sineBuffer(format: format, frames: 4_096, amplitude: 0.5)
        let out = await Self.runTap(inputFormat: format, buffer: buffer)
        let peak = out.reduce(0) { max($0, abs($1)) }
        #expect(abs(out.count - 1_365) < 40)
        #expect(peak > 0.3, "peak \(peak)")
    }

    @Test func interleavedMultiChannelInputTakesChannelZero() async {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096)!
        buffer.frameLength = 4_096
        let data = buffer.floatChannelData![0]
        for i in 0..<4_096 {
            data[i * 2] = 0.5 * sin(Float(i) * 2 * .pi * 440 / 48_000)  // channel 0: signal
            data[i * 2 + 1] = 0  // channel 1: silence
        }
        let out = await Self.runTap(inputFormat: format, buffer: buffer)
        let peak = out.reduce(0) { max($0, abs($1)) }
        #expect(abs(peak - 0.5) < 0.03, "peak \(peak): channel 0 must arrive at its own amplitude")
    }

    /// Pins channel-0 folding over averaging: an inverted second channel would cancel an average
    /// to silence, and a real microphone array's delayed copies would comb-filter the voice.
    @Test func invertedSecondChannelDoesNotCancelChannelZero() async {
        let format = Self.discreteFormat(rate: 48_000, channels: 2)
        let buffer = Self.sineBuffer(format: format, frames: 4_096, amplitude: 0.5)
        let second = buffer.floatChannelData![1]
        for i in 0..<4_096 { second[i] = -second[i] }
        let out = await Self.runTap(inputFormat: format, buffer: buffer)
        let peak = out.reduce(0) { max($0, abs($1)) }
        #expect(abs(peak - 0.5) < 0.03, "peak \(peak)")
    }

    @Test("a paused callback is removed before a delayed consumer reads the capture stream")
    func filtersBeforeBuffering() async throws {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let (stream, sink) = AsyncStream<AudioChunk>.makeStream()
        let route = AppleAudioInput.filteredSink(sink) { chunk, ticks in
            let time = AudioConvertHostTimeToNanos(ticks)
            return (1_050_000_000..<1_150_000_000).contains(time) ? nil : chunk
        }
        let tap = CaptureTap(outFormat: format, sink: sink, startSample: 0, timestampSink: route)
        let buffer = Self.sineBuffer(format: format, frames: 1_600, amplitude: 0.5)
        for index in 0..<3 {
            tap.consume(buffer, hostTime: AudioConvertNanosToHostTime(UInt64(1_000_000_000 + 100_000_000 * index)))
        }
        sink.finish()
        var delivered: [Int64] = []
        for await chunk in stream { delivered.append(chunk.startSample) }
        #expect(delivered == [0, 3_200])
    }

    @Test(arguments: [(8_000.0, 800), (16_000.0, 1_600), (24_000.0, 2_400), (44_100.0, 4_096), (48_000.0, 4_096)])
    func rawTimestampedDictationRequestsAtMostOneHundredMilliseconds(sampleRate: Double, expectedFrames: Int) {
        let frames = CaptureTap.requestedBufferSize(
            sampleRate: sampleRate, timestamped: true, meetingCapture: false, voiceProcessing: false)
        #expect(Int(frames) == expectedFrames)
        #expect(Double(frames) / sampleRate <= 0.1)
    }

    @Test(arguments: [(false, false, false), (true, true, false), (true, false, true)])
    func otherCaptureRoutesKeepTheirBufferRequest(
        timestamped: Bool, meetingCapture: Bool, voiceProcessing: Bool
    ) {
        let frames = CaptureTap.requestedBufferSize(
            sampleRate: 16_000, timestamped: timestamped,
            meetingCapture: meetingCapture, voiceProcessing: voiceProcessing)
        #expect(frames == 4_096)
    }

    @Test("mixed callback sizes deliver every low-rate sample in order")
    func mixedLowRateCallbacksKeepFullPCM() async throws {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let (stream, sink) = AsyncStream<AudioChunk>.makeStream()
        let tap = CaptureTap(outFormat: format, sink: sink, startSample: 0, countsLostAudio: true)
        let expected = (0..<7_296).map { Float($0) / 8_192 }
        var offset = 0
        for frames in [1_600, 4_096, 1_600] {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            let channel = try #require(buffer.floatChannelData)[0]
            buffer.frameLength = AVAudioFrameCount(frames)
            for frame in 0..<frames { channel[frame] = expected[offset + frame] }
            tap.consume(buffer)
            offset += frames
        }
        sink.finish()

        var starts: [Int64] = []
        var samples: [Float] = []
        for await chunk in stream {
            starts.append(chunk.startSample)
            samples.append(contentsOf: chunk.samples)
        }
        #expect(starts == [0, 1_600, 5_696])
        #expect(samples.elementsEqual(expected))
    }

    @Test(arguments: [(48_000.0, 4_096), (48_000.0, 4_800), (48_000.0, 19_200), (44_100.0, 4_410), (16_000.0, 1_600)])
    func packetTimesStayContiguousForEveryTapBufferSize(rate: Double, frames: Int) throws {
        let outFormat = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let inFormat = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        let packets = Mutex<[MeetingCapturePacket]>([])
        let (_, sink) = AsyncStream<AudioChunk>.makeStream()
        let tap = CaptureTap(
            outFormat: outFormat, sink: sink, startSample: 0,
            timestampSink: { chunk, hostTime in
                packets.withLock { $0.append(MeetingMicrophoneTimestamp.packet(chunk: chunk, hostTime: hostTime)) }
            })
        let buffer = Self.sineBuffer(format: inFormat, frames: AVAudioFrameCount(frames), amplitude: 0.5)
        let origin = 100.0
        for index in 0..<50 {
            let seconds = origin + Double(index * frames) / rate
            tap.consume(buffer, hostTime: AudioConvertNanosToHostTime(UInt64(seconds * 1_000_000_000)))
        }

        var timeline = MeetingTimeline(originSeconds: origin)
        var end: Int64 = 0
        for packet in packets.withLock({ $0 }) {
            let chunk = try timeline.map(packet, source: .microphone)
            #expect(abs(chunk.startSample - end) <= 1)
            end = chunk.startSample + Int64(chunk.samples.count)
        }
        #expect(abs(Double(end) - Double(50 * frames) / rate * 16_000) < 0.1 * 16_000)
    }

    @Test(arguments: [16_000.0, 24_000, 44_100, 48_000])
    func mixedTapBufferSizesLoseNoAudio(rate: Double) throws {
        let outFormat = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let inFormat = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        let packets = Mutex<[MeetingCapturePacket]>([])
        let (_, sink) = AsyncStream<AudioChunk>.makeStream()
        let tap = CaptureTap(
            outFormat: outFormat, sink: sink, startSample: 0,
            timestampSink: { chunk, hostTime in
                packets.withLock { $0.append(MeetingMicrophoneTimestamp.packet(chunk: chunk, hostTime: hostTime)) }
            })
        let origin = 100.0
        var captured = 0
        for index in 0..<150 {
            let frames = [480, 4_800, 512][index % 3]
            let seconds = origin + Double(captured) / rate
            tap.consume(
                Self.sineBuffer(format: inFormat, frames: AVAudioFrameCount(frames), amplitude: 0.5),
                hostTime: AudioConvertNanosToHostTime(UInt64(seconds * 1_000_000_000)))
            captured += frames
        }

        var timeline = MeetingTimeline(originSeconds: origin)
        var delivered = 0
        for packet in packets.withLock({ $0 }) {
            let chunk = try timeline.map(packet, source: .microphone)
            #expect(abs(chunk.startSample - Int64(delivered)) <= 2)
            delivered += chunk.samples.count
        }
        let undelivered = Double(captured) / rate * 16_000 - Double(delivered)
        #expect(undelivered <= 4_096 * 16_000 / rate, "undelivered samples \(undelivered)")
    }
}
