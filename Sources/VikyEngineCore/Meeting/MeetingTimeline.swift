import Foundation

/// Maps host-clock capture packets onto one sample timeline. The first origin is supplied by the
/// session, rather than selected from whichever lane callback happens to arrive first.
public struct MeetingTimeline: Sendable {
    public enum Error: Swift.Error, Equatable, Sendable {
        case invalidRange
        case reversedOrOverlapping(source: MeetingAudioSource)
        case timestampBeforeOrigin
    }

    private let originSeconds: Double
    private var lanes: [MeetingAudioSource: LaneEnd] = [:]

    private struct LaneEnd {
        var hostClockSample: Int64
        var cursor: Int64
    }

    // Resampling can round a callback's output length up by less than one 16 kHz frame, while
    // mapping its next host timestamp rounds by at most half a frame. Two samples cover that
    // combined quantization bound; anything larger is a real reversal and remains an error.
    private static let quantizationOverlapSamples: Int64 = 2

    public init(originSeconds: Double) {
        precondition(originSeconds.isFinite)
        self.originSeconds = originSeconds
    }

    /// Returns a chunk whose sample cursor is relative to the meeting origin. Timestamp gaps are
    /// represented by the cursor; archive writers insert the corresponding silence.
    public mutating func map(_ packet: MeetingCapturePacket, source: MeetingAudioSource) throws -> AudioChunk {
        guard packet.captureStartSeconds >= originSeconds else { throw Error.timestampBeforeOrigin }
        guard packet.captureEndSeconds >= packet.captureStartSeconds else { throw Error.invalidRange }
        let mappedStart = Int64(
            ((packet.captureStartSeconds - originSeconds) * SampleClock.sampleRate).rounded())
        let duration = Int64(packet.chunk.samples.count)
        var hostEnd = mappedStart + duration
        var start = mappedStart
        if let previous = lanes[source] {
            guard previous.hostClockSample - mappedStart <= Self.quantizationOverlapSamples else {
                throw Error.reversedOrOverlapping(source: source)
            }
            start = max(mappedStart, previous.cursor)
            hostEnd = max(hostEnd, previous.hostClockSample)
        }
        lanes[source] = LaneEnd(hostClockSample: hostEnd, cursor: start + duration)
        return AudioChunk(samples: packet.chunk.samples, startSample: start)
    }

    public func mappedSample(at seconds: Double) -> Int64 {
        Int64(((seconds - originSeconds) * SampleClock.sampleRate).rounded())
    }
}
