import Foundation

/// How settled a transcription result is. Three states, not a `Bool`: streaming engines revise
/// their tail, and a consumer needs to know which prefix it may already commit to.
///
/// - `preview`: cumulative text that may still change.
/// - `locked`: cumulative text whose prefix will not be revised, but the utterance continues.
/// - `final`: the complete turn.
public enum STTResultState: String, Codable, Sendable { case preview, locked, final }

/// One word with its position in the take, in seconds from the start of the turn's audio.
public struct WordTiming: Codable, Sendable, Equatable {
    public var word: String
    public var start: Double
    public var end: Double

    public init(word: String, start: Double, end: Double) {
        self.word = word
        self.start = start
        self.end = end
    }
}

/// What an ``STTEngine`` produces. `words` and `confidence` are optional because most engines
/// supply neither. For streaming turns, `.preview` and `.locked` text is cumulative from the
/// beginning of the turn; `.final` contains the complete turn. Batch engines emit `.final` only.
public struct STTResult: Codable, Sendable, Equatable {
    public var text: String
    public var state: STTResultState
    public var language: String?
    public var confidence: Float?
    public var words: [WordTiming]?
    /// The parts a long take was transcribed in, in take order; `nil` when it went up whole.
    public var segments: [STTSegment]?

    public init(
        text: String,
        state: STTResultState,
        language: String? = nil,
        confidence: Float? = nil,
        words: [WordTiming]? = nil,
        segments: [STTSegment]? = nil
    ) {
        self.text = text
        self.state = state
        self.language = language
        self.confidence = confidence
        self.words = words
        self.segments = segments
    }
}

/// One part of a take that was transcribed in several requests.
///
/// A part is either transcribed, skipped because it held no speech (`skippedSilent`), or failed
/// after its retries (`failure`); a failed part's place in ``STTResult/text`` holds a gap marker.
public struct STTSegment: Codable, Sendable, Equatable {
    /// 0-based, in take order.
    public var index: Int
    /// Seconds from the take's first sample.
    public var start: Double
    public var end: Double
    /// This part's own transcribed text, trimmed, exactly as it appears in ``STTResult/text``;
    /// empty for a failed or silent part.
    public var text: String
    /// Why this part has no text; `nil` when it was transcribed or skipped as silent.
    public var failure: EngineFailure?
    public var skippedSilent: Bool

    public init(
        index: Int, start: Double, end: Double, text: String = "", failure: EngineFailure? = nil,
        skippedSilent: Bool = false
    ) {
        self.index = index
        self.start = start
        self.end = end
        self.text = text
        self.failure = failure
        self.skippedSilent = skippedSilent
    }
}

/// What an STT module can do. The session reads `streaming` at `turn.start` to choose the batch or
/// the streaming turn flow — a descriptor no code branches on may not ship.
public struct STTCapabilities: Sendable, Equatable {
    /// `true` when the engine consumes audio as it arrives and emits partial results.
    public var streaming: Bool
    /// BCP-47-ish codes the engine accepts, or `nil` when it accepts any / auto-detects.
    public var languages: [String]?
    /// Sample rate the engine wants its audio in.
    public var wantsSampleRate: Double

    public init(streaming: Bool, languages: [String]? = nil, wantsSampleRate: Double) {
        self.streaming = streaming
        self.languages = languages
        self.wantsSampleRate = wantsSampleRate
    }
}

/// Audio handed to an ``STTEngine``: a complete buffer for batch engines, or a live stream for
/// streaming ones. The session picks the case from ``STTCapabilities/streaming``.
public enum STTAudioSource: Sendable {
    case samples([Float], sampleRate: Double)
    case stream(AsyncStream<[Float]>, sampleRate: Double)
}
