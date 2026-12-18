import Testing
import VikyEngineCore

@Suite struct MeetingTimelineTests {
    @Test func oneFrameResamplingOverlapClampsToTheAcceptedCursor() throws {
        var timeline = MeetingTimeline(originSeconds: 10)
        let first = MeetingCapturePacket(
            chunk: AudioChunk(samples: [0.1, 0.2], startSample: 0),
            captureStartSeconds: 10,
            captureEndSeconds: 10 + 2.0 / 16_000)
        let next = MeetingCapturePacket(
            chunk: AudioChunk(samples: [0.3, 0.4], startSample: 0),
            captureStartSeconds: 10 + 1.0 / 16_000,
            captureEndSeconds: 10 + 3.0 / 16_000)

        let mappedFirst = try timeline.map(first, source: .system)
        let mappedNext = try timeline.map(next, source: .system)

        #expect(mappedFirst.startSample == 0)
        #expect(mappedNext.startSample == 2)
    }

    @Test func overlapBeyondResamplingQuantizationStillFails() throws {
        var timeline = MeetingTimeline(originSeconds: 10)
        let first = MeetingCapturePacket(
            chunk: AudioChunk(samples: [0.1, 0.2, 0.3, 0.4], startSample: 0),
            captureStartSeconds: 10,
            captureEndSeconds: 10 + 4.0 / 16_000)
        let overlapping = MeetingCapturePacket(
            chunk: AudioChunk(samples: [0.5], startSample: 0),
            captureStartSeconds: 10 + 1.0 / 16_000,
            captureEndSeconds: 10 + 2.0 / 16_000)
        _ = try timeline.map(first, source: .system)

        #expect(throws: MeetingTimeline.Error.self) {
            try timeline.map(overlapping, source: .system)
        }
    }

    @Test func aShortPacketCannotMoveTheOverlapBoundaryBackwards() throws {
        var timeline = MeetingTimeline(originSeconds: 0)
        func packet(start: Int, count: Int) -> MeetingCapturePacket {
            MeetingCapturePacket(
                chunk: AudioChunk(samples: Array(repeating: 0.1, count: count), startSample: 0),
                captureStartSeconds: Double(start) / 16_000,
                captureEndSeconds: Double(start + count) / 16_000)
        }
        _ = try timeline.map(packet(start: 0, count: 4), source: .microphone)
        _ = try timeline.map(packet(start: 2, count: 1), source: .microphone)

        #expect(throws: MeetingTimeline.Error.reversedOrOverlapping(source: .microphone)) {
            try timeline.map(packet(start: 1, count: 1), source: .microphone)
        }
    }

    @Test(arguments: [-100.0, -10, 10, 100], [160, 1_600])
    func deviceClockRateErrorKeepsEverySample(partsPerMillion: Double, samples: Int) throws {
        let origin = 10.0
        let packetSeconds = Double(samples) / (16_000 * (1 + partsPerMillion / 1_000_000))
        let jitterSeconds = 20.0 / 1_000_000
        let packets = Int(600 / packetSeconds)
        var timeline = MeetingTimeline(originSeconds: origin)
        var end: Int64 = 0
        for index in 0..<packets {
            let start = origin + Double(index) * packetSeconds + (index.isMultiple(of: 2) ? 0 : jitterSeconds)
            let chunk = try timeline.map(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: Array(repeating: 0.1, count: samples), startSample: 0),
                    captureStartSeconds: start, captureEndSeconds: start + Double(samples) / 16_000),
                source: .microphone)
            try #require(chunk.startSample >= end && chunk.startSample - end <= 2)
            end = chunk.startSample + Int64(samples)
        }

        let hostSamples = Double(packets) * packetSeconds * 16_000
        #expect(abs(Double(end) - hostSamples) <= 600 * 16_000 * abs(partsPerMillion) / 1_000_000 + 2)
    }

    @Test func realOverlapStillFailsAfterTheDeviceClockRanAhead() throws {
        var timeline = MeetingTimeline(originSeconds: 10)
        func packet(at start: Double) -> MeetingCapturePacket {
            MeetingCapturePacket(
                chunk: AudioChunk(samples: Array(repeating: 0.1, count: 1_600), startSample: 0),
                captureStartSeconds: start, captureEndSeconds: start + 0.1)
        }
        for index in 0..<100 { _ = try timeline.map(packet(at: 10 + Double(index) * 1_599 / 16_000), source: .system) }

        #expect(throws: MeetingTimeline.Error.reversedOrOverlapping(source: .system)) {
            try timeline.map(packet(at: 10 + Double(100 * 1_599 - 3) / 16_000), source: .system)
        }
    }
}
