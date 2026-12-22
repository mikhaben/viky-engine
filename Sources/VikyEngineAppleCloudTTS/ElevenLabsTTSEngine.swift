import Foundation
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// Speech synthesis through ElevenLabs' `POST /v1/text-to-speech/{voice_id}`.
///
/// A cheap per-request value (M1, T5), and the one adapter here whose roster cannot be a constant:
/// premade voice ids are account-specific and documented to change, and cloned voices exist only in
/// the account that made them. So this is the sole ``TTSVoiceListing`` conformer (T3).
///
/// Wire facts verified against elevenlabs.io/docs/api-reference/text-to-speech/convert and the
/// character-limit help page, 2026-08-02.
public struct ElevenLabsTTSEngine: TTSEngine, APIKeyVerifying, TTSVoiceListing {

    public let id = ModuleID(rawValue: "elevenlabs-tts")

    public let capabilities: TTSCapabilities

    /// Empty, and correct: there is no roster this package can ship for this provider. The account's
    /// own voices come from ``listVoices()``. `capabilities.voices` means "accepted without a round
    /// trip", and here nothing is.
    public static let voices: [TTSVoiceOption] = []

    /// The documented per-model input ceilings (T8). The catch-all is the 5 000 characters
    /// ElevenLabs applies to everything it does not call out — including `eleven_v3` — so a model id
    /// this package has never heard of gets the *conservative* answer rather than the permissive one.
    ///
    /// - `eleven_flash_v2_5`, `eleven_turbo_v2_5`: "up to 40,000 characters (~40 minutes of audio)"
    /// - `eleven_multilingual_v2`: "up to 10,000 characters (~10 minutes of audio)"
    /// - everything else, `eleven_v3` included: 5 000
    public static func inputCharacterLimit(forModel model: String) -> Int {
        switch model.lowercased() {
        case "eleven_flash_v2_5", "eleven_turbo_v2_5": 40_000
        case "eleven_multilingual_v2": 10_000
        default: 5_000
        }
    }

    /// `false` in v1 (T9). ElevenLabs steers delivery through inline *tags inside the text*
    /// (`[whispers]`), not a parameter — mutating a user's words to carry style is a product
    /// decision, not a wire detail, so it is recorded here and not wired.
    public static let supportsVoiceInstructions = false

    /// `POST https://api.elevenlabs.io/v1/text-to-speech` — the voice id is a *path* component,
    /// appended per request, not a body field.
    static let synthesisBaseURL = URL(string: "https://api.elevenlabs.io/v1/text-to-speech")!

    /// `GET https://api.elevenlabs.io/v2/voices`. v2, not v1: the v1 endpoint is deprecated and
    /// truncates workspaces past ~500 voices.
    static let voicesURL = URL(string: "https://api.elevenlabs.io/v2/voices")!

    /// Account metadata — free to call, and unambiguous about whether the key is real. Same probe
    /// ``ElevenLabsSTTEngine`` uses, since both share the one `elevenlabs` account.
    static let probeURL = URL(string: "https://api.elevenlabs.io/v1/user")!

    /// Pages of 100, and at most this many of them. ElevenLabs' own reason for deprecating the v1
    /// endpoint is that it truncates past ~500 voices, so a workspace legitimately holds more than
    /// one page — but not 5 000 voices, and a server that answered `has_more` forever would
    /// otherwise page until the process died. Hitting it is a named failure, never a silent
    /// truncation of the user's roster.
    static let voicePageSize = 100
    static let voicePageLimit = 50

    private let apiKey: String
    private let model: String
    private let voice: String
    private let inFlight = TTSRequestStream.InFlight()
    private let send: @Sendable (URLRequest, Duration) async throws -> Data
    private let stream: @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse

    /// - Parameters:
    ///   - apiKey: sent as `xi-api-key` — ElevenLabs does not use Bearer auth.
    ///   - model: `model_id` (`eleven_flash_v2_5`, …); decides the input ceiling.
    ///   - voice: the account voice id, which becomes the endpoint's path component. May be empty
    ///     when the request carries its own; if neither does, synthesis fails with `tts-no-voice`
    ///     rather than POSTing to `…/text-to-speech/` and getting an opaque 404.
    public init(apiKey: String, model: String, voice: String = "") {
        self.init(
            apiKey: apiKey, model: model, voice: voice, send: STTHTTP.sender(for: .tts),
            stream: STTHTTP.streamSender(for: .tts))
    }

