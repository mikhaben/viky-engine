import Foundation

/// How one OpenAI-compatible endpoint actually wants to be talked to (M3).
///
/// The family diverges well past a field-name swap: OpenAI's `gpt-transcribe` replaced the singular
/// `language` with a repeated `languages[]` and takes vocabulary as repeated `keywords[]`; Mistral
/// takes vocabulary as repeated `context_bias` and no free-text prompt at all; OpenRouter accepts a
/// `prompt` and documents that it ignores it. Encoding that as data means adding a provider is a
/// descriptor, not another branch in ``OpenAICompatibleSTTEngine``.
///
/// Everything here was verified against the vendor's own current documentation on 2026-08-02; each
/// value carries the receipt that produced it.
public struct STTWireDescriptor: Sendable, Equatable {

    /// How a provider takes its vocabulary — the proper nouns and jargon from ``STTHints/terms``.
    public enum VocabularyChannel: Sendable, Equatable {
        /// Folded into the free-text prompt, comma-separated at the end where a Whisper-style
        /// decoder weights it most.
        case prompt
        /// One multipart part per term, all under `name`. `limit` is the documented maximum number
        /// of terms; terms past it are dropped.
        case repeatedField(name: String, limit: Int?)
        /// The endpoint has no vocabulary channel worth using.
        case unsupported
    }

    /// How to check a key for this endpoint without buying a transcription (M9, L9).
    public enum KeyProbe: Sendable, Equatable {
        /// An authenticated metadata `GET` at `path`, relative to the endpoint's own base. Free,
        /// instant, and unambiguous — the hosted providers all publish one.
        case metadataGET(path: String)
        /// No metadata endpoint to lean on, so the transcriptions endpoint is asked directly with a
        /// body that is deliberately not audio. It answers *before* it validates the audio, so
        /// "rejected the junk" is proof the key was accepted (see APIKeyProbe.junkAudioSuccess).
        case junkAudio
    }

    /// Names the provider in failures. "over the limit" without saying whose limit is a bug report
    /// nobody can act on.
    public var name: String

    /// The provider API base URL. Built-in descriptors carry their canonical endpoint; `.custom`
    /// is the only descriptor whose consumer supplies a URL separately.
    public var baseURL: URL?

    /// The multipart field name for the language code.
    ///
    /// A name, not a "style": the difference between `language=en` and `languages[]=en` *is* the
    /// name — ``STTHints`` carries one code, so the array form always emits exactly one part.
    public var languageField: String

    /// Which codes this provider honors (L3/A8), and therefore what a hint resolves to.
    public var languageSupport: STTLanguageSupport

    /// The multipart field name for the free-text decoding prompt, or `nil` when the endpoint has
    /// none worth sending.
    public var promptField: String?

    /// A defensive character cap on the composed prompt, or `nil` when the endpoint documents no
    /// limit. Over the cap the composer drops from the head (M4) — the terms tail is the part worth
    /// keeping.
    public var promptCharacterLimit: Int?

    public var vocabulary: VocabularyChannel

    /// The largest multipart upload this endpoint accepts, or `nil` when it documents none. Per
    /// provider, never a flat constant (M5): the ceilings differ by 4× across this family alone.
    public var uploadByteCeiling: Int?

    /// `false` for an endpoint that may legitimately run unauthenticated — a self-hosted server
    /// (O2). Hosted providers reject anonymous calls outright, so failing before the upload is
    /// strictly kinder than paying for it first.
    public var requiresKey: Bool

    /// How ``OpenAICompatibleSTTEngine/verifyAPIKey()`` checks a key here. One field rather than a
    /// second parallel table: the probe path is the only thing that differs between these five.
    public var keyProbe: KeyProbe

    /// The longest part a take is sent in, in seconds; a longer take is cut into parts at pauses
    /// (``STTSegmentation``). ``STTSegmentation/defaultSegmentSeconds`` unless the endpoint
    /// documents a longer per-request allowance.
    public var segmentSeconds: Double

