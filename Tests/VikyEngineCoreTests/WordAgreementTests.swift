import Foundation
import Testing
import VikyEngineCore

@Suite("WordAgreement")
struct WordAgreementTests {

    private func word(_ text: String, at start: Double, confidence: Float) -> WordAgreement.Word {
        WordAgreement.Word(text: text, startSeconds: start, confidence: confidence)
    }

    /// Three passes that agree on six period-terminated words.
    private func agreeingPass(_ confidence: Float = 0.9) -> [WordAgreement.Word] {
        [
            word("One.", at: 0.0, confidence: confidence),
            word("Two.", at: 0.5, confidence: confidence),
            word("Three.", at: 1.0, confidence: confidence),
            word("Four.", at: 1.5, confidence: confidence),
            word("Five.", at: 2.0, confidence: confidence),
            word("Six.", at: 2.5, confidence: confidence),
        ]
    }

    /// Seven unpunctuated words — the dictation shape that never reaches the ender rule, so `fold`
    /// alone would keep the whole window reflowing. `confidence` applies to the sixth word, the last
    /// one a forced commit would lock.
    private func unpunctuatedPass(lastLockedConfidence: Float = 0.9) -> [WordAgreement.Word] {
        ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf"]
            .enumerated()
            .map { index, text in
                word(
                    text, at: Double(index) * 0.5,
                    confidence: index == 5 ? lastLockedConfidence : 0.9)
            }
    }

