import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Cloud transcription through xAI's Grok STT (`POST /v1/stt`).
///
/// A cheap per-take value (M1), and — like ``ElevenLabsSTTEngine`` and for the same reason — not an
/// ``STTWireDescriptor`` case. The divergence here is smaller but sharper: the endpoint takes **no
/// model field at all**, which is not a value any descriptor field can hold. It publishes its own
/// language authority and upload ceiling as static constants instead (L3, M5).
///
/// Wire facts verified against docs.x.ai/developers/model-capabilities/audio/speech-to-text,
/// 2026-08-02.
public struct XAISTTEngine: STTEngine, APIKeyVerifying {

    public let id = ModuleID(rawValue: "xai")

    /// Batch. `languages: nil` is the honest answer rather than a shrug: xAI documents 25 languages
    /// *and* documents that the model transcribes any of them regardless of what `language` says —
    /// the parameter only steers number, currency and unit formatting. So there is no code this
    /// endpoint rejects and no code whose omission loses a transcript, which is precisely
    /// ``STTLanguageSupport/any``.
    public let capabilities = STTCapabilities(
        streaming: false, languages: STTLanguageSupport.any.capabilityList, wantsSampleRate: SampleClock.sampleRate)

    /// The language authority for this engine (L3).
    public static let languageSupport = STTLanguageSupport.xai

    /// "Max 500 MB" for the `file` parameter — the highest ceiling of any provider here bar
    /// ElevenLabs, and still worth naming so a too-large take says whose limit it hit.
    public static let uploadByteCeiling = 500 * 1024 * 1024

    /// The documented per-request keyterm limits: "Max 100 terms, each up to 50 characters."
    public static let keytermLimit = 100

    /// `POST https://api.x.ai/v1/stt`.
    ///
    /// Force-unwrapped for the same reason as ``ElevenLabsSTTEngine/endpoint``: a compile-time
    /// literal either parses or the build is broken.
    static let endpoint = URL(string: "https://api.x.ai/v1/stt")!

    private let apiKey: String
    private let hints: STTHintStore
    private let compress: Bool
    private let send: @Sendable (URLRequest, Duration) async throws -> Data
    private let retryWait: @Sendable (Duration) async throws -> Void

    /// - Parameters:
    ///   - apiKey: sent as `Authorization: Bearer`.
    ///   - hints: **this take's** hint store, read at transcribe-time.
    ///   - compress: `false` uploads WAV at any length (E2).
    public init(apiKey: String, hints: STTHintStore = STTHintStore(), compress: Bool = true) {
        self.init(apiKey: apiKey, hints: hints, compress: compress, send: STTHTTP.sender(for: .stt))
    }

    /// The same adapter with the network swapped out — the suite's seam, as on every other adapter.
    init(
        apiKey: String, hints: STTHintStore, compress: Bool = true,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data,
        retryWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.apiKey = apiKey
        self.hints = hints
        self.compress = compress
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
        let batch = try STTSingleShot.batchSamples(from: audio, engine: "XAISTTEngine")
        let samples = batch.samples
        let sampleRate = batch.sampleRate
        guard apiKey.isEmpty == false else {
            throw STTSingleShot.missingKey(provider: "xAI", adapter: "XAISTTEngine")
        }
        return try await STTSegmentedRun.run(
            samples: samples, sampleRate: sampleRate, segmentSeconds: Self.segmentSeconds, sleep: retryWait
        ) { part in
            try await transcribeRequest(part, sampleRate: sampleRate, hints: hints)
        }
    }

    /// The longest part a take is sent in, in seconds. xAI documents no duration limit, so the
    /// endpoint gets the proven default rather than a length nobody has sent it.
    static let segmentSeconds = STTSegmentation.defaultSegmentSeconds

