public struct NativeTimeSpan: Sendable, Equatable {
    public let startSeconds: Double
    public let endSeconds: Double

    public init(startSeconds: Double, endSeconds: Double) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

public struct NativeWord: Sendable, Equatable {
    public let text: String
    public let startSeconds: Double
    public let endSeconds: Double?
    public let confidence: Float?

    public init(text: String, startSeconds: Double, endSeconds: Double? = nil, confidence: Float? = nil) {
        self.text = text
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.confidence = confidence
    }
}

public struct NativeDecodeResult: Sendable, Equatable {
    public let text: String
    public let language: String?
    public let confidence: Float?
    public let words: [NativeWord]?
    public let textlessSpans: [NativeTimeSpan]?

    public init(
        text: String, language: String? = nil, confidence: Float? = nil, words: [NativeWord]? = nil,
        textlessSpans: [NativeTimeSpan]? = nil
    ) {
        self.text = text
        self.language = language
        self.confidence = confidence
        self.words = words
        self.textlessSpans = textlessSpans
    }
}
