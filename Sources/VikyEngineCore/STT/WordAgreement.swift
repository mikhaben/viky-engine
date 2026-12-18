import Foundation

/// Decides when a streamed transcript prefix is safe to lock, independent of any engine.
///
/// Ported from VoiceInk's agreement rules (the receipts below are VoiceInk source lines): the
/// engine feeds each decode pass's words in and the value type answers with a ``Commit`` when the
/// last three passes have converged on a long-enough, sentence-bounded, confident prefix. It is a
/// pure `struct` so the three named defects are pinned by unit tests with no audio or model.
///
/// The algorithm, one `fold` at a time:
/// 1. A pass whose mean word confidence is below `lowConfidenceThreshold` (0.15 — VoiceInk
///    `WordAgreement.swift`) is *reported but never counted*: it advances the frontier nothing and
///    is discarded, so a hallucinated pass can't masquerade as convergence.
/// 2. Otherwise the pass joins a window of the last three counted passes. Fewer than three → no
///    commit yet.
/// 3. The longest common word-prefix across the three must be at least `minAgreementWords` (5 —
///    VoiceInk) for any commit to be considered.
/// 4. Within that prefix, the boundary is the **third-from-last sentence ender** (VoiceInk): the
///    unstable tail is everything after the third ender, so we never lock a half-finished sentence.
/// 5. The words at the commit boundary must each clear `boundaryConfidence` (0.6 — VoiceInk); if the
///    boundary word is shaky the whole region waits.
/// 6. A pass that diverges from the running agreement (its prefix with the previous pass is shorter
///    than the prior agreement) restarts the window — the count does not survive a context switch.
public struct WordAgreement: Sendable {

    public struct Word: Sendable, Equatable {
        public let text: String
        public let startSeconds: Double
        public let confidence: Float

        public init(text: String, startSeconds: Double, confidence: Float) {
            self.text = text
            self.startSeconds = startSeconds
            self.confidence = confidence
        }
    }

    public struct Commit: Sendable, Equatable {
        /// The locked transcript text, up to and including the commit boundary.
        public let text: String
        /// The start time of the first word *after* the commit — the frontier the next decode
        /// should re-run from.
        public let throughSeconds: Double

        public init(text: String, throughSeconds: Double) {
            self.text = text
            self.throughSeconds = throughSeconds
        }
    }

    /// Mean word confidence at or above which a pass is counted toward agreement.
    public static let lowConfidenceThreshold: Float = 0.15
    /// Minimum common word-prefix length across three passes before any commit is considered.
    public static let minAgreementWords: Int = 5
    /// A boundary word must reach at least this confidence to lock its region.
    public static let boundaryConfidence: Float = 0.6

    /// The currently consecutive counted passes. A low-confidence pass is deliberately absent;
    /// it neither advances nor resets this run.
    private var consecutivePasses: [[Word]] = []

    public init() {}

    // MARK: - Folding

