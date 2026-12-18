import Foundation

/// Counts audio samples so turn positions and level throttling stay deterministic under replay.
///
/// This clock measures *audio position only*. It freezes whenever capture is not running, which is
/// exactly why envelope timestamps and stage timings come from the session's monotonic clock
/// instead — a single-clock design would report zero for every post-capture stage.
public struct SampleClock: Sendable, Equatable {
    public static let sampleRate: Double = 16_000

    public private(set) var samples: Int64 = 0

    public init() {}

    public mutating func advance(by count: Int) { samples += Int64(count) }

    public var seconds: Double { Double(samples) / Self.sampleRate }
}

/// A block of captured audio in the engine's interchange format: 16 kHz mono Float32.
///
/// `startSample` is the block's position on the ``SampleClock``, so a turn detector can report the
/// exact sample where speech began without consulting wall time.
public struct AudioChunk: Sendable, Equatable {
    public var samples: [Float]
    public var startSample: Int64

    public init(samples: [Float], startSample: Int64) {
        self.samples = samples
        self.startSample = startSample
    }
}

/// What the machine learns from a chunk. The samples themselves never enter the reducer — only
/// these three numbers, which is what keeps the machine pure and its transcripts small.
public struct ChunkStats: Sendable, Equatable, Codable {
    public var sampleCount: Int
    public var rms: Float
    public var peak: Float

    public init(sampleCount: Int, rms: Float, peak: Float) {
        self.sampleCount = sampleCount
        self.rms = rms
        self.peak = peak
    }
}
