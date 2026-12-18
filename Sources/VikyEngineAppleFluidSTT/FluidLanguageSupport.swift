import FluidAudio
import VikyEngineAppleSTTSupport

extension STTLanguageSupport {
    /// Parakeet TDT v3, derived from the pinned FluidAudio's own `Language` enum rather than
    /// transcribed from it.
    ///
    /// That enum drives v3's script-aware token filter, and `Language.init(rawValue:)` is the exact
    /// gate the adapter passes the hint through — deriving the set from `allCases` is what makes it
    /// impossible for this list and the wire to disagree after a FluidAudio bump.
    public static let parakeet = STTLanguageSupport(codes: Set(Language.allCases.map(\.rawValue)))

    /// Cohere Transcribe's 14 languages, derived from FluidAudio's own `CohereAsrConfig.Language`
    /// rather than transcribed from it — the same derivation-not-transcription rule as
    /// ``parakeet``, and here the enum *is* the wire: each case maps to a decoder start token.
    ///
    /// This is the one engine where ``resolve(_:)``'s `nil` does **not** mean auto-detect. Cohere
    /// has no detection at all, so ``CohereSTTEngine`` turns that `nil` into its documented default
    /// at its own call site. Neither Ukrainian nor Russian is in the set, which is why the
    /// consumer is expected to warn on an unsupported pick rather than let it be silently
    /// transcribed as something else.
    public static let cohere = STTLanguageSupport(
        codes: Set(CohereAsrConfig.Language.allCases.map(\.rawValue)))
}