    /// Feed one decode pass. Returns a ``Commit`` when the running window has converged, else `nil`.
    public mutating func fold(pass: [Word]) -> Commit? {
        guard pass.isEmpty == false else { return nil }

        let mean = pass.reduce(0 as Float) { $0 + $1.confidence } / Float(pass.count)
        if mean < Self.lowConfidenceThreshold {
            // Hallucinated pass: reported by the caller, but never counted toward agreement.
            return nil
        }

        if let previous = consecutivePasses.last,
            commonPrefix(previous, pass) < Self.minAgreementWords
        {
            // A counted pass that does not sustain the minimum prefix starts a new consecutive run.
            consecutivePasses = [pass]
            return nil
        }

        consecutivePasses.append(pass)
        if consecutivePasses.count > 3 { consecutivePasses.removeFirst() }
        guard consecutivePasses.count == 3 else { return nil }

        let prefix = commonPrefix(consecutivePasses[0], consecutivePasses[1], consecutivePasses[2])
        guard prefix >= Self.minAgreementWords else { return nil }

        let enders = enderIndices(in: pass[0..<prefix])
        guard enders.count >= 3 else { return nil }

        // Cut at the third-from-last ender (the boundary is the word *after* it).
        let boundaryEnder = enders[enders.count - 3]
        var cut = boundaryEnder + 1
        guard cut <= prefix else { return nil }

        // The frontier has to be the start of a word that is *not* being committed: the caller
        // (`ParakeetSTTEngine.streamLoop`) trims its buffer to `throughSeconds`, so a frontier
        // pointing at a word already in the committed text would leave that word's audio in the
        // window and decode it a second time into the tail — the same word twice in the live
        // transcript. The ender rule already guarantees it: the boundary is the *third-from-last*
        // ender, so two enders always sit after it and `cut <= prefix - 2`. The clamp below is the
        // invariant written down rather than assumed, and it is what lets the frontier be read
        // without a force-unwrap; ``forceCommit`` keeps the same discipline by construction.
        if cut >= pass.count {
            cut = pass.count - 1
            guard cut > 0 else { return nil }
        }

        let committed = Array(pass[0..<cut])
        guard committed.suffix(3).allSatisfy({ $0.confidence >= Self.boundaryConfidence }) else {
            return nil
        }

        let through = pass[cut].startSeconds
        consecutivePasses.removeAll(keepingCapacity: true)
        return Commit(text: committed.map(\.text).joined(separator: " "), throughSeconds: through)
    }

    /// Locks the agreed prefix without waiting for a sentence ender, for the caller that has
    /// decided the uncommitted window has grown too long to keep reflowing. Unpunctuated dictation
    /// never satisfies step 4 above, so without this nothing ever locks.
    ///
    /// Every other guard still holds — three consecutive counted passes, a long-enough common
    /// prefix, confident boundary words — and the **last agreed word is deliberately left in the
    /// window**: committing one word short keeps the returned frontier a real next-word start, so
    /// the next decode resumes on a word boundary rather than mid-word, and nothing is delivered
    /// twice. Returns `nil`, changing nothing, when any guard fails.
    public mutating func forceCommit() -> Commit? {
        guard consecutivePasses.count == 3, let pass = consecutivePasses.last else { return nil }

        let prefix = commonPrefix(consecutivePasses[0], consecutivePasses[1], consecutivePasses[2])
        let cut = prefix - 1
        guard cut >= Self.minAgreementWords else { return nil }

        let committed = Array(pass[0..<cut])
        guard committed.suffix(3).allSatisfy({ $0.confidence >= Self.boundaryConfidence }) else {
            return nil
        }

        let through = pass[cut].startSeconds
        consecutivePasses.removeAll(keepingCapacity: true)
        return Commit(text: committed.map(\.text).joined(separator: " "), throughSeconds: through)
    }

    // MARK: - Internals

    /// Length of the common word-prefix across the given passes (compared by `text`).
    private func commonPrefix(_ passes: [Word]...) -> Int {
        guard let first = passes.first else { return 0 }
        guard passes.count > 1 else { return first.count }
        var length = first.count
        for other in passes.dropFirst() {
            length = min(length, other.count)
            for i in 0..<length where first[i].text != other[i].text {
                length = i
                break
            }
        }
        return length
    }

    /// Indices (within `words`) of words that end a sentence, per VoiceInk's ender set.
    private func enderIndices(in words: ArraySlice<Word>) -> [Int] {
        words.enumerated().compactMap { index, word in
            let trimmed = word.text.trimmingCharacters(in: .whitespaces)
            guard let last = trimmed.last else { return nil }
            return SentenceEnder.characters.contains(last) ? index : nil
        }
    }
}

/// Sentence-end marks VoiceInk's commit cut keys off of.
enum SentenceEnder {
    static let characters: Set<Character> = [".", "!", "?", "。", "！", "？", "…"]
}
