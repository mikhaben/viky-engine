import Foundation
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// Speech synthesis through OpenAI's `POST /v1/audio/speech`.
///
/// A cheap per-request value (M1, T5): model, voice, style and key are construction data, because
/// all four are known at the moment a consumer decides to speak. There is no shared store to keep
/// in step and nothing to invalidate — the adapter *is* the selection.
///
/// Wire facts verified against platform.openai.com/docs/api-reference/audio/createSpeech, 2026-08-02.
public struct OpenAISpeechTTSEngine: TTSEngine, APIKeyVerifying {

    public let id = ModuleID(rawValue: "openai-speech")

    public let capabilities: TTSCapabilities

    /// The voice roster for `gpt-4o-mini-tts`, as OpenAI publishes it — wire truth, not curation.
    /// `marin` and `cedar` are the two OpenAI recommends for this model, which is the provider's
    /// own note and so travels with the id; which of the thirteen a consumer *shows*, and in what
    /// order, is the consumer's business (T3).
    public static let voices: [TTSVoiceOption] = [
        TTSVoiceOption(id: "marin", displayName: "Marin", note: "Recommended for gpt-4o-mini-tts"),
        TTSVoiceOption(id: "cedar", displayName: "Cedar", note: "Recommended for gpt-4o-mini-tts"),
        TTSVoiceOption(id: "alloy", displayName: "Alloy"),
        TTSVoiceOption(id: "ash", displayName: "Ash"),
        TTSVoiceOption(id: "ballad", displayName: "Ballad"),
        TTSVoiceOption(id: "coral", displayName: "Coral"),
        TTSVoiceOption(id: "echo", displayName: "Echo"),
        TTSVoiceOption(id: "fable", displayName: "Fable"),
        TTSVoiceOption(id: "nova", displayName: "Nova"),
        TTSVoiceOption(id: "onyx", displayName: "Onyx"),
        TTSVoiceOption(id: "sage", displayName: "Sage"),
        TTSVoiceOption(id: "shimmer", displayName: "Shimmer"),
        TTSVoiceOption(id: "verse", displayName: "Verse"),
    ]

    public static let realtimeVoices: [TTSVoiceOption] = [
        TTSVoiceOption(id: "marin", displayName: "Marin", note: "Recommended for gpt-realtime-2.1-mini"),
        TTSVoiceOption(id: "cedar", displayName: "Cedar", note: "Recommended for gpt-realtime-2.1-mini"),
        TTSVoiceOption(id: "alloy", displayName: "Alloy"),
        TTSVoiceOption(id: "ash", displayName: "Ash"),
        TTSVoiceOption(id: "ballad", displayName: "Ballad"),
        TTSVoiceOption(id: "coral", displayName: "Coral"),
        TTSVoiceOption(id: "echo", displayName: "Echo"),
        TTSVoiceOption(id: "sage", displayName: "Sage"),
        TTSVoiceOption(id: "shimmer", displayName: "Shimmer"),
        TTSVoiceOption(id: "verse", displayName: "Verse"),
    ]

    public static func isRealtimeModel(_ model: String) -> Bool {
        OpenAIRealtimeSpeech.isRealtimeModel(model)
    }

    public static func voices(forModel model: String) -> [TTSVoiceOption] {
        isRealtimeModel(model) ? realtimeVoices : voices
    }

    public static let realtimeInputCharacterLimit = OpenAIRealtimeSpeech.inputCharacterLimit

    /// The voice a request with none falls back to: OpenAI's own reference example uses `alloy`,
    /// and it is available on every speech model rather than only the steerable one.
    public static let defaultVoice = "alloy"

    /// "The maximum length is 4096 characters." Enforced client-side (T8) so an over-long reply
    /// fails naming its own length instead of costing a round trip to be told.
    public static let inputCharacterLimit = 4_096

    /// `gpt-4o-mini-tts` reads a free-text `instructions` field — the only provider here with a
    /// dedicated parameter for delivery rather than a convention layered on the spoken text (T9).
    public static let supportsVoiceInstructions = true

    /// `POST https://api.openai.com/v1/audio/speech`.
    ///
    /// Force-unwrapped for the same reason as the STT adapters' endpoints: a compile-time literal
    /// either parses or the build is broken.
    static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!

    /// Free key metadata — the same probe `OpenAICompatibleSTTEngine` uses for this provider, and
    /// derived from the same host so the two cannot drift apart.
    static let probeURL = APIKeyProbe.openAIModelsURL

    private let apiKey: String
    private let model: String
    private let voice: String
    private let style: String?
    private let inFlight = TTSRequestStream.InFlight()
    private let stream: @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse
    private let connectRealtime: @Sendable (URLRequest) -> RealtimeConnection
    private let realtimeTimeout: Duration
    private let onTranscriptMismatch: (@Sendable (OpenAIRealtimeTranscriptMismatch) -> Void)?

    /// - Parameters:
    ///   - apiKey: sent as `Authorization: Bearer`.
    ///   - model: the speech model (`gpt-4o-mini-tts`). No default: which model to spend money on
    ///     is the consumer's decision, not this package's.
    ///   - voice: one of ``voices``; empty falls back to ``defaultVoice``. A request that names its
    ///     own voice wins over this one.
    ///   - style: the `instructions` note — "speak slowly and warmly". Sent only when it has
    ///     content; an empty `instructions` field is a *steering instruction that says nothing*,
    ///     which is not the same as sending none.
    public init(apiKey: String, model: String, voice: String = defaultVoice, style: String? = nil) {
        self.init(
            apiKey: apiKey, model: model, voice: voice, style: style,
            stream: STTHTTP.streamSender(for: .tts),
            connectRealtime: { RealtimeConnection.open($0) },
            realtimeTimeout: STTHTTP.flatTimeout,
            onTranscriptMismatch: nil)
    }

