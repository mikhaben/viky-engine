import Foundation
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// Speech synthesis through OpenRouter's OpenAI-compatible `POST /api/v1/audio/speech`.
///
/// A cheap per-request value (M1, T5). One endpoint, one key, many vendors behind it — which is
/// exactly what makes it the awkward one: the *voice* roster belongs to whichever vendor the model
/// routes to, and there is no roster that spans them.
///
/// Wire facts verified against openrouter.ai/docs, 2026-08-02.
public struct OpenRouterTTSEngine: TTSEngine, APIKeyVerifying {

    public let id = ModuleID(rawValue: "openrouter-tts")

    public let capabilities: TTSCapabilities

    /// Empty by construction: voices vary per routed model with no single roster, so any id may be
    /// legal depending on the model. See ``defaultVoice(forModel:)``.
    public static let voices: [TTSVoiceOption] = []

    /// The voice to use when neither the request nor the adapter names one — **per model**, and
    /// `nil` where this package cannot answer honestly (T8).
    ///
    /// The bug this replaces: a single house default of `alloy` for every model, which pairs an
    /// OpenAI voice name with MiniMax, Microsoft and Kokoro models that have never heard of it. The
    /// rule here is that a default is only offered where the routed vendor is one this engine
    /// *also* speaks to natively, so the value is the same receipted constant its own adapter
    /// publishes rather than a guess:
    ///
    /// - `openai/*` → ``OpenAISpeechTTSEngine/defaultVoice``
    /// - `x-ai/*` → ``XAITTSEngine/defaultVoice`` (the endpoint's documented default)
    /// - everything else (`minimax/…`, `microsoft/…`, `google/…`, `hexgrad/…`) → `nil`
    ///
    /// `nil` becomes a `tts-no-voice` failure naming the model, which is the honest answer: those
    /// vendors' rosters are not in this package, and inventing a default is how the original bug
    /// was born. A consumer that holds the roster passes the voice explicitly and never sees this.
    public static func defaultVoice(forModel model: String) -> String? {
        let id = model.lowercased()
        if id.hasPrefix("openai/") { return OpenAISpeechTTSEngine.defaultVoice }
        if id.hasPrefix("x-ai/") { return XAITTSEngine.defaultVoice }
        return nil
    }

    /// Model-conditional (T9), and the correction of a wrong comment rather than a new feature: the
    /// shipped client omitted `instructions` because "the endpoint has none", which is not what
    /// OpenRouter documents — it passes provider-specific fields through to the routed vendor.
    ///
    /// True only for the OpenAI family, because `instructions` is *OpenAI's* field: every other
    /// vendor routed here documents no equivalent, and a strict one could 400 on an unknown field.
    /// A consumer reads this to decide whether to offer a style control at all; the adapter drops a
    /// style it cannot deliver rather than failing the utterance over it, because losing the styling
    /// is a smaller harm than losing the speech.
    public static func supportsVoiceInstructions(forModel model: String) -> Bool {
        model.lowercased().hasPrefix("openai/")
    }

    /// No documented per-request character ceiling: the limit belongs to whichever vendor the model
    /// routes to, and OpenRouter publishes none of its own. Nothing is enforced client-side rather
    /// than a number being invented — an over-long request comes back as that vendor's own 400,
    /// carrying that vendor's own limit, which is more useful than a guess made here.
    public static let inputCharacterLimit: Int? = nil

    static let endpoint = URL(string: "https://openrouter.ai/api/v1/audio/speech")!

    /// `GET /api/v1/key`, not the model catalogue: OpenRouter's catalogue answers unauthenticated,
    /// so it would call any string a valid key. Same probe ``STTWireDescriptor/openRouter`` names.
    static let probeURL = URL(string: "https://openrouter.ai/api/v1/key")!

    private let apiKey: String
    private let model: String
    private let voice: String
    private let style: String?
    private let inFlight = TTSRequestStream.InFlight()
    private let stream: @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse

