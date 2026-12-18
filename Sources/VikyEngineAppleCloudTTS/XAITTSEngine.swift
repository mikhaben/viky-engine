import Foundation
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// Speech synthesis through xAI's `POST /v1/tts`.
///
/// A cheap per-request value (M1, T5), and the shortest wire shape here: the endpoint serves a
/// single model and takes **no model field at all** — the same divergence ``XAISTTEngine`` has, and
/// the same reason neither can ride a shared descriptor.
///
/// Wire facts verified against docs.x.ai, 2026-08-02.
public struct XAITTSEngine: TTSEngine, APIKeyVerifying {

    public let id = ModuleID(rawValue: "xai-tts")

    public let capabilities: TTSCapabilities

    /// The built-in roster, wire truth. `eve` is the endpoint's own default and says so. Not a
    /// closed set: the endpoint also accepts a cloned-voice id minted in the xAI console, which is
    /// why callers may pass an id outside this built-in list, including a cloned voice from the
    /// account.
    public static let voices: [TTSVoiceOption] = [
        TTSVoiceOption(id: "eve", displayName: "Eve", note: "Default"),
        TTSVoiceOption(id: "ara", displayName: "Ara"),
        TTSVoiceOption(id: "leo", displayName: "Leo"),
        TTSVoiceOption(id: "rex", displayName: "Rex"),
        TTSVoiceOption(id: "sal", displayName: "Sal"),
    ]

    /// The endpoint's documented default voice.
    public static let defaultVoice = "eve"

    /// The documented per-request input ceiling (T8).
    public static let inputCharacterLimit = 15_000

    /// `false` (T9): `/v1/tts` has no instructions parameter. Its models do respond to bracketed
    /// stage directions *inside* the text, which is a text mutation and therefore a product
    /// decision — recorded, not wired.
    public static let supportsVoiceInstructions = false

    static let endpoint = URL(string: "https://api.x.ai/v1/tts")!

    /// Derived from ``endpoint`` so the two cannot drift onto different hosts or API versions:
    /// `…/v1/tts` → `…/v1/api-key`. "Returns information about an API key" — metadata, not billed
    /// inference. Same probe ``XAISTTEngine`` uses; both share the one `xai` account.
    static let probeURL = endpoint.deletingLastPathComponent().appending(path: "api-key")

    private let apiKey: String
    private let voice: String
    private let inFlight = TTSRequestStream.InFlight()
    private let send: @Sendable (URLRequest, Duration) async throws -> Data

    /// - Parameters:
    ///   - apiKey: sent as `Authorization: Bearer`.
    ///   - voice: one of ``voices``, or a cloned voice id from the xAI console. Empty falls back to
    ///     ``defaultVoice``.
    ///
    /// No `model` parameter, because there is no model field on the wire; no `style`, because there
    /// is nothing to put it in.
    public init(apiKey: String, voice: String = defaultVoice) {
        self.init(apiKey: apiKey, voice: voice, send: STTHTTP.sender(for: .tts))
    }

    /// The same adapter with the network swapped out — the suite's seam, as on every other adapter.
    init(
        apiKey: String, voice: String,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data
    ) {
        self.apiKey = apiKey
        self.voice = voice
        self.send = send
        capabilities = TTSCapabilities(
            // Empty: cloned voice ids are legal here and cannot be enumerated. ``voices`` is the
            // built-in roster for a picker; this is the "accepted without a round trip" list, and
            // publishing only the five would invite a consumer to reject a legitimate cloned id.
            voices: Self.voices.map(\.id),
            streamingAudioOut: false,
            // Unverified: xAI documents the MP3 codec but no sample rate, so this is the rate its
            // sibling speech endpoints use, not a receipt. Harmless — with `streamingAudioOut`
            // false, a consumer sizes its graph from the chunk, which carries the decoder's answer.
            outputSampleRate: 24_000,
            supportsVoiceInstructions: Self.supportsVoiceInstructions,
            inputCharacterLimit: Self.inputCharacterLimit,
            defaultVoice: Self.defaultVoice)
    }

    public func isAvailable() async -> Bool { apiKey.isEmpty == false }

    public func prepare() async throws(EngineFailure) {}

    public func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        TTSRequestStream.wholeSynthesis(id: request.id, inFlight: inFlight) { try await run(request) }
    }

    public func cancel(_ id: TTSRequestID) async { inFlight.cancel(id) }

    private func run(_ request: TTSRequest) async throws -> TTSChunk {
        guard apiKey.isEmpty == false else {
            throw CloudTTS.missingKey(provider: "xAI", adapter: "XAITTSEngine")
        }
        let voice = TTSRequestStream.voice(
            requested: request.voice, configured: voice, providerDefault: Self.defaultVoice)
        let text = try CloudTTS.checkedInput(
            request.text, limit: Self.inputCharacterLimit, provider: "xAI", detail: "for /v1/tts")

        let urlRequest = try Self.speechRequest(apiKey: apiKey, voice: voice, text: text)
        let data = try await send(urlRequest, STTHTTP.flatTimeout)
        let decoded = try await AudioBytesDecoder.decode(data, fileExtension: "mp3", source: "xAI")
        return TTSChunk(samples: decoded.samples, sampleRate: decoded.sampleRate)
    }

    // MARK: - Request composition

    /// The body: `{text, voice_id, language, output_format:{codec}}`.
    ///
    /// `language: "auto"` is required by the endpoint and there is no language to pass — this
    /// adapter takes no language hint, so detection is both the honest and the only answer.
    ///
    /// Internal so the wire shape is asserted against the request that actually goes out.
    static func speechRequest(
        apiKey: String, voice: String, text: String
    ) throws(EngineFailure) -> URLRequest {
        struct OutputFormat: Encodable { let codec: String }
        struct Body: Encodable {
            let text: String
            let voiceID: String
            let language: String
            let outputFormat: OutputFormat

            enum CodingKeys: String, CodingKey {
                case text, language
                case voiceID = "voice_id"
                case outputFormat = "output_format"
            }
        }
        return try CloudTTS.jsonPOST(
            url: endpoint, headers: ["Authorization": "Bearer \(apiKey)"],
            body: Body(
                text: text, voiceID: voice, language: "auto", outputFormat: OutputFormat(codec: "mp3")),
            provider: "xAI")
    }

    // MARK: - Key verification (M9)

    public func verifyAPIKey() async -> APIKeyVerdict {
        guard apiKey.isEmpty == false else { return .invalid("no API key is configured for xAI") }
        return await APIKeyProbe.metadataGET(
            url: Self.probeURL, headers: ["Authorization": "Bearer \(apiKey)"], provider: "xAI",
            module: .tts)
    }
}