    init(
        apiKey: String, model: String, voice: String, style: String?,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data
    ) {
        self.init(
            apiKey: apiKey, model: model, voice: voice, style: style,
            stream: CloudTTS.streamFromSend(send),
            connectRealtime: { RealtimeConnection.open($0) },
            realtimeTimeout: STTHTTP.flatTimeout,
            onTranscriptMismatch: nil)
    }

    init(
        apiKey: String, model: String, voice: String, style: String?,
        stream: @escaping @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse,
        connectRealtime: @escaping @Sendable (URLRequest) -> RealtimeConnection = { RealtimeConnection.open($0) },
        realtimeTimeout: Duration = STTHTTP.flatTimeout,
        onTranscriptMismatch: (@Sendable (OpenAIRealtimeTranscriptMismatch) -> Void)? = nil
    ) {
        self.apiKey = apiKey
        self.model = model
        self.voice = voice
        self.style = style
        self.stream = stream
        self.connectRealtime = connectRealtime
        self.realtimeTimeout = realtimeTimeout
        self.onTranscriptMismatch = onTranscriptMismatch
        let realtime = Self.isRealtimeModel(model)
        capabilities = TTSCapabilities(
            voices: Self.voices(forModel: model).map(\.id),
            streamingAudioOut: true,
            outputSampleRate: 24_000,
            supportsVoiceInstructions: Self.supportsVoiceInstructions,
            inputCharacterLimit: realtime ? Self.realtimeInputCharacterLimit : Self.inputCharacterLimit,
            defaultVoice: Self.defaultVoice)
    }

    public func isAvailable() async -> Bool { apiKey.isEmpty == false }

    /// Nothing to warm: the first request establishes the connection, and it establishes a fresh
    /// one anyway (see ``STTHTTP/send(_:timeout:module:)``).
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
            throw CloudTTS.missingKey(provider: "OpenAI", adapter: "OpenAISpeechTTSEngine")
        }
        let voice = TTSRequestStream.voice(
            requested: request.voice, configured: voice, providerDefault: Self.defaultVoice)
        if Self.isRealtimeModel(model) {
            let text = try CloudTTS.checkedInput(
                request.text, limit: Self.realtimeInputCharacterLimit, provider: "OpenAI",
                detail: "for the Realtime API")
            let urlRequest = try OpenAIRealtimeSpeech.websocketRequest(apiKey: apiKey, model: model)
            try await OpenAIRealtimeSpeech.synthesize(
                request: urlRequest, voice: voice, style: style, text: text,
                timeout: realtimeTimeout, connect: connectRealtime,
                onTranscriptMismatch: onTranscriptMismatch, yield: yield)
            return
        }
        let text = try CloudTTS.checkedInput(
            request.text, limit: Self.inputCharacterLimit, provider: "OpenAI",
            detail: "for /v1/audio/speech")

        let urlRequest = try Self.speechRequest(
            apiKey: apiKey, model: model, voice: voice, style: style, text: text)
        let response = try await stream(urlRequest, STTHTTP.flatTimeout)
        try await StreamingAudioDecoder.decode(
            response.chunks, fileExtension: "mp3", source: "OpenAI",
            onFirstSound: response.markFirstSound, yield: yield)
    }

    // MARK: - Request composition

    /// The body: `{model, input, voice, instructions?, response_format}`.
    ///
    /// `response_format` is sent explicitly even though `mp3` is the documented default — the
    /// decoder is told which container to expect, and a silent default change would otherwise turn
    /// into an undecodable-audio failure rather than a mismatch anyone can see here.
    ///
    /// Internal so the wire shape is asserted against the request that actually goes out.
    static func speechRequest(
        apiKey: String, model: String, voice: String, style: String?, text: String
    ) throws(EngineFailure) -> URLRequest {
        struct Body: Encodable {
            let model: String
            let input: String
            let voice: String
            /// Optional so `encodeIfPresent` drops the field entirely rather than sending `""`.
            let instructions: String?
            let responseFormat: String

            enum CodingKeys: String, CodingKey {
                case model, input, voice, instructions
                case responseFormat = "response_format"
            }
        }
        let trimmed = style?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return try CloudTTS.jsonPOST(
            url: endpoint, headers: ["Authorization": "Bearer \(apiKey)"],
            body: Body(
                model: model, input: text, voice: voice,
                instructions: trimmed.isEmpty ? nil : trimmed, responseFormat: "mp3"),
            provider: "OpenAI")
    }

    // MARK: - Key verification (M9)

    /// `GET /v1/models` — free key metadata, nothing synthesized and nothing billed.
    public func verifyAPIKey() async -> APIKeyVerdict {
        guard apiKey.isEmpty == false else { return .invalid("no API key is configured for OpenAI") }
        return await APIKeyProbe.metadataGET(
            url: Self.probeURL, headers: ["Authorization": "Bearer \(apiKey)"], provider: "OpenAI",
            module: .tts)
    }
}
