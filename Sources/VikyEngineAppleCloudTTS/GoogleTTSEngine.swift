import Foundation
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// Speech synthesis through Gemini's Interactions API
/// (`POST https://generativelanguage.googleapis.com/v1beta/interactions`).
///
/// A cheap per-request value (M1, T5). Two things make this the odd one out: style has no
/// top-level parameter, and the response is a JSON envelope with base64 audio rather than the audio
/// itself. Where the style goes depends on the model: the ``legacyInlineStyleModels`` read it from
/// a director's note inside the spoken text, while every other model reads its input as a verbatim
/// transcript and takes the style as a `speech_metadata` annotation on a structured input item.
///
/// Wire facts verified against ai.google.dev/api/interactions-api and
/// ai.google.dev/gemini-api/docs/speech-generation, 2026-08-02; the structured input for Gemini 3.8
/// against the speech-generation guide, 2026-09-23.
public struct GoogleTTSEngine: TTSEngine, APIKeyVerifying {

    public let id = ModuleID(rawValue: "google-tts")

    public let capabilities: TTSCapabilities

    /// The 30 prebuilt voices every Gemini TTS model accepts, in the guide's order, each with the
    /// guide's one-word descriptor as its note.
    ///
    /// Transcribed from ai.google.dev/gemini-api/docs/speech-generation, 2026-09-23. Gemini 3.8 also
    /// takes library and designed voice ids beyond these — ``fetchVoices()`` lists the account's.
    public static let voices: [TTSVoiceOption] = [
        ("Zephyr", "Bright"), ("Puck", "Upbeat"), ("Charon", "Informative"), ("Kore", "Firm"),
        ("Fenrir", "Excitable"), ("Leda", "Youthful"), ("Orus", "Firm"), ("Aoede", "Breezy"),
        ("Callirrhoe", "Easy-going"), ("Autonoe", "Bright"), ("Enceladus", "Breathy"),
        ("Iapetus", "Clear"), ("Umbriel", "Easy-going"), ("Algieba", "Smooth"), ("Despina", "Smooth"),
        ("Erinome", "Clear"), ("Algenib", "Gravelly"), ("Rasalgethi", "Informative"),
        ("Laomedeia", "Upbeat"), ("Achernar", "Soft"), ("Alnilam", "Firm"), ("Schedar", "Even"),
        ("Gacrux", "Mature"), ("Pulcherrima", "Forward"), ("Achird", "Friendly"),
        ("Zubenelgenubi", "Casual"), ("Vindemiatrix", "Gentle"), ("Sadachbia", "Lively"),
        ("Sadaltager", "Knowledgeable"), ("Sulafat", "Warm"),
    ].map { TTSVoiceOption(id: $0.0, displayName: $0.0, note: $0.1) }

    /// Matched to the documented context window — "A TTS session has a context window limit of 32k
    /// tokens" — by capping *characters* at the token number.
    ///
    /// A token is several characters of Latin text, so for English this is roughly a quarter of the
    /// real ceiling; for scripts that tokenize closer to one-per-character it approaches 1:1. Set at
    /// the token number itself rather than at a 4× multiple of it so the cap holds in the worst case
    /// instead of only the average one. 32 000 characters is ~35 minutes of speech: reachable in
    /// principle, and named in the failure when it is.
    public static let inputCharacterLimit = 32_000

    /// True without an `instructions` parameter (T9): the legacy models read delivery cues out of
    /// the text itself through ``styledInput(style:text:)``, and the rest take them as a
    /// `speech_metadata` annotation — see ``speechRequest(apiKey:model:voice:text:style:)``.
    public static let supportsVoiceInstructions = true

    /// The default when a response carries no rate metadata — "the audio is generated at 24kHz".
    static let defaultSampleRate = 24_000

    static let endpoint = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!

    /// The Voices API collection: list, create, and — with an id appended — delete.
    static let voicesURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/voices")!

