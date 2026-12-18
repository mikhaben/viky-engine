import Foundation

/// Turns cumulative provider results into source-labelled, window-sized durable segments.
/// Preview text is deliberately emitted as an event only; only settled finals become storage data.
public struct MeetingTranscriptAssembler: Sendable {
    private struct Window: Sendable {
        let source: MeetingAudioSource
        let id: MeetingSTTWindowID
        var start: Double
        var end: Double
        var firstFedStart: Double?
        var latestFedEnd: Double?
        var cumulative = ""
        var preview = ""
        var settled = false
        var staged: MeetingTranscriptSegment?
    }

    private var windows: [MeetingAudioSource: [MeetingSTTWindowID: Window]] = [:]
    private var order: [MeetingAudioSource: [MeetingSTTWindowID]] = [:]
    private var emitted = Set<UUID>()

    public init() {}

    public mutating func beginWindow(source: MeetingAudioSource, id: MeetingSTTWindowID, range: ClosedRange<Double>) {
        guard range.lowerBound.isFinite, range.upperBound.isFinite, range.lowerBound >= 0,
            range.upperBound >= range.lowerBound
        else { return }
        if windows[source]?[id] != nil { return }
        let window = Window(
            source: source, id: id, start: range.lowerBound, end: range.upperBound, firstFedStart: nil,
            latestFedEnd: nil)
        windows[source, default: [:]][id] = window
        order[source, default: []].append(id)
        order[source]?.sort()
    }

    public mutating func updateWindowRange(
        source: MeetingAudioSource, id: MeetingSTTWindowID, range: ClosedRange<Double>
    ) {
        guard range.lowerBound.isFinite, range.upperBound.isFinite, range.lowerBound >= 0,
            range.upperBound >= range.lowerBound,
            var window = windows[source]?[id], !window.settled
        else { return }
        let first = min(window.firstFedStart ?? range.lowerBound, range.lowerBound)
        let latest = max(window.latestFedEnd ?? range.upperBound, range.upperBound)
        window.firstFedStart = first
        window.latestFedEnd = latest
        window.start = first
        window.end = latest
        windows[source]?[id] = window
    }

    public mutating func consume(_ result: STTResult, source: MeetingAudioSource, windowID: MeetingSTTWindowID)
        -> [MeetingEvent]
    {
        guard var window = windows[source]?[windowID] else {
            return [
                failure(
                    source: source, code: "meeting-stt-unknown-window",
                    message: "STT result referenced unknown window \(windowID.rawValue)")
            ]
        }
        let incoming = normalize(result.text)
        let locked = normalize(window.cumulative)
        switch result.state {
        case .preview:
            // A preview is a replaceable hypothesis. It may revise earlier preview words, but once
            // text locks it cannot retract that committed prefix.
            guard locked.isEmpty || incoming.hasPrefix(locked) else {
                return [
                    failure(
                        source: source, code: "meeting-stt-noncumulative",
                        message: "STT window \(windowID.rawValue) returned non-cumulative text")
                ]
            }
            window.preview = incoming
            windows[source]?[windowID] = window
            return incoming.isEmpty ? [] : [.transcriptPreview(source, text: incoming)]
        case .locked:
            guard locked.isEmpty || incoming.hasPrefix(locked) else {
                return [
                    failure(
                        source: source, code: "meeting-stt-noncumulative",
                        message: "STT window \(windowID.rawValue) returned non-cumulative text")
                ]
            }
            window.cumulative = incoming
            window.preview = incoming
            windows[source]?[windowID] = window
            return incoming.isEmpty ? [] : [.transcriptPreview(source, text: incoming)]
        case .final:
            // The final is the window's settled text even when it rewrites the locked prefix: an
            // adapter may post-process only its final (Parakeet's vocabulary corrector recases and
            // respells words the locked text already committed).
            if !window.settled {
                window.settled = true
                window.cumulative = incoming
                window.preview = ""
                if !incoming.isEmpty {
                    window.staged = MeetingTranscriptSegment(
                        source: source, startSeconds: window.start, endSeconds: window.end, text: incoming)
                }
                windows[source]?[windowID] = window
            }
            return releaseSettled(source: source)
        }
    }

    public mutating func finish(source: MeetingAudioSource, windowID: MeetingSTTWindowID) -> [MeetingEvent] {
        guard let window = windows[source]?[windowID], !window.settled else {
            return releaseSettled(source: source)
        }
        return consume(STTResult(text: window.cumulative, state: .final), source: source, windowID: windowID)
    }

    private mutating func releaseSettled(source: MeetingAudioSource) -> [MeetingEvent] {
        var output: [MeetingEvent] = []
        guard let ids = order[source] else { return output }
        for id in ids {
            guard let window = windows[source]?[id], window.settled else { break }
            if let segment = window.staged, !emitted.contains(segment.id) {
                emitted.insert(segment.id)
                output.append(.transcriptSegment(segment))
                windows[source]?[id]?.staged = nil
            }
        }
        return output.sorted { lhs, rhs in
            guard case .transcriptSegment(let left) = lhs, case .transcriptSegment(let right) = rhs else {
                return false
            }
            if left.startSeconds != right.startSeconds { return left.startSeconds < right.startSeconds }
            if left.endSeconds != right.endSeconds { return left.endSeconds < right.endSeconds }
            if left.source.rawValue != right.source.rawValue { return left.source.rawValue < right.source.rawValue }
            return left.id.uuidString < right.id.uuidString
        }
    }

    private func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func failure(source: MeetingAudioSource, code: String, message: String) -> MeetingEvent {
        .failure(source: source, EngineFailure(module: .stt, kind: .recoverable, code: code, message: message))
    }
}
