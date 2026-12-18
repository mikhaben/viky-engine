import Foundation

/// Sanitizes text destined for speech synthesis: markdown → plain, smart
/// punctuation → ASCII, and anything outside the speechable allowlist stripped.
///
/// Foundation-only. Rules per speech-to-speech `LLM/utils.py` and pipecat
/// `markdown_text_filter.py`: a model that returns "**please** dial #123" should
/// reach the synthesizer as "please dial 123".
public enum TTSTextSanitizer {
    /// Sanitize `text` for speech: plain text, ASCII punctuation, allowlisted
    /// characters only.
    public static func sanitize(_ text: String) -> String {
        stripToAllowlist(stripMarkdown(normalizeSmartPunctuation(text)))
    }

    /// Curly quotes, dashes, and ellipsis → ASCII.
    private static func normalizeSmartPunctuation(_ text: String) -> String {
        var result = text
        let map: [(String, String)] = [
            ("\u{2018}", "'"), ("\u{2019}", "'"),
            ("\u{201C}", "\""), ("\u{201D}", "\""),
            ("\u{2013}", "-"), ("\u{2014}", "-"),
            ("\u{2026}", "..."),
            ("\u{00B7}", "-"),
            ("\u{2192}", "->"),
        ]
        for (from, to) in map {
            result = result.replacingOccurrences(of: from, with: to)
        }
        return result
    }

    /// Strip markdown structure; links keep their label, fenced code is dropped,
    /// emphasis/list/heading markers are removed.
    private static func stripMarkdown(_ text: String) -> String {
        var result = text
        // Fenced code blocks: drop entirely.
        result = replacing(result, pattern: "```[\\s\\S]*?```", template: "")
        // Inline code: keep the contents, drop the backticks.
        result = replacing(result, pattern: "`([^`\\n]+)`", template: "$1")
        // Links [label](url) -> label.
        result = replacing(result, pattern: "\\[([^\\]]+)\\]\\([^)]*\\)", template: "$1")
        // Headings: strip leading # markers (closed markers too).
        result = replacing(result, pattern: "^#{1,6}[ \\t]+(.*?)(?:[ \\t]+#+[ \\t]*)?$", template: "$1")
        // Bold/italic emphasis.
        result = replacing(result, pattern: "\\*\\*", template: "")
        result = replacing(result, pattern: "(^|[\\s(\\.])\\*(\\S)", template: "$1$2")
        result = replacing(result, pattern: "(\\S)\\*(?=$|[\\s).,!?;:])", template: "$1")
        result = replacing(result, pattern: "_(\\S+?)_", template: "$1")
        // List markers.
        result = replacing(result, pattern: "^\\s*[-*+]\\s+", template: "")
        result = replacing(result, pattern: "^\\s*\\d+\\.\\s+", template: "")
        // Table pipes and separators.
        result = replacing(result, pattern: "\\|", template: " ")
        result = replacing(result, pattern: "^\\s*:?-+:?\\s*$", template: "")
        return result
    }

    /// `replacingOccurrences(options: .regularExpression)` has no line-anchor flag,
    /// so line-based markdown markers go through `NSRegularExpression` with
    /// `.anchorsMatchLines` — `^`/`$` then bind to line boundaries, not the string.
    private static func replacing(_ text: String, pattern: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    /// Keep only letters (Unicode), digits, whitespace, and `.,;:!?'"()-`.
    private static let allowlist: CharacterSet = {
        var set = CharacterSet.letters
        set.formUnion(.decimalDigits)
        set.formUnion(.whitespacesAndNewlines)
        set.insert(charactersIn: ".,;:!?'\"()-")
        return set
    }()

    private static func stripToAllowlist(_ text: String) -> String {
        String(text.unicodeScalars.filter { allowlist.contains($0) })
    }
}