    /// One request: the whole take, or one part of it.
    private func transcribeRequest(
        _ samples: [Float], sampleRate: Double, hints: STTHints
    ) async throws -> STTResult {
        let payload = try await STTUpload.prepare(
            samples: samples, sampleRate: sampleRate, byteCeiling: Self.uploadByteCeiling,
            provider: "xAI", compress: compress)
        let request = Self.uploadRequest(apiKey: apiKey, hints: hints, payload: payload)

        let data = try await send(request, STTHTTP.timeout(forUploadBytes: payload.data.count))
        let body = try STTHTTP.decode(
            TranscriptionBody.self, from: data, module: .stt, source: "xAI",
            expected: #"a transcription (no "text" field)"#)
        // No language echo. xAI *does* return a `language` field, but it holds an English display
        // name ("English"), not the ISO code `STTResult.language` is contracted to carry — and
        // mapping names back to codes would be inventing a table to answer a question the endpoint
        // did not answer. `nil` is the honest value.
        return STTResult(
            text: body.text.trimmingCharacters(in: .whitespacesAndNewlines), state: .final)
    }

    private struct TranscriptionBody: Decodable {
        let text: String
    }

    // MARK: - Request composition

    /// Builds the multipart upload. Internal so the wire shape is asserted against the request that
    /// actually goes out.
    static func uploadRequest(apiKey: String, hints: STTHints, payload: STTUpload.Payload) -> URLRequest {
        Multipart.uploadRequest(
            url: endpoint, headers: ["Authorization": "Bearer \(apiKey)"], fields: fields(hints: hints),
            fileField: "file", filename: payload.filename, mimeType: payload.mimeType,
            fileData: payload.data)
    }

    /// The form fields: an optional `language`, then one part per keyterm. The file part is appended
    /// last by ``Multipart``, which is the order viky-voice has shipped — kept because it costs
    /// nothing and has real dictation hours behind it, *not* because xAI requires it. The app's
    /// comment claimed it did; the current docs say no such thing, so the claim goes and the
    /// behavior stays.
    ///
    /// **No `model` field.** The endpoint serves one model and takes no model parameter; the
    /// `model=grok-stt` form that appears in xAI's launch post is not in the parameter table or the
    /// reference curl. Nothing to send, so nothing is sent.
    ///
    /// Keyterms go through the shared hygiene (``STTPromptComposer/keyterms(_:limit:)``) at the
    /// documented cap of 100 × 50 characters. That helper also drops terms over five words and
    /// terms containing `<>{}[]\` — limits ElevenLabs documents and xAI does not. Applying the
    /// stricter of the two here is deliberate: the two providers share one rule rather than growing
    /// two, and both extra constraints only ever drop a term that was unlikely to bias a decoder
    /// usefully anyway.
    static func fields(hints: STTHints) -> [(name: String, value: String)] {
        var fields: [(name: String, value: String)] = []
        if let language = languageSupport.resolve(hints.language) {
            fields.append((name: "language", value: language))
        }
        for term in acceptedKeyterms(hints.terms) {
            fields.append((name: "keyterm", value: term))
        }
        return fields
    }

    /// Exactly the keyterms ``fields(hints:)`` will put on the wire, given `terms` — the twin of
    /// ``ElevenLabsSTTEngine/acceptedKeyterms(_:)``, at this endpoint's own ``keytermLimit``.
    ///
    /// Public for the same reason: the hygiene lives inside this package and cannot be reproduced
    /// from outside, so a consumer judging a transcript against the terms the model was shown — or
    /// reporting how many were dropped — must be able to ask rather than re-derive.
    public static func acceptedKeyterms(_ terms: [String]) -> [String] {
        STTPromptComposer.keyterms(terms, limit: keytermLimit)
    }

    // MARK: - Key verification (M9)

    /// `GET /v1/api-key`, which "returns information about an API key, including name, status,
    /// permissions" — key metadata, not billed inference.
    public func verifyAPIKey() async -> APIKeyVerdict {
        guard apiKey.isEmpty == false else {
            return .invalid("no API key is configured for xAI")
        }
        return await APIKeyProbe.metadataGET(
            url: Self.probeURL, headers: ["Authorization": "Bearer \(apiKey)"], provider: "xAI")
    }

    /// Derived from ``endpoint`` so the two cannot drift onto different hosts or API versions:
    /// `…/v1/stt` → `…/v1/api-key`.
    static let probeURL = endpoint.deletingLastPathComponent().appending(path: "api-key")
}
