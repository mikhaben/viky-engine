import Foundation

/// One selectable voice, as the *provider* describes it (T3).
///
/// Wire truth only: the id is the string that goes on the wire, the display name is the provider's
/// own name for it, and the note carries what the provider says about it ("Recommended", "Default").
/// A consumer's own curation — which subset to show, what to call them in its UI, which is the
/// house default — stays with the consumer, exactly as the STT roster split works (L3): the engine
/// answers "what will this endpoint accept", never "what should a user see".
public struct TTSVoiceOption: Sendable, Equatable, Identifiable, Codable {
    /// The identifier the endpoint accepts.
    public var id: String
    /// The provider's own name for the voice.
    public var displayName: String
    /// The provider's own note about it, where there is one worth carrying.
    public var note: String?

    public init(id: String, displayName: String, note: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.note = note
    }
}

/// A TTS adapter whose voice roster is an account's, not a constant (T3).
///
/// Exactly one provider needs this today. ElevenLabs' premade voice ids are account-specific and
/// documented to change, and cloned voices exist only in the account that made them, so there is no
/// static list this package could ship — the roster has to be fetched with the key. Every other
/// adapter publishes `static let voices` instead, which needs no round trip and no protocol.
///
/// Separate from ``VikyEngineCore/TTSEngine`` rather than folded into it for the reason the STT
/// layer keeps `APIKeyVerifying` separate: a capability that one adapter in six has is a protocol
/// to conform to, not a method the other five have to stub out.
public protocol TTSVoiceListing: Sendable {
    /// The voices this account can speak with.
    ///
    /// Throws `EngineFailure` for anything a consumer can act on (a rejected key, an endpoint that
    /// answered nonsense) and `CancellationError` when the caller went away — a settings pane the
    /// user navigated off is not a failed fetch.
    func listVoices() async throws -> [TTSVoiceOption]
}