    /// Pages of 1000 — the documented maximum ("The maximum value is 1000") — and at most this many
    /// of them. The library is documented in the hundreds, so ten pages is 10 000 voices and only a
    /// cursor that never ends reaches it. Hitting it is a named failure, never a silent truncation.
    static let voicePageSize = 1000
    static let voicePageLimit = 10

    /// The preview models that take style as a director's note inside the spoken text.
    ///
    /// A closed list rather than a prefix match on the newer ids: sent to a model that reads its
    /// input verbatim, the note is spoken aloud with no error, while a structured request a model
    /// does not accept fails loudly with a 4xx. Every id outside this set gets structured input.
    static let legacyInlineStyleModels: Set<String> = [
        "gemini-2.5-flash-preview-tts", "gemini-2.5-pro-preview-tts", "gemini-3.1-flash-tts-preview",
    ]

    private let apiKey: String
    private let model: String
    private let voice: String
    private let style: String?
    private let inFlight = TTSRequestStream.InFlight()
    private let send: @Sendable (URLRequest, Duration) async throws -> Data
    private let stream: @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse

    /// - Parameters:
    ///   - apiKey: sent as `x-goog-api-key`.
    ///   - model: `gemini-2.5-flash-preview-tts` and friends.
    ///   - voice: one of the 30 ``voices``, or on Gemini 3.8 a voice id from ``fetchVoices()``.
    ///     No provider default.
    ///   - style: a director's note in the spoken text for the ``legacyInlineStyleModels``, a
    ///     `speech_metadata` annotation for every other model.
    public init(apiKey: String, model: String, voice: String = "", style: String? = nil) {
        self.init(
            apiKey: apiKey, model: model, voice: voice, style: style, send: STTHTTP.sender(for: .tts),
            stream: STTHTTP.streamSender(for: .tts))
    }

    init(
        apiKey: String, model: String, voice: String, style: String?,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data
    ) {
        self.init(
            apiKey: apiKey, model: model, voice: voice, style: style, send: send,
            stream: CloudTTS.streamFromSend(send))
    }

    init(
        apiKey: String, model: String, voice: String, style: String?,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data,
        stream: @escaping @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse
    ) {
        self.apiKey = apiKey
        self.model = model
        self.voice = voice
        self.style = style
        self.send = send
        self.stream = stream
        capabilities = TTSCapabilities(
            voices: Self.voices.map(\.id), streamingAudioOut: true,
            outputSampleRate: Double(Self.defaultSampleRate),
            supportsVoiceInstructions: Self.supportsVoiceInstructions,
            inputCharacterLimit: Self.inputCharacterLimit,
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
            throw CloudTTS.missingKey(provider: "Google", adapter: "GoogleTTSEngine")
        }
        let voice = TTSRequestStream.voice(requested: request.voice, configured: voice, providerDefault: nil)
        guard voice.isEmpty == false else {
            throw CloudTTS.noVoice(
                provider: "Google",
                detail: "Gemini's speech config requires one of its 30 prebuilt voice names and "
                    + "documents no default. Pass one as TTSRequest.voice or at construction.")
        }
        _ = try CloudTTS.checkedInput(
            Self.styledInput(style: style, text: request.text), limit: Self.inputCharacterLimit,
            provider: "Google", detail: "for the Interactions API's 32k-token context")

        let urlRequest = try Self.speechRequest(
            apiKey: apiKey, model: model, voice: voice, text: request.text, style: style)
        let response = try await stream(urlRequest, STTHTTP.flatTimeout)
        try await GoogleSSEAudioDecoder.decode(
            response.chunks,
            contentType: response.contentType,
            onFirstSound: response.markFirstSound,
            decodeJSONFallback: { data in try await Self.decodeAudio(data) },
            yield: yield)
    }

    // MARK: - Request composition

