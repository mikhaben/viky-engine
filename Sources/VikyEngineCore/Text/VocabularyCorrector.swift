import Foundation

/// Post-transcription glossary correction for dictation transcripts.
///
/// The user maintains an optional glossary of words/phrases; every transcript is
/// corrected against it. Two tiers per term: **recase** (case-insensitive exact
/// match adopts the glossary casing) and **fuzzy** (Levenshtein within a
/// length-scaled threshold, terms under 4 chars excluded). Punctuation and
/// spacing survive byte-for-byte; a window once replaced can't match again.
///
/// Port of open-whisperer `VocabularyCorrector.swift`, restructured to the
/// engine's `init(terms:)/correct(_:)` shape.
public struct VocabularyCorrector: Sendable {
    /// Hard cap on the number of terms, matching the reference: a larger glossary
    /// is truncated rather than corrected, with a naming failure surfaced by the
    /// caller if it cares.
    public static let maxTerms = 200

    private let terms: [String]

    public init(terms: [String]) {
        self.terms = Array(terms.prefix(Self.maxTerms))
    }

    /// Correct `text` against the glossary supplied at init.
    public func correct(_ text: String) -> String {
        Self.apply(text, glossary: terms)
    }

    /// Correct `text` against `glossary`. Terms are matched longest-first over
    /// word n-grams: windows of the term's own word count N (recase + fuzzy)
    /// and N+1 (fuzzy only — absorbs splits like "code x" -> "Codex"). A
    /// replacement consumes its window; consumed words can't match again.
    private static func apply(_ text: String, glossary: [String]) -> String {
        guard !text.isEmpty, !glossary.isEmpty else { return text }

        var tokens = tokenize(text)
        let wordPositions = tokens.indices.filter { tokens[$0].isWord }
        guard !wordPositions.isEmpty else { return text }

        // Per word position: true once a replacement consumed it.
        var consumed = [Bool](repeating: false, count: wordPositions.count)
        let allTermsLowered = Set(glossary.map { $0.lowercased() })
        var cachedWindows: [Int: [String?]] = [:]
        var collapsedCandidates: [String: String] = [:]

        /// The window's words joined with single spaces, lowercased. Each distinct window size is
        /// materialized once and only windows touched by a replacement are invalidated.
        func candidate(at start: Int, size: Int) -> String? {
            let end = start + size
            guard end <= wordPositions.count else { return nil }
            for pos in start..<end where consumed[pos] { return nil }
            if size > 1 {
                for pos in start..<(end - 1) {
                    for i in (wordPositions[pos] + 1)..<wordPositions[pos + 1]
                    where !tokens[i].text.allSatisfy(\.isWhitespace) {
                        return nil
                    }
                }
            }
            if cachedWindows[size] == nil {
                cachedWindows[size] = Array(repeating: nil, count: wordPositions.count - size + 1)
            }
            if let cached = cachedWindows[size]?[start] { return cached }
            let value = (start..<end).map { tokens[wordPositions[$0]].text }
                .joined(separator: " ").lowercased()
            cachedWindows[size]?[start] = value
            return value
        }

        func invalidateWindows(overlapping start: Int, size: Int) {
            let lastWord = start + size - 1
            for windowSize in cachedWindows.keys {
                guard windowSize <= wordPositions.count else { continue }
                let lastStart = wordPositions.count - windowSize
                let firstStart = max(0, start - windowSize + 1)
                let finalStart = min(lastStart, lastWord)
                guard firstStart <= finalStart else { continue }
                for index in firstStart...finalStart { cachedWindows[windowSize]?[index] = nil }
            }
        }

        func collapsed(_ value: String) -> String {
            if let cached = collapsedCandidates[value] { return cached }
            let result = collapseRepeats(value)
            collapsedCandidates[value] = result
            return result
        }

        /// The original text spanned by the window, verbatim (words + internal separators).
        func originalText(at start: Int, size: Int) -> String {
            tokens[wordPositions[start]...wordPositions[start + size - 1]]
                .map(\.text).joined()
        }

        /// Replace the window with `term`: the first word token carries the term;
        /// the remaining word tokens and the separators between them are dropped.
        /// Every word token in the window is consumed.
        func replace(at start: Int, size: Int, with term: String) {
            let lo = wordPositions[start]
            let hi = wordPositions[start + size - 1]
            tokens[lo].text = term
            if hi > lo {
                for i in (lo + 1)...hi { tokens[i].text = "" }
            }
            for pos in start..<(start + size) { consumed[pos] = true }
            invalidateWindows(overlapping: start, size: size)
        }

        struct PreparedTerm {
            let value: String
            let wordCount: Int
            let target: String
            let collapsedTarget: String
            let threshold: Int
        }

        // Longest terms first (precomputed word count, then character count) so multi-word phrases
        // win over their own sub-words without splitting or counting during sort comparisons.
        let orderedTerms = glossary.compactMap { term -> PreparedTerm? in
            let words = term.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else { return nil }
            let target = words.joined(separator: " ").lowercased()
            guard target.count >= 4 else {
                return PreparedTerm(
                    value: term, wordCount: words.count, target: target,
                    collapsedTarget: target, threshold: 0)
            }
            let threshold = target.count <= 5 ? 1 : (target.count <= 9 ? 2 : 3)
            return PreparedTerm(
                value: term, wordCount: words.count, target: target,
                collapsedTarget: collapseRepeats(target), threshold: threshold)
        }.sorted {
            if $0.wordCount != $1.wordCount { return $0.wordCount > $1.wordCount }
            return $0.value.count > $1.value.count
        }

        let groupedTerms = Dictionary(grouping: orderedTerms, by: \.wordCount)
        for wordCount in groupedTerms.keys.sorted(by: >) {
            for prepared in groupedTerms[wordCount]! {
                let term = prepared.value
                let n = prepared.wordCount
                let target = prepared.target

                // Recase tier (window size N): exact case-insensitive match whose
                // original text differs from the term adopts the term verbatim.
                var start = 0
                while start + n <= wordPositions.count {
                    if candidate(at: start, size: n) == target,
                        originalText(at: start, size: n) != term
                    {
                        replace(at: start, size: n, with: term)
                        start += n
                    } else {
                        start += 1
                    }
                }

                // Fuzzy tier: only for targets >= 4 chars; threshold scales with the
                // target's length. Distance is measured on geminate-collapsed strings
                // ("cocorro" -> "cocoro") — dictation noise doubles letters, and plain
                // Levenshtein would put the spec's canonical miss-hear ("cocorro" ->
                // Kokoro, collapsed distance 2) just past the 6-char threshold.
                guard prepared.threshold > 0 else { continue }
                let threshold = prepared.threshold
                let collapsedTarget = prepared.collapsedTarget
                // Size N+1 before N so a split term ("code x") is absorbed whole
                // before the N window could fuzzy-grab its first half alone.
                for size in [n + 1, n] {
                    // A short target one edit from a single word captures real words:
                    // with "Codex" (5) that rewrote "code" and "codec". Only the
                    // split-absorption window (size > n, e.g. "code x") stays fuzzy at
                    // that length — a stray space is dictation noise, a different word
                    // is not. Longer targets keep fuzzy for both window sizes.
                    if size == n && target.count < 6 { continue }
                    var start = 0
                    while start + size <= wordPositions.count {
                        guard let cand = candidate(at: start, size: size),
                            cand != target,
                            !allTermsLowered.contains(cand),  // never fuzzy-capture another term
                            !isPureExtension(of: cand, target: collapsedTarget),
                            levenshtein(collapsed(cand), collapsedTarget, limit: threshold)
                                <= threshold
                        else {
                            start += 1
                            continue
                        }
                        replace(at: start, size: size, with: term)
                        start += size
                    }
                }
            }
        }

        return tokens.map(\.text).joined()
    }

