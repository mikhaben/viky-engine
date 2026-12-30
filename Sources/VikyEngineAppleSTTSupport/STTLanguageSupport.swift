import Foundation

/// Which language codes an engine actually accepts, and what to send when the caller's hint is not
/// one of them (L3, A8).
///
/// One shape for every engine, so a consumer has a single place to ask "what will this provider do
/// with `uk`?" — and so the settings pane, the wire, and any agent-facing echo all answer from the
/// same data instead of three copies of a per-provider `switch`.
///
/// The shared rule is ``resolve(_:)``: a hint the engine does not support resolves to `nil`, which
/// every engine here reads as auto-detect. An engine with no auto-detect at all (Cohere, Phase B)
/// applies its own documented default at its call site rather than adding a field that four
/// engines out of five would leave empty.
public struct STTLanguageSupport: Sendable, Equatable {

    /// The codes this engine accepts, or `nil` when it accepts any code and auto-detects.
    public let codes: Set<String>?

    public init(codes: Set<String>?) {
        self.codes = codes
    }

    /// Whether `code` is one this engine accepts. Always `true` for an engine that accepts any.
    public func supports(_ code: String) -> Bool {
        codes?.contains(code.lowercased()) ?? true
    }

    /// The code to actually send for `hint`.
    ///
    /// `nil` in, `nil` out — the caller asked for auto-detect. A hint the engine cannot honor also
    /// resolves to `nil`: sending a code the endpoint silently ignores produces the same transcript
    /// as auto-detect but reports a language that never ran (P4's echo depends on this being the
    /// only derivation).
    public func resolve(_ hint: String?) -> String? {
        guard let hint else { return nil }
        let code = hint.lowercased()
        return supports(code) ? code : nil
    }

    /// `capabilities.languages`' shape: a stable, sorted list, or `nil` for "any".
    public var capabilityList: [String]? {
        codes.map { $0.sorted() }
    }

    // MARK: - The engines

    /// Accepts anything and auto-detects: WhisperKit's multilingual models, and every
    /// OpenAI-compatible endpoint that routes to a Whisper-class model.
    public static let any = STTLanguageSupport(codes: nil)

    public static let elevenLabs = any

    public static let xai = any

    public static let cohereNano = STTLanguageSupport(codes: [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
    ])

    /// Mistral's Voxtral: the 13 languages its transcription endpoint documents.
    ///
    /// Ukrainian is **not** among them — the gap viky-voice has been special-casing in
    /// `effectiveLanguageCode` since the provider shipped, now data rather than a `switch`. The
    /// `language` field is typed `string|null` with no enum, so an unsupported code is not rejected;
    /// it is silently ignored, which is exactly the failure ``resolve(_:)`` turns into an honest
    /// auto-detect.
    ///
    /// Codes are *derived*: Mistral documents the 13 by name only ("English, Chinese, Hindi,
    /// Spanish, Arabic, French, Portuguese, Russian, German, Japanese, Korean, Italian, Dutch" —
    /// docs.mistral.ai/capabilities/audio, verified 2026-08-02), and publishes no code list for
    /// audio anywhere. These are the ISO 639-1 codes for those names, and the mapping is the part
    /// to re-check if Mistral ever publishes its own.
    public static let voxtral = STTLanguageSupport(codes: [
        "en", "zh", "hi", "es", "ar", "fr", "pt", "ru", "de", "ja", "ko", "it", "nl",
    ])
}
