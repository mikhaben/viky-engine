import Foundation

/// Turns ``STTHints`` into the text a provider actually receives (L2).
///
/// This is provider knowledge, which is why it sits in the engine rather than in every consumer:
/// today adding a provider means teaching one descriptor a field name, not editing an app's
/// pipeline.
public enum STTPromptComposer {

    // MARK: - Prompt

    /// Composes the decoding prompt: primer → context → terms, in that order.
    ///
    /// The order is load-bearing. A Whisper-style prompt weights later tokens more heavily, so the
    /// user's own vocabulary sits closest to the real audio and the disposable primer sits furthest
    /// from it.
    ///
    /// - Parameters:
    ///   - includingTerms: `false` when the provider takes vocabulary through its own field
    ///     (``STTWireDescriptor/VocabularyChannel/repeatedField(name:limit:)``) — sending the terms
    ///     twice would double-bias them.
    ///   - characterLimit: the descriptor's cap, or `nil` when the endpoint documents none. Over
    ///     the cap, the *head* is what goes (see ``trimmedFromHead(_:to:)``).
    public static func compose(_ hints: STTHints, includingTerms: Bool, characterLimit: Int?) -> String? {
        let context = hints.context.trimmingCharacters(in: .whitespacesAndNewlines)
        let terms = includingTerms ? cleanedTerms(hints.terms) : []

        var parts: [String] = []
        // The primer is only worth sending alongside real hint content. On its own it is the whole
        // prompt — a fixed greeting the user never wrote, conditioning every take's punctuation,
        // casing and register on it.
        if context.isEmpty == false || terms.isEmpty == false, let primer = primer(for: hints.language) {
            parts.append(primer)
        }
        if context.isEmpty == false { parts.append(context) }
        if terms.isEmpty == false { parts.append(terms.joined(separator: ", ")) }
        guard parts.isEmpty == false else { return nil }

        let text = parts.joined(separator: " ")
        guard let characterLimit, text.count > characterLimit else { return text }
        let trimmed = trimmedFromHead(text, to: characterLimit)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Cuts `text` to `limit` characters by dropping from the **head**, resuming at the next term or
    /// word boundary so the prompt never starts mid-word.
    ///
    /// Head, not tail (M4): later tokens weigh more, and the terms list is last. What a cap should
    /// cost is the primer and the front of the context — never the vocabulary the user typed in.
    package static func trimmedFromHead(_ text: String, to limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.count > limit else { return text }

        let start = text.index(text.endIndex, offsetBy: -limit)
        // The cut can land on a boundary by luck, in which case the whole tail is already clean and
        // advancing further would throw away a term for nothing.
        if isBoundary(text[text.index(before: start)]) {
            return String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let boundary = text[start...].firstIndex(where: isBoundary) else {
            // One unbroken run longer than the whole cap — a hard cut is the only cut available.
            return String(text[start...])
        }
        let advanced = String(text[text.index(after: boundary)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Advancing past the window's *only* boundary can consume the whole window — a tail that is
        // one unbroken run ending in punctuation, which is what a long URL, an identifier, or a CJK
        // sentence closed with 。 looks like at the cap. Returning nothing there is not a trim:
        // ``compose(_:includingTerms:characterLimit:)`` turns it into no prompt at all, so the user's
        // context and vocabulary are dropped silently by the very cap that exists to preserve them.
        // The hard cut is the honest floor.
        return advanced.isEmpty ? String(text[start...]) : advanced
    }

    /// Where a trimmed prompt is allowed to start: after a term separator or a word gap.
    ///
    /// Not an ASCII-only set. `isWhitespace` covers the ideographic space (U+3000) and the
    /// non-breaking space; the listed punctuation covers the full-width comma and the CJK enumeration
    /// comma and full stop. Without them a Japanese or Chinese prompt has no boundary anywhere and
    /// every trim degrades to the hard cut below — which is a mid-word cut in a script where that is
    /// mid-*character*.
    private static func isBoundary(_ character: Character) -> Bool {
        character.isWhitespace || character == "," || "、，。！？".contains(character)
    }

    /// Trimmed, non-empty terms in the order the consumer gave them, with case-insensitive
    /// duplicates dropped.
    ///
    /// The dedupe is not cosmetic: every provider that takes vocabulary as its own repeated field
    /// caps the count (Mistral at 100), and `SwiftUI`/`swiftui`/`SWIFTUI` burning three of the
    /// user's hundred slots is a limit hit for no benefit. First casing wins — the user typed it
    /// that way, and that is the spelling worth biasing toward.
    public static func cleanedTerms(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        return
            terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false && seen.insert($0.lowercased()).inserted }
    }

    // MARK: - Keyterms

    /// Hygiene for providers that take vocabulary as discrete *keyterms* — ``ElevenLabsSTTEngine``
    /// and ``XAISTTEngine``. One rule for both rather than two that drift.
    ///
    /// Terms are **dropped**, never truncated: half a proper noun biases the decoder toward a
    /// spelling nobody wants.
    ///
    /// - ≤ 50 characters per term — both providers document this one ("The length of each keyterm
    ///   must be less than 50 characters"; "Max 100 terms, each up to 50 characters").
    /// - ≤ 5 words per term, and `<`, `>`, `{`, `}`, `[`, `]`, `\` rejected outright: **ElevenLabs'
    ///   limits**, which xAI's docs do not state either way. Applied to both anyway — the stricter
    ///   of two rules is the safe one to share, and a six-word "keyterm" or one containing a
    ///   template brace was never going to bias a decoder usefully.
    /// - Case-insensitive dedupe keeping the **first** casing seen: the user typed `SwiftUI` for a
    ///   reason, and a later `swiftui` must not overwrite it.
    /// - Capped at `limit`, default 100. This is **not** an API limit — ElevenLabs' batch endpoint
    ///   accepts 1 000 — it is a billing one: keyterms carry a 20 % surcharge, and a request with
    ///   more than 100 of them is billed at a 20 s minimum regardless of how short the take was.
    ///   A vocabulary list past 100 entries is worth more to the invoice than to the transcript.
    public static func keyterms(_ terms: [String], limit: Int = 100) -> [String] {
        var kept: [String] = []
        for term in cleanedTerms(terms) {  // trimmed, non-empty, case-insensitively deduped
            guard term.count <= 50 else { continue }
            guard term.split(whereSeparator: \.isWhitespace).count <= 5 else { continue }
            guard term.unicodeScalars.allSatisfy({ rejectedKeytermCharacters.contains($0) == false })
            else { continue }
            kept.append(term)
            if kept.count == limit { break }
        }
        return kept
    }

    private static let rejectedKeytermCharacters = CharacterSet(charactersIn: "<>{}[]\\")

    // MARK: - Effective hints

    /// The term list actually handed to a model after hygiene — what the `input.hints` wire frame
    /// should carry, so echo detection and diagnostics compare against the same vocabulary the
    /// model saw.
    ///
    /// `asKeyterms` selects the channel: `false` for the prompt path (deduped, trimmed, in the
    /// user's order), `true` for providers that take vocabulary as discrete keyterms (deduped,
    /// length/word-capped, braced characters rejected).
    public static func effectiveTerms(_ hints: STTHints, asKeyterms: Bool = false) -> [String] {
        asKeyterms ? keyterms(hints.terms) : cleanedTerms(hints.terms)
    }
    // MARK: - Primers

    /// A short, natural greeting in the hinted language, prepended to the prompt to bias the
    /// decoder's script and register before the real audio starts. `nil` for an unhinted or
    /// unrecognized language — priming needs a concrete language to prime toward.
    package static func primer(for language: String?) -> String? {
        guard let language else { return nil }
        return primers[language.lowercased()]
    }

    /// Ported verbatim from viky-voice's shipped `LanguageHint.primerSentence` — these sentences
    /// have real dictation hours behind them.
    private static let primers: [String: String] = [
        "en": "Hello there, how's your day going so far?",
        "es": "Hola, ¿qué tal va tu día hasta ahora?",
        "fr": "Bonjour, comment se passe ta journée ?",
        "de": "Hallo, wie läuft dein Tag bisher?",
        "it": "Ciao, come sta andando la tua giornata?",
        "pt": "Olá, como vai o seu dia até agora?",
        "nl": "Hallo, hoe gaat je dag tot nu toe?",
        "pl": "Cześć, jak ci dzisiaj mija dzień?",
        "sv": "Hej, hur har din dag varit hittills?",
        "uk": "Привіт, як у тебе справи сьогодні?",
        "ru": "Привет, как у тебя дела сегодня?",
        "tr": "Merhaba, günün nasıl geçiyor?",
        "ar": "مرحبًا، كيف يسير يومك حتى الآن؟",
        "hi": "नमस्ते, आपका दिन अब तक कैसा रहा?",
        "zh": "你好，今天过得怎么样？",
        "ja": "こんにちは、今日の調子はどうですか？",
        "ko": "안녕하세요, 오늘 하루 어떻게 지내세요?",
    ]
}