    init(
        apiKey: String, model: String, voice: String,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data
    ) {
        self.init(
            apiKey: apiKey, model: model, voice: voice, send: send,
            stream: CloudTTS.streamFromSend(send))
    }

    init(
        apiKey: String, model: String, voice: String,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data,
        stream: @escaping @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse
    ) {
        self.apiKey = apiKey
        self.model = model
        self.voice = voice
        self.send = send
        self.stream = stream
        capabilities = TTSCapabilities(
            voices: Self.voices.map(\.id),
            streamingAudioOut: true,
            outputSampleRate: 44_100,
            supportsVoiceInstructions: Self.supportsVoiceInstructions,
            inputCharacterLimit: Self.inputCharacterLimit(forModel: model),
            defaultVoice: nil)
    }

    public func isAvailable() async -> Bool { apiKey.isEmpty == false }

    public func prepare() async throws(EngineFailure) {}

    public func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        TTSRequestStream.stream(id: request.id, inFlight: inFlight) { continuation in
            try await run(request) { chunk in continuation.yield(chunk) }
        }
    }

    public func cancel(_ id: TTSRequestID) async { inFlight.cancel(id) }

    private func run(
        _ request: TTSRequest, yield: @escaping @Sendable (TTSChunk) -> Void
    ) async throws {
        guard apiKey.isEmpty == false else {
            throw CloudTTS.missingKey(provider: "ElevenLabs", adapter: "ElevenLabsTTSEngine")
        }
        let voice = TTSRequestStream.voice(requested: request.voice, configured: voice, providerDefault: nil)
        guard voice.isEmpty == false else {
            throw CloudTTS.noVoice(
                provider: "ElevenLabs",
                detail: "its voice ids are account-specific, so there is no default to fall back to. "
                    + "Pick one from ElevenLabsTTSEngine.listVoices().")
        }
        guard Self.steersTheURL(voice) == false else {
            throw CloudTTS.noVoice(
                provider: "ElevenLabs",
                detail: "\"\(voice)\" is not a voice id — it would change which URL the request goes to "
                    + "(it is a separator, or a . / .. path segment). Paste the id alone, not a URL or a "
                    + "path.")
        }
        let text = try CloudTTS.checkedInput(
            request.text, limit: Self.inputCharacterLimit(forModel: model), provider: "ElevenLabs",
            detail: "for model \(model)")

        let urlRequest = try Self.speechRequest(apiKey: apiKey, model: model, voice: voice, text: text)
        let response = try await stream(urlRequest, STTHTTP.flatTimeout)
        try await StreamingAudioDecoder.decode(
            response.chunks, fileExtension: "mp3", source: "ElevenLabs",
            onFirstSound: response.markFirstSound, yield: yield)
    }

    // MARK: - Request composition

    /// Whether a voice id would change *which URL* the request goes to, rather than name a resource
    /// under the synthesis endpoint. A pasted id that does silently retargets the request and comes
    /// back as an inscrutable 404, instead of the answer this adapter goes out of its way to give.
    ///
    /// Two ways it can, both measured on the wire (2026-08-02, `URLSession` against a raw listener):
    ///
    /// - a **separator** — `/`, `?` or `#` — which `appending(path:)` treats as structure rather
    ///   than as something to escape, so the path splits or the query and fragment begin;
    /// - a **dot segment** — `.` or `..` — which `appending(path:)` leaves alone and `URLSession`
    ///   puts on the wire verbatim (`POST /v1/text-to-speech/.. HTTP/1.1`), leaving every
    ///   normalizing server or proxy in front of the endpoint to resolve it a level up.
    ///
    /// Percent-encoded spellings are not a third way, and deliberately not matched: `appending(path:)`
    /// escapes the `%` itself, so a pasted `%2F` arrives as the literal `%252F` and names a resource
    /// nobody has — a plain 404 from the right endpoint, which is not this failure.
    ///
    /// Internal so the whole matrix is testable without a wire.
    static func steersTheURL(_ voice: String) -> Bool {
        voice.contains(where: { "/?#".contains($0) }) || voice == "." || voice == ".."
    }

    /// The body is `{text, model_id}` and the voice rides the path. No `output_format`: the default
    /// is `mp3_44100_128`, which is what this adapter decodes, and sending it would be a second
    /// place for that pairing to drift.
    ///
    /// Internal so the wire shape is asserted against the request that actually goes out.
    static func speechRequest(
        apiKey: String, model: String, voice: String, text: String
    ) throws(EngineFailure) -> URLRequest {
        struct Body: Encodable {
            let text: String
            let modelID: String

            enum CodingKeys: String, CodingKey {
                case text
                case modelID = "model_id"
            }
        }
        return try CloudTTS.jsonPOST(
            url: synthesisBaseURL.appending(path: voice).appending(path: "stream"),
            headers: ["xi-api-key": apiKey],
            body: Body(text: text, modelID: model), provider: "ElevenLabs")
    }

    // MARK: - Voice listing (T3)

    /// The account's premade and cloned voices, paged through `GET /v2/voices`.
    ///
    /// Follows the `next_page_token` cursor. The token is authoritative even when a response omits
    /// the older `has_more` flag, so a roster cannot truncate at the first page.
    public func listVoices() async throws -> [TTSVoiceOption] {
        guard apiKey.isEmpty == false else {
            throw CloudTTS.missingKey(provider: "ElevenLabs", adapter: "ElevenLabsTTSEngine")
        }

        var options: [TTSVoiceOption] = []
        var nextPageToken: String?
        var pages = 0
        repeat {
            guard pages < Self.voicePageLimit else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-voice-list-too-long",
                    message: "ElevenLabs is still reporting more voices after \(Self.voicePageLimit) pages "
                        + "of \(Self.voicePageSize) (\(options.count) collected); the roster was not "
                        + "truncated silently — stopping instead.")
            }
            pages += 1

            let request = try Self.voicesRequest(apiKey: apiKey, nextPageToken: nextPageToken)
            let data = try await send(request, STTHTTP.flatTimeout)
            let body = try STTHTTP.decode(
                VoicesBody.self, from: data, module: .tts, source: "ElevenLabs",
                expected: "a voice list (no \"voices\" array)")

            options += body.voices.map {
                TTSVoiceOption(id: $0.voiceID, displayName: $0.name, note: $0.category)
            }
            nextPageToken = body.nextPageToken
        } while nextPageToken != nil

        return options
    }

    /// One page of the voice listing. Internal so the paging query is asserted directly.
    static func voicesRequest(apiKey: String, nextPageToken: String?) throws(EngineFailure) -> URLRequest {
        guard var components = URLComponents(url: voicesURL, resolvingAgainstBaseURL: false) else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-voice-list-failed",
                message: "the ElevenLabs voice-list URL could not be composed")
        }
        var query = [URLQueryItem(name: "page_size", value: "\(voicePageSize)")]
        if let nextPageToken { query.append(URLQueryItem(name: "next_page_token", value: nextPageToken)) }
        components.queryItems = query
        guard let url = components.url else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-voice-list-failed",
                message: "the ElevenLabs voice-list URL could not be composed")
        }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        return request
    }

    struct VoicesBody: Decodable {
        struct Voice: Decodable {
            let voiceID: String
            let name: String
            /// "premade", "cloned", "professional" — the provider's own word for where the voice came
            /// from, which is the one thing about it worth carrying into a picker.
            let category: String?

            enum CodingKeys: String, CodingKey {
                case voiceID = "voice_id"
                case name, category
            }
        }
        let voices: [Voice]
        let hasMore: Bool?
        let nextPageToken: String?

        enum CodingKeys: String, CodingKey {
            case voices
            case hasMore = "has_more"
            case nextPageToken = "next_page_token"
        }
    }

    // MARK: - Key verification (M9)

    /// `GET /v1/user` with the same `xi-api-key` header synthesis uses.
    public func verifyAPIKey() async -> APIKeyVerdict {
        guard apiKey.isEmpty == false else {
            return .invalid("no API key is configured for ElevenLabs")
        }
        return await APIKeyProbe.metadataGET(
            url: Self.probeURL, headers: ["xi-api-key": apiKey], provider: "ElevenLabs", module: .tts)
    }
}
