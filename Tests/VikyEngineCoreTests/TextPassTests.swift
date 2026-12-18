import Foundation
import Testing

@testable import VikyEngineCore

/// The two pure text passes the speak path applies. Each named defect from the
/// plan has a check that goes red under it.
@Suite struct TextPassTests {

    // MARK: - TTSTextSanitizer

    @Test func markdownIsStrippedToPlainSpeechableText() {
        let input = "Call **Jane** at *noon* about the `API` — see [the doc](https://x.io)."
        let out = TTSTextSanitizer.sanitize(input)
        #expect(out == "Call Jane at noon about the API - see the doc.")
    }

    @Test func smartPunctuationBecomesASCII() {
        let input = "“quotes” and ‘apostrophes’ — an em–dash … ellipsis."
        let out = TTSTextSanitizer.sanitize(input)
        #expect(out == "\"quotes\" and 'apostrophes' - an em-dash ... ellipsis.")
    }

    @Test func tablePipesBecomeSpeechSeparators() {
        #expect(TTSTextSanitizer.sanitize("a|b") == "a b")
    }

    @Test func onlyAllowlistedCharactersSurvive() {
        let input = "héllo ☃ world #@!"
        let out = TTSTextSanitizer.sanitize(input)
        // Unicode letters survive; the snowman, '#', and '@' are stripped; '!' stays.
        #expect(out == "héllo  world !")
    }

    // MARK: - VocabularyCorrector

    /// `code x` (a stray space between two words) collapses to `Codex` via the
    /// N+1 fuzzy window — the off-by-one defect class the plan names.
    @Test func splitWordAbsorbsViaNPlusOneWindow() {
        let corrector = VocabularyCorrector(terms: ["Codex"])
        #expect(corrector.correct("write the code x now") == "write the Codex now")
    }

    /// A 3-char term recases but does not fuzz: `api` → `API`, but `apz` (one edit,
    /// still under 4 chars) is left alone — the threshold-misapplied defect.
    @Test func shortTermRecasesButDoesNotFuzz() {
        let corrector = VocabularyCorrector(terms: ["API"])
        #expect(corrector.correct("the api call") == "the API call")
        #expect(corrector.correct("the apz call") == "the apz call")
    }

    /// A window replaced once is consumed and never re-matched — the cascading
    /// rewrite defect.
    @Test func replacementDoesNotCascade() {
        let corrector = VocabularyCorrector(terms: ["Codex"])
        #expect(corrector.correct("code x and code x") == "Codex and Codex")
        // The replacement text "Codex" is not re-scanned into itself.
        #expect(corrector.correct("code x") == "Codex")
    }

    @Test func emptyGlossaryIsANoop() {
        let corrector = VocabularyCorrector(terms: [])
        #expect(corrector.correct("anything at all") == "anything at all")
    }
}
