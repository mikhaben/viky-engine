import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Cloud transcription through ElevenLabs Scribe (`POST /v1/speech-to-text`).
///
/// A cheap per-take value (M1) like every other cloud adapter here, but deliberately *not* an
/// ``STTWireDescriptor`` case. That descriptor exists because five OpenAI-compatible endpoints share
/// one implementation and differ only in data; Scribe shares none of it — different auth header,
/// different field names (`model_id`, `language_code`), keyterms under stricter hygiene than any
/// descriptor field expresses, and a body that is not a container at all. Teaching the descriptor
/// four more fields that exactly one endpoint would use is how a data table turns into a union of
/// three shapes. What a consumer actually needs from a descriptor — the language authority and the
/// upload ceiling — is published here as static constants instead (L3, M5).
///
/// Wire facts verified against elevenlabs.io/docs/api-reference/speech-to-text/convert, 2026-08-02.
public struct ElevenLabsSTTEngine: STTEngine, APIKeyVerifying {

    public let id = ModuleID(rawValue: "elevenlabs")

    /// Batch. `languages: nil` is accurate — Scribe takes "an ISO-639-1 or ISO-639-3
    /// `language_code`", i.e. anything, and detects when none is given.
    public let capabilities = STTCapabilities(
        streaming: false, languages: STTLanguageSupport.elevenLabs.capabilityList,
        wantsSampleRate: SampleClock.sampleRate)

    /// The language authority for this engine (L3).
    public static let languageSupport = STTLanguageSupport.elevenLabs

    public static let model = "scribe_v2"

    /// "The file size must be less than 5.0GB."
    ///
    /// Unreachable at dictation sizes — a 5 GB raw 16 kHz PCM take is about 46 hours — and named
    /// anyway, because a ceiling that exists but is not written down is a ceiling the next person
    /// has to rediscover from a 413.
    public static let uploadByteCeiling = 5 * 1024 * 1024 * 1024

    /// `POST https://api.elevenlabs.io/v1/speech-to-text`.
    ///
    /// Force-unwrapped, and the one place in this package that is: a compile-time literal either
    /// parses or the build is broken. The alternative is an `URL?` that every call site unwraps for
    /// a `nil` that cannot happen.
    static let endpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!

    private let apiKey: String
    private let model: String
    private let hints: STTHintStore
    private let send: @Sendable (URLRequest, Duration) async throws -> Data
    private let retryWait: @Sendable (Duration) async throws -> Void

    /// - Parameters:
    ///   - apiKey: sent as `xi-api-key` — ElevenLabs does not use Bearer auth.
    ///   - hints: **this take's** hint store, read at transcribe-time.
    public init(apiKey: String, hints: STTHintStore = STTHintStore()) {
        self.init(apiKey: apiKey, model: Self.model, hints: hints)
    }

    public init(apiKey: String, model: String, hints: STTHintStore = STTHintStore()) {
        self.init(apiKey: apiKey, model: model, hints: hints, send: STTHTTP.sender(for: .stt))
    }

    /// The same adapter with the network swapped out — the suite's seam, as on every other adapter.
    init(
        apiKey: String, model: String = Self.model, hints: STTHintStore,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data,
        retryWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.apiKey = apiKey
        self.model = model
        self.hints = hints
        self.send = send
        self.retryWait = retryWait
    }

    public func isAvailable() async -> Bool { apiKey.isEmpty == false }