    /// - Parameters:
    ///   - apiKey: sent as `Authorization: Bearer`.
    ///   - model: the routed model id (`minimax/speech-2.8-hd`).
    ///   - voice: a voice id **that model** accepts. Empty falls back to
    ///     ``defaultVoice(forModel:)``, which is `nil` for most models — see there.
    ///   - style: sent as `instructions` only when the model is one that accepts it.
    public init(apiKey: String, model: String, voice: String = "", style: String? = nil) {
        self.init(
            apiKey: apiKey, model: model, voice: voice, style: style,
            stream: STTHTTP.streamSender(for: .tts))
    }

    init(
        apiKey: String, model: String, voice: String, style: String?,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data
    ) {
        self.init(
            apiKey: apiKey, model: model, voice: voice, style: style,
            stream: CloudTTS.streamFromSend(send))
    }

    init(
        apiKey: String, model: String, voice: String, style: String?,
        stream: @escaping @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse
    ) {
        self.apiKey = apiKey
        self.model = model
        self.voice = voice
        self.style = style
        self.stream = stream
        capabilities = TTSCapabilities(
            voices: Self.voices.map(\.id), streamingAudioOut: true,
            outputSampleRate: 24_000,
            supportsVoiceInstructions: Self.supportsVoiceInstructions(forModel: model),
            inputCharacterLimit: Self.inputCharacterLimit ?? 0,
            defaultVoice: Self.defaultVoice(forModel: model))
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
            throw CloudTTS.missingKey(provider: "OpenRouter", adapter: "OpenRouterTTSEngine")
        }
        let voice = TTSRequestStream.voice(
            requested: request.voice, configured: voice,
            providerDefault: Self.defaultVoice(forModel: model))
        guard voice.isEmpty == false else {
            throw CloudTTS.noVoice(
                provider: "OpenRouter",
                detail: "the voice roster for \(model) belongs to the vendor it routes to, and this "
                    + "engine has no default for it. Pass the voice id that model accepts.")
        }
        let text = try CloudTTS.checkedInput(
            request.text, limit: Self.inputCharacterLimit, provider: "OpenRouter",
            detail: "for \(model)")

        let urlRequest = try Self.speechRequest(
            apiKey: apiKey, model: model, voice: voice, style: style, text: text)
        let response = try await stream(urlRequest, STTHTTP.flatTimeout)
        try await StreamingAudioDecoder.decode(
            response.chunks, fileExtension: "mp3", source: "OpenRouter",
            onFirstSound: response.markFirstSound, yield: yield)
    }

    // MARK: - Request composition

    /// The body: `{model, input, voice, response_format, instructions?}`.
    ///
    /// `response_format: "mp3"` is **not** optional here the way it is on OpenAI's own endpoint:
    /// OpenRouter's default is headerless PCM, which no container-sniffing decoder can read. Sending
    /// it explicitly is what keeps the response decodable (T8).
    ///
    /// Internal so the wire shape is asserted against the request that actually goes out.
    static func speechRequest(
        apiKey: String, model: String, voice: String, style: String?, text: String
    ) throws(EngineFailure) -> URLRequest {
        struct Body: Encodable {
            let model: String
            let input: String
            let voice: String
            let responseFormat: String
            let instructions: String?

            enum CodingKeys: String, CodingKey {
                case model, input, voice, instructions
                case responseFormat = "response_format"
            }
        }
        let trimmed = style?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let carriesStyle = supportsVoiceInstructions(forModel: model) && trimmed.isEmpty == false
        let instructions = carriesStyle ? trimmed : nil
        return try CloudTTS.jsonPOST(
            url: endpoint, headers: ["Authorization": "Bearer \(apiKey)"],
            body: Body(
                model: model, input: text, voice: voice, responseFormat: "mp3",
                instructions: instructions),
            provider: "OpenRouter")
    }

    // MARK: - Key verification (M9)

    public func verifyAPIKey() async -> APIKeyVerdict {
        guard apiKey.isEmpty == false else { return .invalid("no API key is configured for OpenRouter") }
        return await APIKeyProbe.metadataGET(
            url: Self.probeURL, headers: ["Authorization": "Bearer \(apiKey)"], provider: "OpenRouter",
            module: .tts)
    }
}
