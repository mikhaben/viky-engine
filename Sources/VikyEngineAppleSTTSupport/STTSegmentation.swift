import Foundation

/// Where a long take is cut into parts for the cloud adapters, and how a part that could not be
/// transcribed is marked in the joined text.
///
/// Cuts land in pauses: each part ends at the quietest 300 ms inside the last 30 s before its
/// limit, with no overlap. Dictation is one close-mic speaker who pauses every few seconds, so an
/// energy minimum over 30 s falls in a pause, and a cut in silence needs no overlap and no
/// deduplication when the parts are joined — which is where chunking implementations grow their
/// bugs (meetily `audio/common.rs` cuts at the lowest-RMS window near its target the same way).
public enum STTSegmentation {

    /// The part length for every endpoint without a longer documented allowance, in seconds.
    ///
    /// Receipts: a 668 s take went through OpenAI `gpt-transcribe` in one request and came back
    /// complete (viky-voice history, 2026-09-27); OpenAI's community-reported hard cap is 1,400 s;
    /// Groq's chunking cookbook uses 600 s; and 600 s of uncompressed 16 kHz 16-bit WAV is
    /// 19.2 MB, under every 25 MB upload ceiling even with compression off.
    public static let defaultSegmentSeconds: Double = 600

    /// The longest part any adapter uses (Mistral, ElevenLabs), in seconds. Mistral documents 60
    /// minutes per request and ElevenLabs 10 hours, so 1,200 s halves their request count without
    /// nearing either limit. Consumers size their watchdogs against this worst case.
    public static let longestSegmentSeconds: Double = 1200

    /// The fixed head of every gap marker. ``isGapMarker(_:)`` matches the whole marker.
    public static let gapMarkerPrefix = "[untranscribed "

    /// `true` when `text` is exactly one gap marker as ``gapMarker(start:end:)`` writes it: the
    /// prefix, two timestamps (`m:ss` below one hour, `h:mm:ss` from one hour) joined by an en
    /// dash, and the closing bracket. Nothing looser — a consumer keeps these spans while stripping
    /// every other bracketed artifact, so a near miss must not qualify.
    public static func isGapMarker(_ text: some StringProtocol) -> Bool {
        let text = String(text)
        guard text.hasPrefix(gapMarkerPrefix), text.hasSuffix("]") else { return false }
        let times = text.dropFirst(gapMarkerPrefix.count).dropLast().split(
            separator: "–", omittingEmptySubsequences: false)
        let timestamp = #/[1-9]\d*:[0-5]\d:[0-5]\d|[1-5]?\d:[0-5]\d/#
        return times.count == 2 && times.allSatisfy { $0.wholeMatch(of: timestamp) != nil }
    }

    /// `"[untranscribed 10:02–20:05]"` for a part that covered 602–1,205 s of the take.
    public static func gapMarker(start: Double, end: Double) -> String {
        "\(gapMarkerPrefix)\(timeRange(start: start, end: end))]"
    }

    /// `"10:02–20:05"`: both ends in whole seconds, rounded down, joined by an en dash.
    package static func timeRange(start: Double, end: Double) -> String {
        "\(timestamp(start))–\(timestamp(end))"
    }

    private static func timestamp(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        let hours = total / 3600
        let minutes = total % 3600 / 60
        let secs = total % 60
        func twoDigits(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }
        return hours > 0
            ? "\(hours):\(twoDigits(minutes)):\(twoDigits(secs))"
            : "\(minutes):\(twoDigits(secs))"
    }

    /// How far before a part's limit the cut may move to find a pause, in seconds. A dictating
    /// speaker pauses every few seconds, so 30 s always holds one; the cost of a wider window is
    /// only a shorter part.
    private static let searchSeconds: Double = 30

    /// The stretch whose mean energy is scored, in seconds: long enough that a gap between two
    /// words (~100 ms) cannot win over a real pause, short enough to fit inside one.
    private static let quietSeconds: Double = 0.3

    /// The step the scored stretch slides by, in seconds. The cut lands mid-stretch, so a 50 ms
    /// step keeps it well inside any pause the 300 ms stretch fits in.
    private static let hopSeconds: Double = 0.05

    /// Contiguous ranges covering `0..<samples.count`, each at most `segmentSeconds` long, cut
    /// at the quietest point near each limit.
    ///
    /// A take that fits in one part — including an empty one — comes back as the single range
    /// `0..<samples.count`, as does input outside the admitted domain (`sampleRate` finite and
    /// positive, `segmentSeconds` finite and at least 1 s): the callers pass constants, so that is
    /// a guard rather than a feature.
    ///
    /// Scans at most ``searchSeconds`` of audio per cut, with a sum-of-squares prefix allocated
    /// for that window alone — a whole-take prefix would add ~920 MB at two hours.
    package static func plan(samples: [Float], sampleRate: Double, segmentSeconds: Double) -> [Range<Int>] {
        let whole = [0..<samples.count]
        guard sampleRate.isFinite, sampleRate > 0, segmentSeconds.isFinite, segmentSeconds >= 1 else {
            return whole
        }
        // Compared in floating point first so an enormous limit cannot trap the `Int` conversion.
        let limit = segmentSeconds * sampleRate
        guard limit < Double(samples.count), limit >= 1 else { return whole }
        let maxLen = Int(limit)

        let searchLen = Int(searchSeconds * sampleRate)
        let quietLen = max(1, Int(quietSeconds * sampleRate))
        let hop = max(1, Int(hopSeconds * sampleRate))

        var ranges: [Range<Int>] = []
        var start = 0
        while samples.count - start > maxLen {
            let upper = start + maxLen
            let lower = max(start + 1, upper - searchLen)
            let cut: Int
            if upper - lower < quietLen {
                cut = upper
            } else {
                cut = quietestPoint(in: samples, lower: lower, upper: upper, quietLen: quietLen, hop: hop)
            }
            ranges.append(start..<cut)
            start = cut
        }
        ranges.append(start..<samples.count)
        return ranges
    }

    /// The middle of the lowest-energy `quietLen` stretch starting in `lower...` and ending by
    /// `upper`; ties go to the later stretch, so the part stays as long as it can.
    private static func quietestPoint(in samples: [Float], lower: Int, upper: Int, quietLen: Int, hop: Int) -> Int {
        var prefix = [Double](repeating: 0, count: upper - lower + 1)
        for index in lower..<upper {
            let sample = Double(samples[index])
            prefix[index - lower + 1] = prefix[index - lower] + sample * sample
        }
        var best = lower
        var bestScore = Double.infinity
        var position = lower
        while position + quietLen <= upper {
            let score = prefix[position + quietLen - lower] - prefix[position - lower]
            if score <= bestScore {
                bestScore = score
                best = position
            }
            position += hop
        }
        return best + quietLen / 2
    }
}