    public init(
        name: String,
        baseURL: URL?,
        languageField: String,
        languageSupport: STTLanguageSupport,
        promptField: String?,
        promptCharacterLimit: Int?,
        vocabulary: VocabularyChannel,
        uploadByteCeiling: Int?,
        requiresKey: Bool,
        keyProbe: KeyProbe,
        segmentSeconds: Double = STTSegmentation.defaultSegmentSeconds
    ) {
        self.name = name
        self.baseURL = baseURL
        self.languageField = languageField
        self.languageSupport = languageSupport
        self.promptField = promptField
        self.promptCharacterLimit = promptCharacterLimit
        self.vocabulary = vocabulary
        self.uploadByteCeiling = uploadByteCeiling
        self.requiresKey = requiresKey
        self.keyProbe = keyProbe
        self.segmentSeconds = segmentSeconds
    }
}

extension STTWireDescriptor {

    /// OpenAI `gpt-transcribe` on `POST /v1/audio/transcriptions`.
    ///
    /// - `languages[]` **replaces** the singular `language` for this model, and the docs are
    ///   explicit that sending both is an error. Unsupported or malformed codes are rejected
    ///   outright, which is why the language still goes through ``STTLanguageSupport``.
    /// - Vocabulary rides repeated `keywords[]`; `prompt` is still accepted alongside it, so
    ///   context and terms travel on separate channels rather than competing for one string.
    /// - No published prompt length for this model (the 224-token figure is `whisper-1`'s), and
    ///   overflow is a request-level 400 rather than truncation — so there is no honest number to
    ///   cap at. Guessing one would silently drop the user's context to avoid an error that may not
    ///   exist at that length.
    /// - 25 MB: "The Transcriptions API accepts files up to 25 MB."
    ///
    /// developers.openai.com/api/docs/guides/speech-to-text, verified 2026-08-02.
    public static let openAI = STTWireDescriptor(
        name: "OpenAI",
        baseURL: URL(string: "https://api.openai.com/v1")!,
        languageField: "languages[]",
        languageSupport: .any,
        promptField: "prompt",
        promptCharacterLimit: nil,
        vocabulary: .repeatedField(name: "keywords[]", limit: nil),
        uploadByteCeiling: 25 * 1024 * 1024,
        requiresKey: true,
        keyProbe: .metadataGET(path: "models"))

    /// Groq's Whisper-class endpoint on `POST /openai/v1/audio/transcriptions`.
    ///
    /// - 890-character prompt cap. Groq documents the limit twice as "**224 tokens**", which is
    ///   ~896 characters at Whisper's ~4 chars/token; openwhispr ships 890 with boundary-safe
    ///   truncation and this matches it. Precautionary rather than measured: Groq does **not**
    ///   document whether an over-length prompt errors or is truncated, and the "only the last 224
    ///   tokens count" folklore is OpenAI's, not Groq's. Trimming from the head costs nothing if
    ///   the server would have truncated anyway, and saves the take if it would have rejected.
    /// - 25 MB, **not** the 100 MB the plan's M5 records. Groq publishes two ceilings and only one
    ///   applies here: "Max File Size — 25 MB (free tier), 100 MB (dev tier)" *and* "Max Attachment
    ///   File Size — 25 MB… use the `url` parameter for larger files". A multipart upload is an
    ///   attachment, so 25 MB is the tier-independent ceiling for this adapter; the 100 MB figure is
    ///   only reachable by handing Groq a URL to fetch, which the engine does not do.
    ///
    /// console.groq.com/docs/speech-to-text, verified 2026-08-02.
    public static let groq = STTWireDescriptor(
        name: "Groq",
        baseURL: URL(string: "https://api.groq.com/openai/v1")!,
        languageField: "language",
        languageSupport: .any,
        promptField: "prompt",
        promptCharacterLimit: 890,
        vocabulary: .prompt,
        uploadByteCeiling: 25 * 1024 * 1024,
        requiresKey: true,
        keyProbe: .metadataGET(path: "models"))