    @Test("a forced commit locks the agreed prefix minus its last word")
    func forceCommitLeavesTheLastAgreedWordInTheWindow() {
        var agreement = WordAgreement()
        // No sentence ender anywhere: folding alone never commits, however long this runs.
        for _ in 0..<3 { #expect(agreement.fold(pass: unpunctuatedPass()) == nil) }

        let commit = agreement.forceCommit()
        // Six of the seven agreed words lock. The seventh stays in the window so the frontier is a
        // real next-word start — committing all seven would have to read past the pass's end.
        #expect(commit?.text == "alpha bravo charlie delta echo foxtrot")
        #expect(commit?.throughSeconds == 3.0)
        // The window is cleared exactly as `fold` clears it: the next lock needs three fresh passes.
        #expect(agreement.forceCommit() == nil)
    }

    @Test("a forced commit still needs three consecutive passes")
    func forceCommitNeedsThreeAgreeingPasses() {
        var agreement = WordAgreement()
        #expect(agreement.fold(pass: unpunctuatedPass()) == nil)
        #expect(agreement.fold(pass: unpunctuatedPass()) == nil)
        #expect(agreement.forceCommit() == nil)
    }

    @Test("a forced commit still needs confident boundary words")
    func forceCommitNeedsAConfidentBoundary() {
        var agreement = WordAgreement()
        for _ in 0..<3 {
            #expect(agreement.fold(pass: unpunctuatedPass(lastLockedConfidence: 0.5)) == nil)
        }
        // The word at the commit boundary is below 0.6: the whole region waits, ender or no ender.
        #expect(agreement.forceCommit() == nil)
    }

    @Test("commit lands exactly at the third-from-last sentence ender, never the tail")
    func commitsAtThirdFromLastEnder() {
        var agreement = WordAgreement()
        // First two passes converge but the window needs three before it commits.
        #expect(agreement.fold(pass: agreeingPass()) == nil)
        #expect(agreement.fold(pass: agreeingPass()) == nil)

        let commit = agreement.fold(pass: agreeingPass())
        // There are six enders; the boundary is the 4th (third-from-last), so four
        // words are locked and the frontier is the 5th word's start time.
        #expect(commit?.text == "One. Two. Three. Four.")
        #expect(commit?.throughSeconds == 2.0)
    }

    @Test("a hallucinated low-confidence pass is reported but never counted")
    func lowConfidencePassCommitsNothing() {
        var agreement = WordAgreement()
        #expect(agreement.fold(pass: agreeingPass()) == nil)
        #expect(agreement.fold(pass: agreeingPass()) == nil)

        // Mean confidence 0.01 (< 0.15 floor): discarded, advances the frontier nothing.
        let low = agreeingPass(0.01)
        #expect(agreement.fold(pass: low) == nil)

        // The next real pass is the true third counted pass, so the commit arrives now
        // — exactly as if the low pass had never been fed.
        let commit = agreement.fold(pass: agreeingPass())
        #expect(commit?.text == "One. Two. Three. Four.")
    }

    @Test("all three boundary words must be confident")
    func allBoundaryWordsNeedConfidence() {
        let lowBoundary = [
            word("One.", at: 0.0, confidence: 0.9),
            word("Two.", at: 0.5, confidence: 0.9),
            word("Three.", at: 1.0, confidence: 0.2),
            word("Four.", at: 1.5, confidence: 0.9),
            word("Five.", at: 2.0, confidence: 0.9),
            word("Six.", at: 2.5, confidence: 0.9),
        ]
        var agreement = WordAgreement()
        let highBoundary = agreeingPass()
        #expect(agreement.fold(pass: highBoundary) == nil)
        #expect(agreement.fold(pass: lowBoundary) == nil)
        // The final word is confident, but the third word at the commit boundary is not.
        #expect(agreement.fold(pass: lowBoundary) == nil)
        // The next high-confidence pass can promote the stable prefix.
        #expect(agreement.fold(pass: highBoundary)?.text == "One. Two. Three. Four.")
    }

    /// The frontier's contract: `throughSeconds` is the start of the first word *after* the commit.
    /// `ParakeetSTTEngine` trims its decode buffer to that value, so a frontier that pointed at a
    /// word already in the committed text would leave that word's audio in the window and decode it
    /// again into the tail — the same word twice in the live transcript.
    ///
    /// Five words, every one an ender: the commit consumes all but the unstable tail, which is the
    /// shape where the boundary sits closest to the end of the pass.
    @Test("the frontier is the start of a word the commit did not lock")
    func theFrontierNeverPointsAtACommittedWord() {
        let pass = [
            word("One.", at: 0.0, confidence: 0.9),
            word("Two.", at: 0.5, confidence: 0.9),
            word("Three.", at: 1.0, confidence: 0.9),
            word("Four.", at: 1.5, confidence: 0.9),
            word("Five.", at: 2.0, confidence: 0.9),
        ]
        var agreement = WordAgreement()
        #expect(agreement.fold(pass: pass) == nil)
        #expect(agreement.fold(pass: pass) == nil)

        let commit = agreement.fold(pass: pass)
        #expect(commit?.text == "One. Two. Three.")
        // 1.5 is "Four.", the first word the commit left behind — not 1.0, the last one it locked.
        #expect(commit?.throughSeconds == 1.5)
    }

    /// Across successive commits the frontier only moves forward, and it is always a word start
    /// that lies beyond everything already delivered.
    @Test("successive commits move the frontier forward")
    func theFrontierIsMonotone() {
        var agreement = WordAgreement()
        #expect(agreement.fold(pass: agreeingPass()) == nil)
        #expect(agreement.fold(pass: agreeingPass()) == nil)
        let first = agreement.fold(pass: agreeingPass())

        // The same words three seconds later: the commit cleared the window, so three fresh passes
        // are needed again before the frontier moves.
        let later = agreeingPass().map {
            word($0.text, at: $0.startSeconds + 3.0, confidence: $0.confidence)
        }
        #expect(agreement.fold(pass: later) == nil)
        #expect(agreement.fold(pass: later) == nil)
        let second = agreement.fold(pass: later)

        #expect(first?.throughSeconds == 2.0)
        #expect(second?.throughSeconds == 5.0)
        #expect((second?.throughSeconds ?? 0) > (first?.throughSeconds ?? 0))
    }

    @Test("divergence after two agreements restarts the count")
    func divergenceRestartsCount() {
        var agreement = WordAgreement()
        let topicA = agreeingPass()
        let topicB = [
            word("Alpha.", at: 0.0, confidence: 0.9),
            word("Beta.", at: 0.5, confidence: 0.9),
            word("Gamma.", at: 1.0, confidence: 0.9),
            word("Delta.", at: 1.5, confidence: 0.9),
            word("Epsilon.", at: 2.0, confidence: 0.9),
            word("Zeta.", at: 2.5, confidence: 0.9),
        ]

        #expect(agreement.fold(pass: topicA) == nil)
        #expect(agreement.fold(pass: topicA) == nil)
        // Divergent topic: restarts the window rather than carrying the stale agreement.
        #expect(agreement.fold(pass: topicB) == nil)
        // A single return to topic A does not immediately commit — the count restarted.
        #expect(agreement.fold(pass: topicA) == nil)
        #expect(agreement.fold(pass: topicA) == nil)
        let commit = agreement.fold(pass: topicA)
        #expect(commit?.text == "One. Two. Three. Four.")
    }
}