    /// The ``legacyInlineStyleModels`` read style out of the spoken text — there is no separate
    /// parameter the way OpenAI has one. A *labeled* director's note ahead of the transcript mirrors
    /// the speech generation guide's own steering pattern ("Say cheerfully: Have a wonderful day!")
    /// while telling the model not to read the note aloud, which an unlabeled prefix risks. For
    /// every other model it is never sent; it only bounds the request against the input cap.
    ///
    /// Ported verbatim from viky-voice, wording included: it is the version with shipped hours
    /// behind it, and a reworded prompt is a behavior change wearing a refactor's clothes.
    static func styledInput(style: String?, text: String) -> String {
        let trimmed = style?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard trimmed.isEmpty == false else { return text }
        return "Say in the following style, without reading this instruction aloud — \(trimmed): \(text)"
    }

    /// The body: `{model, input, response_format:{type:"audio"}, generation_config:{speech_config:[…]}}`.
    ///
    /// `input` takes one of two shapes. For the ``legacyInlineStyleModels`` it is the string
    /// ``styledInput(style:text:)``. For every other model it is the documented structured form,
    /// `[{type:"user_input", content:[{type:"text", text, annotations:[{type:"speech_metadata",
    /// style}]}]}]`, with the transcript untouched and `annotations` left out entirely when the
    /// trimmed style is empty.
    ///
    /// Internal so the wire shape is asserted against the request that actually goes out.
    static func speechRequest(
        apiKey: String, model: String, voice: String, text: String, style: String?
    ) throws(EngineFailure) -> URLRequest {
        struct SpeechConfigEntry: Encodable { let voice: String }
        struct ResponseFormat: Encodable { let type: String }
        struct GenerationConfig: Encodable {
            let speechConfig: [SpeechConfigEntry]
            enum CodingKeys: String, CodingKey { case speechConfig = "speech_config" }
        }
        struct Annotation: Encodable {
            let type = "speech_metadata"
            let style: String
        }
        struct TextItem: Encodable {
            let type = "text"
            let text: String
            let annotations: [Annotation]?
        }
        struct UserInput: Encodable {
            let type = "user_input"
            let content: [TextItem]
        }
        enum Input: Encodable {
            case styledText(String)
            case structured([UserInput])

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .styledText(let text): try container.encode(text)
                case .structured(let items): try container.encode(items)
                }
            }
        }
        struct Body: Encodable {
            let model: String
            let input: Input
            let stream = true
            let responseFormat: ResponseFormat
            let generationConfig: GenerationConfig

            enum CodingKeys: String, CodingKey {
                case model, input, stream
                case responseFormat = "response_format"
                case generationConfig = "generation_config"
            }
        }
        let input: Input
        if legacyInlineStyleModels.contains(model) {
            input = .styledText(styledInput(style: style, text: text))
        } else {
            let trimmed = style?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            input = .structured([
                UserInput(content: [
                    TextItem(text: text, annotations: trimmed.isEmpty ? nil : [Annotation(style: trimmed)])
                ])
            ])
        }
        return try CloudTTS.jsonPOST(
            url: endpoint, headers: ["x-goog-api-key": apiKey],
            body: Body(
                model: model, input: input, responseFormat: ResponseFormat(type: "audio"),
                generationConfig: GenerationConfig(speechConfig: [SpeechConfigEntry(voice: voice)])),
            provider: "Google")
    }

    // MARK: - Response decoding

    struct AudioBlock: Decodable {
        let type: String?
        let data: String?
        let mimeType: String?
        let sampleRate: Int?
        let channels: Int?

        enum CodingKeys: String, CodingKey {
            case type, data, channels
            case mimeType = "mime_type"
            case sampleRate = "sample_rate"
        }
    }

    struct ResponseBody: Decodable {
        struct Step: Decodable { let content: [AudioBlock]? }
        let steps: [Step]?
        let outputAudio: AudioBlock?

        enum CodingKeys: String, CodingKey {
            case steps
            case outputAudio = "output_audio"
        }
    }

    /// Pulls the generated audio out of the Interactions envelope and decodes it to samples.
    ///
    /// The scan is the shipped one and stays that way: generated audio lives in `steps[].content[]`
    /// as `{type:"audio", data:<base64>, mime_type, sample_rate}`, the *last* audio block of the
    /// newest step is the answer, and the top-level `output_audio` is an SDK convenience the raw
    /// HTTP response may omit — so it is a fallback, never the first place to look.
    ///
    /// Two paths out. A self-describing container (mp3/wav/…) goes through the shared decoder. Raw
    /// linear PCM — `audio/l16`, `…pcm`, or no mime at all — is 16-bit little-endian samples with
    /// no header, converted directly. The app wrapped those bytes in a WAV header because its
    /// consumer was `AVAudioPlayer` and needed a container; this engine's output *is* samples, so
    /// the wrap would be a file spill to undo work already done — and, more to the point, its
    /// hand-rolled header was mono-only, which is exactly the `channels` field T8 asks to honor.
    static func decodeAudio(_ data: Data) async throws -> TTSChunk {
        let body = try STTHTTP.decode(
            ResponseBody.self, from: data, module: .tts, source: "Google",
            expected: "an Interactions response (no decodable \"steps\" or \"output_audio\")")

        let block =
            body.steps?.reversed()
            .lazy
            .compactMap { step in step.content?.last { $0.type == "audio" && $0.data != nil } }
            .first ?? body.outputAudio
        guard let block, let base64 = block.data else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-no-audio",
                message: "Google answered 2xx but the response carried no audio block "
                    + "(no steps[].content[] of type \"audio\", and no output_audio)",
                underlying: STTHTTP.snippet(data))
        }
        // Distinct from "no block": the envelope had one and its payload was unreadable, which
        // sends a debugger somewhere completely different.
        guard let bytes = Data(base64Encoded: base64), bytes.isEmpty == false else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-empty-audio",
                message: "Google's audio block carried \(base64.isEmpty ? "an empty" : "an undecodable")"
                    + " base64 payload",
                underlying: STTHTTP.snippet(data))
        }

        let mime = block.mimeType?.lowercased() ?? ""
        let isRawPCM = mime.isEmpty || mime.contains("l16") || mime.contains("pcm")
        guard isRawPCM else {
            let decoded = try await AudioBytesDecoder.decode(
                bytes, fileExtension: containerExtension(forMIME: mime), source: "Google")
            return TTSChunk(samples: decoded.samples, sampleRate: decoded.sampleRate)
        }
        let channels = block.channels ?? 1
        guard Self.supportedChannelRange.contains(channels) else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-unsupported-buffer",
                message: "Google's audio block declares channels=\(channels); this decoder reads "
                    + "\(Self.supportedChannelRange.lowerBound)–\(Self.supportedChannelRange.upperBound)")
        }
        let frameBytes = channels * 2
        let completeBytes = bytes.count - bytes.count % frameBytes
        let samples = try WAVCodec.floatSamples(
            fromPCM16LE: Data(bytes.prefix(completeBytes)),
            module: .tts,
            channels: channels)
        guard samples.isEmpty == false else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-empty-audio",
                message: "Google's audio block carried \(bytes.count) bytes, which is less than one "
                    + "frame of \(block.channels ?? 1)-channel 16-bit PCM")
        }
        // The headerless branch is the one place a rate reaches a consumer straight out of the
        // provider's JSON, with no container to have been rejected for it — the sibling check to
        // `channels` above, and to the one ``AudioBytesDecoder`` makes on the container path. Only a
        // lower bound, because there is no upper one worth inventing: a rate that is zero or
        // negative is not a rate, while a merely implausible one is still the endpoint's answer.
        let mimeRate = Self.sampleRate(in: mime)
        let rate = block.sampleRate ?? mimeRate ?? defaultSampleRate
        guard rate > 0 else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-unsupported-buffer",
                message: "Google's audio block declares sample_rate=\(rate), which is not a rate its "
                    + "audio can be played or measured at")
        }
        return TTSChunk(samples: samples, sampleRate: Double(rate))
    }

    private static func sampleRate(in mime: String) -> Int? {
        for component in mime.split(separator: ";") {
            let parts = component.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2,
                parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "rate"
            else { continue }
            return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    /// The channel counts this decoder will act on.
    ///
    /// Bounded because the value is the provider's, arriving as an unvalidated `Int`: `channels`
    /// multiplies into a frame stride, and `Int.max * 2` is an arithmetic overflow — a trap, which
    /// in a consumer's process is a crash. Eight is generous for speech (nothing here has ever
    /// answered anything but mono) and the refusal names the number it got.
    static let supportedChannelRange = 1...8

    /// The file extension to hint the decoder with, for the containers this endpoint can answer in.
    /// Unknown types fall through to `wav`, which only steers `AVAudioFile`'s sniffing — content
    /// still decides.
    static func containerExtension(forMIME mime: String) -> String {
        if mime.contains("mpeg") || mime.contains("mp3") { return "mp3" }
        if mime.contains("aac") || mime.contains("mp4") { return "m4a" }
        if mime.contains("ogg") || mime.contains("opus") { return "ogg" }
        if mime.contains("flac") { return "flac" }
        return "wav"
    }

    // MARK: - Account voices (Voices API)

    /// Every voice the account can use, paged through `GET /v1beta/voices` with no filters: Google's
    /// library voices (`type: "prebuilt"`) alongside the project's designed ones.
    ///
    /// Follows `next_page_token` until it is absent or empty. A page without a `voices` array is a
    /// page of zero voices; an entry without an `id` is skipped, since there is nothing to put in
    /// `speech_config`. Wire facts from ai.google.dev/api/voices, 2026-09-23.
    public func fetchVoices() async throws -> [GoogleVoice] {
        guard apiKey.isEmpty == false else {
            throw CloudTTS.missingKey(provider: "Google", adapter: "GoogleTTSEngine")
        }

        var voices: [GoogleVoice] = []
        var pageToken: String?
        var pages = 0
        repeat {
            guard pages < Self.voicePageLimit else {
                throw EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-voice-list-too-long",
                    message: "Google is still reporting more voices after \(Self.voicePageLimit) pages "
                        + "of \(Self.voicePageSize) (\(voices.count) collected); the roster was not "
                        + "truncated silently — stopping instead.")
            }
            pages += 1

            let request = try Self.voicesRequest(apiKey: apiKey, pageToken: pageToken)
            let data = try await send(request, STTHTTP.flatTimeout)
            let body = try STTHTTP.decode(
                VoicesPage.self, from: data, module: .tts, source: "Google",
                expected: "a voice list")

            voices += (body.voices ?? []).compactMap(\.voice)
            pageToken = body.nextPageToken?.isEmpty == false ? body.nextPageToken : nil
        } while pageToken != nil

        return voices
    }

    /// Designs a voice from a text description with this engine's model and stores it in the
    /// project (`store: true`), where it persists and comes back from ``fetchVoices()``.
    ///
    /// `POST /v1beta/voices` with `{store, voice:{model, type:"prompted", display_name,
    /// prompted:{input}}}`. `gender` and `language_code` are left out: the reference marks only the
    /// prompt as required. The response's `sample_audio` is not read.
    public func designVoice(displayName: String, description: String) async throws -> GoogleVoice {
        guard apiKey.isEmpty == false else {
            throw CloudTTS.missingKey(provider: "Google", adapter: "GoogleTTSEngine")
        }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = description.trimmingCharacters(in: .whitespacesAndNewlines)
        for (field, value) in [("name", name), ("description", prompt)] where value.isEmpty {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-bad-request",
                message: "a Google voice design needs a \(field); it was empty")
        }

        let request = try Self.designRequest(apiKey: apiKey, model: model, displayName: name, description: prompt)
        let data = try await send(request, STTHTTP.flatTimeout)
        let created = try STTHTTP.decode(
            VoiceEntry.self, from: data, module: .tts, source: "Google",
            expected: "a created voice")
        guard let voice = created.voice else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "bad-response",
                message: "Google answered 2xx to the voice design but the created voice carried no id",
                underlying: STTHTTP.snippet(data))
        }
        return voice
    }

    /// Deletes a stored voice: `DELETE /v1beta/voices/{id}`.
    public func deleteVoice(id: String) async throws {
        guard apiKey.isEmpty == false else {
            throw CloudTTS.missingKey(provider: "Google", adapter: "GoogleTTSEngine")
        }
        _ = try await send(Self.deleteRequest(apiKey: apiKey, id: id), STTHTTP.flatTimeout)
    }

    /// One page of the voice listing. Internal so the paging query is asserted directly.
    ///
    /// The token is encoded by hand because `URLQueryItem` leaves `+` raw, which a server may read
    /// as a space.
    static func voicesRequest(apiKey: String, pageToken: String?) throws(EngineFailure) -> URLRequest {
        var components = URLComponents(url: voicesURL, resolvingAgainstBaseURL: false)
        var query = [URLQueryItem(name: "page_size", value: "\(voicePageSize)")]
        if let pageToken {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.remove(charactersIn: "+&=#")
            query.append(
                URLQueryItem(name: "page_token", value: pageToken.addingPercentEncoding(withAllowedCharacters: allowed))
            )
        }
        components?.percentEncodedQueryItems = query
        guard let url = components?.url else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-voice-list-failed",
                message: "the Google voice-list URL could not be composed")
        }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    /// Internal so the create body is asserted against the request that actually goes out.
    static func designRequest(
        apiKey: String, model: String, displayName: String, description: String
    ) throws(EngineFailure) -> URLRequest {
        struct Prompted: Encodable { let input: String }
        struct Voice: Encodable {
            let model: String
            let type = "prompted"
            let displayName: String
            let prompted: Prompted

            enum CodingKeys: String, CodingKey {
                case model, type, prompted
                case displayName = "display_name"
            }
        }
        struct Body: Encodable {
            let store = true
            let voice: Voice
        }
        return try CloudTTS.jsonPOST(
            url: voicesURL, headers: ["x-goog-api-key": apiKey],
            body: Body(
                voice: Voice(model: model, displayName: displayName, prompted: Prompted(input: description))),
            provider: "Google")
    }

    /// The id rides the path as one segment: `appending(component:)` percent-encodes `/`, `?` and
    /// `#`, so an id cannot retarget the request.
    static func deleteRequest(apiKey: String, id: String) -> URLRequest {
        var request = URLRequest(url: voicesURL.appending(component: id))
        request.httpMethod = "DELETE"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    /// One Voice resource as the API spells it, snake_case throughout.
    struct VoiceEntry: Decodable {
        let id: String?
        let displayName: String?
        let type: String?
        let languageCode: String?
        let gender: String?
        let accent: String?
        let description: String?
        let model: String?

        enum CodingKeys: String, CodingKey {
            case id, type, gender, accent, description, model
            case displayName = "display_name"
            case languageCode = "language_code"
        }

        /// Nil without an id; the display name falls back to the id when absent or empty.
        var voice: GoogleVoice? {
            guard let id, id.isEmpty == false else { return nil }
            let name = displayName ?? ""
            return GoogleVoice(
                id: id, displayName: name.isEmpty ? id : name, type: type,
                languageCode: languageCode, gender: gender, accent: accent, description: description,
                model: model)
        }
    }

    struct VoicesPage: Decodable {
        let voices: [VoiceEntry]?
        let nextPageToken: String?

        enum CodingKeys: String, CodingKey {
            case voices
            case nextPageToken = "next_page_token"
        }
    }

    // MARK: - Key verification (M9)

    /// The first Google probe in this package, and it cannot borrow either existing shape.
    ///
    /// A metadata `GET /v1beta/models` would answer about the *models* endpoint, not about the one
    /// synthesis uses — and Gemini keys are routinely restricted per-API, so a key that lists models
    /// and cannot run an interaction is a real configuration, not a hypothetical. So the probe hits
    /// the Interactions endpoint itself with `{}`: a body with no model, no input and no voice,
    /// which the endpoint must reject during validation, before anything is generated or billed.
    ///
    /// What it cannot borrow from ``APIKeyProbe/junkAudioVerdict(status:body:provider:endpoint:)`` is
    /// that probe's central assumption — "a 400 means the body was rejected, so the caller was
    /// accepted". **Gemini answers a bad key with 400 as well**: `status: "INVALID_ARGUMENT"`,
    /// `details[].reason: "API_KEY_INVALID"`, message "API key not valid. Please pass a valid API
    /// key." Reading 400 as success would therefore call *every* invalid key valid — the worst
    /// possible direction for a key check to be wrong in, because the user then goes looking
    /// everywhere except at the key.
    ///
    /// So the success set is 400-*minus-the-key-complaint*, decided on the body:
    ///
    /// | status | verdict | why |
    /// |--------|---------|-----|
    /// | 2xx | valid | the endpoint accepted even `{}`; the key is certainly fine |
    /// | 400 naming `API_KEY_INVALID`/"api key not valid" | **invalid** | the key, not the body |
    /// | 400 otherwise | valid | it validated the body, which it only does after the caller |
    /// | 401, 403 | invalid | unauthenticated, or this key may not use this endpoint |
    /// | 404 | unreachable | the endpoint moved; says nothing about the key |
    /// | anything else | unreachable | no opinion |
    ///
    /// Matching on the body's text is the fragile part, and it is fragile in the safe direction: if
    /// Google reworded the message, an invalid key would come back `valid` here and fail loudly at
    /// the first synthesis, rather than a valid key being rejected during onboarding. The reason
    /// code is matched first for exactly that reason — it is the stable half.
    public func verifyAPIKey() async -> APIKeyVerdict {
        guard apiKey.isEmpty == false else { return .invalid("no API key is configured for Google") }
        return await APIKeyProbe.invalidBodyPOST(
            endpoint: Self.endpoint, headers: ["x-goog-api-key": apiKey], body: Data("{}".utf8),
            provider: "Google", module: .tts
        ) { status, body, provider in
            Self.keyVerdict(status: status, body: body, provider: provider)
        }
    }

    /// Status + body → verdict, pure and table-tested. See ``verifyAPIKey()`` for the reasoning.
    static func keyVerdict(status: Int, body: Data, provider: String = "Google") -> APIKeyVerdict {
        let message = APIKeyProbe.message(status: status, body: body, provider: provider)
        switch status {
        case 200..<300:
            return .valid
        case 400:
            return namesAnInvalidKey(body) ? .invalid(message) : .valid
        case 401, 403:
            return .invalid(message)
        case 404:
            return .unreachable(
                "nothing is listening at \(Redaction.url(endpoint.absoluteString)) (HTTP 404) — the "
                    + "Interactions endpoint moved, which says nothing about the key.")
        default:
            return .unreachable(message)
        }
    }

    /// Whether a 400 body is complaining about the *key* rather than about the request.
    ///
    /// The machine-readable `reason` first; the message text only as a fallback, since it is the
    /// half Google can reword without notice.
    static func namesAnInvalidKey(_ body: Data) -> Bool {
        let text = String(decoding: body, as: UTF8.self).lowercased()
        return text.contains("api_key_invalid") || text.contains("api key not valid")
    }
}

/// One voice from the Gemini Voices API, as ``GoogleTTSEngine/fetchVoices()`` and
/// ``GoogleTTSEngine/designVoice(displayName:description:)`` return it.
public struct GoogleVoice: Sendable, Equatable, Identifiable {
    /// The string `speech_config.voice` takes.
    public let id: String
    /// `display_name`, or the id when the API sent none.
    public let displayName: String
    /// `"prebuilt"`, `"prompted"` or `"replicated"`.
    public let type: String?
    /// The primary BCP-47 tag, e.g. `"en-US"`.
    public let languageCode: String?
    public let gender: String?
    public let accent: String?
    public let description: String?
    /// The model a designed or replicated voice was made with.
    public let model: String?

    public init(
        id: String, displayName: String, type: String?, languageCode: String?,
        gender: String?, accent: String?, description: String?, model: String?
    ) {
        self.id = id
        self.displayName = displayName
        self.type = type
        self.languageCode = languageCode
        self.gender = gender
        self.accent = accent
        self.description = description
        self.model = model
    }
}