    /// Mistral Voxtral on `POST /v1/audio/transcriptions`.
    ///
    /// - No free-text prompt: Voxtral's only decoding hint is `context_bias`, a spelling-bias term
    ///   list. A Whisper-style sentence sent there would bias toward the sentence.
    /// - `context_bias` is a **repeated** field under the plain name — one part per term, up to 100
    ///   ("Provide up to 100 words or phrases"). The comma-joined single-field form viky-voice
    ///   ships is drifted: it survives in an older revision of the same doc page that
    ///   `docs.mistral.ai/**.md` still serves, while the rendered page and the OpenAPI schema
    ///   (`context_bias: array<string>`) both give the repeated form.
    /// - No documented byte cap; Voxtral bounds by duration instead — 60 minutes per request
    ///   (checked 2026-09-27), so parts run at ``STTSegmentation/longestSegmentSeconds``.
    ///
    /// docs.mistral.ai/studio-api/audio/speech_to_text/offline_transcription, verified 2026-08-02.
    public static let mistral = STTWireDescriptor(
        name: "Mistral",
        baseURL: URL(string: "https://api.mistral.ai/v1")!,
        languageField: "language",
        languageSupport: .voxtral,
        promptField: nil,
        promptCharacterLimit: nil,
        vocabulary: .repeatedField(name: "context_bias", limit: 100),
        uploadByteCeiling: nil,
        requiresKey: true,
        keyProbe: .metadataGET(path: "models"),
        segmentSeconds: STTSegmentation.longestSegmentSeconds)

    /// OpenRouter on `POST /api/v1/audio/transcriptions`.
    ///
    /// - No prompt and no vocabulary: OpenRouter states plainly that `prompt` "is accepted but
    ///   ignored". Sending it would put a hint on the wire that provably does nothing, and make the
    ///   next person debugging a vocabulary miss look in the wrong place.
    /// - 25 MB: "Multipart uploads are limited to 25 MB, the same cap OpenAI enforces."
    ///
    /// openrouter.ai/docs/guides/overview/multimodal/stt, verified 2026-08-02.
    public static let openRouter = STTWireDescriptor(
        name: "OpenRouter",
        baseURL: URL(string: "https://openrouter.ai/api/v1")!,
        languageField: "language",
        languageSupport: .any,
        promptField: nil,
        promptCharacterLimit: nil,
        vocabulary: .unsupported,
        uploadByteCeiling: 25 * 1024 * 1024,
        // `/api/v1/key` over the public model catalog: the catalog answers unauthenticated, so it
        // would call any string a valid key.
        requiresKey: true,
        keyProbe: .metadataGET(path: "key"))

    /// Fireworks' Whisper-compatible endpoint on `POST /inference/v1/audio/transcriptions`.
    public static let fireworks = STTWireDescriptor(
        name: "Fireworks",
        baseURL: URL(string: "https://api.fireworks.ai/inference/v1")!,
        languageField: "language",
        languageSupport: .any,
        promptField: "prompt",
        promptCharacterLimit: nil,
        vocabulary: .prompt,
        uploadByteCeiling: 100 * 1024 * 1024,
        requiresKey: true,
        keyProbe: .metadataGET(path: "models"))

    /// Built-in hosted descriptors. `.custom` is intentionally excluded because its URL is
    /// supplied by the consumer.
    public static let builtIns: [STTWireDescriptor] = [.openAI, .groq, .mistral, .openRouter, .fireworks]

    /// Any self-hosted or third-party OpenAI-compatible server.
    ///
    /// The original Whisper API shape, and no limits invented on the operator's behalf: their box,
    /// their ceiling. `requiresKey` is `false` because a self-hosted endpoint may legitimately run
    /// unauthenticated (O2) — a key is still sent when one is configured.
    public static let custom = STTWireDescriptor(
        name: "the custom endpoint",
        baseURL: nil,
        languageField: "language",
        languageSupport: .any,
        promptField: "prompt",
        promptCharacterLimit: nil,
        vocabulary: .prompt,
        uploadByteCeiling: nil,
        requiresKey: false,
        // No catalog to assume: a self-hosted server need not implement `/models` at all, so the
        // probe asks the one endpoint it must implement (M9).
        keyProbe: .junkAudio)
}