    /// True when the candidate is a strict prefix of the target — i.e. the "match" is
    /// pure insertion at the end. That class is almost always a real word the user
    /// meant: with the glossary term "Codex", `levenshtein("code", "codex") == 1` is
    /// inside the 5-char threshold, so "write the code now" became "write the Codex
    /// now". Genuine mis-hears substitute or transpose letters ("cocorro" → Kokoro)
    /// rather than simply stopping short, so excluding prefixes costs nothing real.
    private static func isPureExtension(of candidate: String, target collapsedTarget: String) -> Bool {
        let collapsedCandidate = collapseRepeats(candidate)
        return collapsedCandidate.count < collapsedTarget.count
            && collapsedTarget.hasPrefix(collapsedCandidate)
    }

    // MARK: - Internals

    private struct Token {
        var text: String
        let isWord: Bool
    }

    /// Tokenize preserving separators: runs of letters/digits/apostrophes are
    /// word tokens; every other run passes through untouched, so reassembly
    /// reproduces the input byte-for-byte when nothing matches.
    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var currentIsWord = false
        for ch in text {
            let isWord = ch.isLetter || ch.isNumber || ch == "'" || ch == "\u{2019}"
            if current.isEmpty || isWord == currentIsWord {
                current.append(ch)
            } else {
                tokens.append(Token(text: current, isWord: currentIsWord))
                // The branch above appended; now start the new run with `ch`.
                current = String(ch)
            }
            currentIsWord = isWord
        }
        if !current.isEmpty { tokens.append(Token(text: current, isWord: currentIsWord)) }
        return tokens
    }

    private static func wordCount(_ s: String) -> Int {
        s.split(whereSeparator: \.isWhitespace).count
    }

    /// Collapse runs of the same character ("cocorro" -> "cocoro") before
    /// measuring distance, so geminate dictation noise doesn't count as an edit.
    private static func collapseRepeats(_ s: String) -> String {
        var out = ""
        var last: Character?
        for ch in s where ch != last {
            out.append(ch)
            last = ch
        }
        return out
    }

    /// Classic two-row DP Levenshtein, with an early exit returning `limit + 1`
    /// when the length difference alone already exceeds `limit`.
    private static func levenshtein(_ a: String, _ b: String, limit: Int) -> Int {
        let x = Array(a)
        let y = Array(b)
        if abs(x.count - y.count) > limit { return limit + 1 }
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var prev = Array(0...y.count)
        var curr = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            curr[0] = i
            for j in 1...y.count {
                let cost = x[i - 1] == y[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[y.count]
    }
}
