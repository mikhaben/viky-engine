import Foundation
import VikyEngineCore

/// Detects when a transcription is just the vocabulary prompt read back — Whisper
/// returning the primer/terms instead of speech. Such "echo" transcripts carry no
/// user speech and are better treated as empty.
///
/// Pure logic (no model, no audio) so the WhisperKit decode path can call it and
/// the test suite can pin every branch without loading a model.
struct PromptEchoFilter {

    /// `true` when `transcript` is the prompt (or almost entirely the glossary
    /// terms) rather than genuine speech.
    ///
    /// Inert until there are at least four glossary terms: with one or two, the
    /// overlap math misfires on any normal sentence that happens to contain them.
    static func isEcho(transcript: String, composedPrompt: String, terms: [String]) -> Bool {
        guard terms.count >= 4 else { return false }

        let normalizedTranscript = normalize(transcript)
        let normalizedPrompt = normalize(composedPrompt)
        // Whole-prompt match: the primer echo is the common case — Whisper reads
        // the greeting and terms straight back.
        if normalizedPrompt.isEmpty == false, normalizedTranscript == normalizedPrompt {
            return true
        }

        let transcriptTokens = Set(tokenize(normalizedTranscript))
        guard transcriptTokens.isEmpty == false else { return false }
        let termTokens = Set(terms.map(normalize).filter { $0.isEmpty == false })
        guard termTokens.isEmpty == false else { return false }
        let overlap = transcriptTokens.intersection(termTokens)
        let fractionOfTranscript = Double(overlap.count) / Double(transcriptTokens.count)
        let fractionOfTerms = Double(overlap.count) / Double(termTokens.count)
        // A real sentence containing a couple of glossary words must survive, so
        // flag only when the transcript is *almost entirely* glossary terms and
        // *most* of the glossary appears. Inverting these — flagging on low
        // overlap — is the named defect: a genuine take would be rejected.
        return fractionOfTranscript >= 0.9 && fractionOfTerms >= 0.7
    }

    private static func normalize(_ text: String) -> String {
        let collapsed = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return collapsed.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokenize(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}