    public func prepare() async throws(EngineFailure) {}

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let hints = hints.hints
        return STTSingleShot.stream { try await self.run(audio, hints: hints) }
    }

    private func run(_ audio: STTAudioSource, hints: STTHints) async throws -> STTResult {
        let batch = try STTSingleShot.batchSamples(from: audio, engine: "ElevenLabsSTTEngine")
        let samples = batch.samples
        let sampleRate = batch.sampleRate
        guard apiKey.isEmpty == false else {
            throw STTSingleShot.missingKey(
                provider: "ElevenLabs", adapter: "ElevenLabsSTTEngine")
        }
        try STTSingleShot.checkSampleRate(
            sampleRate, required: Self.pcmSampleRate, engine: "ElevenLabs",
            lead: "is sent raw", format: "PCM")
        return try await STTSegmentedRun.run(
            samples: samples, sampleRate: sampleRate, segmentSeconds: Self.segmentSeconds, sleep: retryWait
        ) { part in
            try await transcribeRequest(part, sampleRate: sampleRate, hints: hints)
        }
    }

    /// The longest part a take is sent in, in seconds. Scribe documents 10 hours per request and
    /// splits long input server-side itself, so ``STTSegmentation/longestSegmentSeconds`` halves
    /// the request count against the default without nearing a limit; a 1,200 s raw PCM part is
    /// 38.4 MB against a 5 GB ceiling.
    static let segmentSeconds = STTSegmentation.longestSegmentSeconds

    /// One request: the whole take, or one part of it.
    private func transcribeRequest(
        _ samples: [Float], sampleRate: Double, hints: STTHints
    ) async throws -> STTResult {
        // The win worth naming: every other cloud adapter here spends an AAC encode pass on the way
        // out and the provider spends a decode on the way in. Scribe advertises raw 16 kHz mono
        // little-endian PCM as an input format, which is exactly the engine's interchange format, so
        // this take goes up as the samples themselves — no container, no codec, no server-side
        // decode. The cost is bytes: ~8× an AAC upload, paid on the uplink.
        let payload = try STTUpload.pcm16(
            samples: samples, sampleRate: sampleRate, byteCeiling: Self.uploadByteCeiling,
            provider: "ElevenLabs")
        let request = Self.uploadRequest(apiKey: apiKey, model: model, hints: hints, payload: payload)

        let data = try await send(request, STTHTTP.timeout(forUploadBytes: payload.data.count))
        let body = try STTHTTP.decode(
            TranscriptionBody.self, from: data, module: .stt, source: "ElevenLabs",
            expected: #"a transcription (no "text" field)"#)
        // Scribe reports the language it decided on as an ISO code in `language_code`, so this is a
        // detection the endpoint actually made rather than the hint echoed back (O11).
        return STTResult(
            text: body.text.trimmingCharacters(in: .whitespacesAndNewlines), state: .final,
            language: body.languageCode)
    }

    /// The rate `file_format=pcm_s16le_16` requires: "the input audio must be 16-bit PCM at a 16kHz
    /// sample rate, single channel (mono), and little-endian byte order".
    private static let pcmSampleRate: Double = 16_000

    private struct TranscriptionBody: Decodable {
        let text: String
        /// Scribe's detected (or confirmed) language, always present on a successful response.
        let languageCode: String?

        enum CodingKeys: String, CodingKey {
            case text
            case languageCode = "language_code"
        }
    }

    // MARK: - Request composition

    /// Builds the multipart upload. Internal so the wire shape is asserted against the request that
    /// actually goes out.
    static func uploadRequest(
        apiKey: String, model: String = Self.model, hints: STTHints, payload: STTUpload.Payload
    ) -> URLRequest {
        Multipart.uploadRequest(
            url: endpoint, headers: ["xi-api-key": apiKey], fields: fields(model: model, hints: hints),
            fileField: "file", filename: payload.filename, mimeType: payload.mimeType, fileData: payload.data)
    }

    /// The form fields, in wire order: model, language, input format, then one part per keyterm.
    ///
    /// No free-text prompt anywhere — Scribe has no prompt parameter, so `hints.context` has nowhere
    /// to go on this provider and the composer is not called at all. Vocabulary rides `keyterms`
    /// under the shared hygiene (≤50 characters, ≤5 words, no `<>{}[]\`, case-insensitive dedupe),
    /// capped at 100.
    ///
    /// The cap is **billing, not API**: the endpoint accepts 1 000, but "when more than 100 keyterms
    /// are provided, a minimum billable duration of 20 seconds applies per request", and keyterms
    /// carry a surcharge on top. A 4-second dictation billed as 20 is a bad trade for the 101st
    /// term, so the list stops where the invoice changes shape.
    static func fields(model: String = Self.model, hints: STTHints) -> [(name: String, value: String)] {
        var fields = [(name: "model_id", value: model)]
        if let language = languageSupport.resolve(hints.language) {
            fields.append((name: "language_code", value: language))
        }
        fields.append((name: "file_format", value: "pcm_s16le_16"))
        for term in acceptedKeyterms(hints.terms) {
            fields.append((name: "keyterms", value: term))
        }
        return fields
    }

    /// Exactly the keyterms ``fields(hints:)`` will put on the wire, given `terms`.
    ///
    /// Public because the hygiene is not reproducible from outside and the drop is otherwise
    /// invisible: a consumer that judges a transcript against "the terms the model was shown" — or
    /// logs how many of the user's terms were dropped — has to be shown the same list, and one that
    /// re-derives the rules owns a second copy that drifts. `fields(hints:)` calls this, so what it
    /// answers and what goes out cannot disagree.
    ///
    /// Order-preserving, and the reductions are the ones documented on
    /// ``STTPromptComposer/keyterms(_:limit:)``: trimmed, non-empty, case-insensitively deduped
    /// keeping the first casing, then ≤ 50 characters, ≤ 5 words, no `<>{}[]\`, capped at 100.
    public static func acceptedKeyterms(_ terms: [String]) -> [String] {
        STTPromptComposer.keyterms(terms)
    }

    // MARK: - Key verification (M9)

    /// `GET /v1/user` with the same `xi-api-key` header the uploads use — the account-metadata
    /// endpoint, free to call and unambiguous about whether the key is real.
    public func verifyAPIKey() async -> APIKeyVerdict {
        guard apiKey.isEmpty == false else {
            return .invalid("no API key is configured for ElevenLabs")
        }
        return await APIKeyProbe.metadataGET(
            url: Self.probeURL, headers: ["xi-api-key": apiKey], provider: "ElevenLabs")
    }

    /// Derived from ``endpoint`` rather than written out again, so the two cannot drift onto
    /// different hosts or API versions: `…/v1/speech-to-text` → `…/v1/user`.
    static let probeURL = endpoint.deletingLastPathComponent().appending(path: "user")
}
