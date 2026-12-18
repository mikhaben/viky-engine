import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// Cloud transcription against any OpenAI-compatible `POST {base}/audio/transcriptions` endpoint.
///
/// One implementation, five wire shapes: what differs between OpenAI, Groq, Mistral, OpenRouter and
/// a self-hosted server is data (``STTWireDescriptor``), not code.
///
/// A cheap per-take value (M1): no model to cache, no mutable state, constructed per transcription
/// with that take's ``STTHintStore``. The key is an init parameter and is never persisted — the
/// engine holds no secrets.
public struct OpenAICompatibleSTTEngine: STTEngine, APIKeyVerifying {

    public let id = ModuleID(rawValue: "openai-compatible")

    /// Batch: the whole take goes up in one request, or in parts at pauses when it is longer than
    /// ``STTWireDescriptor/segmentSeconds`` (``STTSegmentedRun``). `wantsSampleRate` is the
    /// engine's interchange rate; `languages` is the descriptor's own answer, so a settings pane
    /// and the wire read the same list.
    public let capabilities: STTCapabilities

    private let baseURL: URL
    private let apiKey: String
    private let model: String
    private let descriptor: STTWireDescriptor
    private let hints: STTHintStore
    private let compress: Bool
    private let send: @Sendable (URLRequest, Duration) async throws -> Data
    private let retryWait: @Sendable (Duration) async throws -> Void

    /// - Parameters:
    ///   - baseURL: the API base (`https://api.openai.com/v1`), or a full transcriptions endpoint —
    ///     both work, see ``endpointURL(for:)``.
    ///   - apiKey: sent as `Authorization: Bearer`; pass `""` for a keyless self-hosted endpoint
    ///     (`descriptor.requiresKey == false`).
    ///   - model: the endpoint's model identifier (`gpt-transcribe`, `whisper-large-v3`).
    ///   - descriptor: how this endpoint wants to be talked to.
    ///   - hints: **this take's** hint store, read at transcribe-time.
    ///   - compress: `false` uploads WAV at any length (E2). Wired to viky-voice's "Compress
    ///     uploads" setting; see ``STTUpload/prepare(samples:sampleRate:byteCeiling:provider:compress:)``.
    public init(
        baseURL: URL, apiKey: String, model: String, descriptor: STTWireDescriptor,
        hints: STTHintStore = STTHintStore(), compress: Bool = true
    ) {
        self.init(
            baseURL: baseURL, apiKey: apiKey, model: model, descriptor: descriptor, hints: hints,
            compress: compress, send: STTHTTP.sender(for: .stt))
    }

    /// The same adapter with the network swapped out.
    ///
    /// Internal, and the reason the suite can assert the status→code map, the exactly-one-`.final`
    /// contract and cancellation against the request this adapter *actually* builds — rather than
    /// against a re-derived copy of it, or a global stub two tests would race over.
    init(
        baseURL: URL, apiKey: String, model: String, descriptor: STTWireDescriptor, hints: STTHintStore,
        compress: Bool = true,
        send: @escaping @Sendable (URLRequest, Duration) async throws -> Data,
        retryWait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.descriptor = descriptor
        self.hints = hints
        self.compress = compress
        self.send = send
        self.retryWait = retryWait
        capabilities = STTCapabilities(
            streaming: false, languages: descriptor.languageSupport.capabilityList,
            wantsSampleRate: SampleClock.sampleRate)
    }

    /// Offline and cheap — "configured", not "reachable". Probing the network here would make a
    /// capability check cost a round trip.
    public func isAvailable() async -> Bool {
        descriptor.requiresKey == false || apiKey.isEmpty == false
    }

    /// Nothing to warm: the first request establishes the connection, and it establishes a fresh
    /// one anyway (see ``STTHTTP/send(_:timeout:)``).
    public func prepare() async throws(EngineFailure) {}

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let hints = hints.hints
        return STTSingleShot.stream { try await self.run(audio, hints: hints) }
    }

    private func run(_ audio: STTAudioSource, hints: STTHints) async throws -> STTResult {
        let batch = try STTSingleShot.batchSamples(from: audio, engine: "OpenAICompatibleSTTEngine")
        let samples = batch.samples
        let sampleRate = batch.sampleRate
        guard descriptor.requiresKey == false || apiKey.isEmpty == false else {
            throw STTSingleShot.missingKey(
                provider: descriptor.name, adapter: "OpenAICompatibleSTTEngine")
        }
        return try await STTSegmentedRun.run(
            samples: samples, sampleRate: sampleRate, segmentSeconds: descriptor.segmentSeconds, sleep: retryWait
        ) { part in
            try await transcribeRequest(part, sampleRate: sampleRate, hints: hints)
        }
    }

    /// One request: the whole take, or one part of it.
    private func transcribeRequest(
        _ samples: [Float], sampleRate: Double, hints: STTHints
    ) async throws -> STTResult {
        let payload = try await STTUpload.prepare(
            samples: samples, sampleRate: sampleRate, byteCeiling: descriptor.uploadByteCeiling,
            provider: descriptor.name, compress: compress)
        let request = Self.uploadRequest(
            baseURL: baseURL, apiKey: apiKey, model: model, descriptor: descriptor, hints: hints,
            payload: payload)

        let data = try await send(request, STTHTTP.timeout(forUploadBytes: payload.data.count))
        let body = try STTHTTP.decode(
            TranscriptionBody.self, from: data, module: .stt,
            source: Redaction.url(request.url?.absoluteString ?? descriptor.name),
            expected: #"a transcription (no "text" field)"#)
        // O11 — echo only what the endpoint reported. Echoing the *hint* would claim a detection
        // that never happened, and for a provider that silently ignores an unsupported code it
        // would report the one language we know did not run.
        return STTResult(
            text: body.text.trimmingCharacters(in: .whitespacesAndNewlines), state: .final,
            language: body.language)
    }

    private struct TranscriptionBody: Decodable {
        let text: String
        /// Present on `verbose_json` responses and on providers that report it regardless; absent
        /// everywhere else, which is the honest answer.
        let language: String?
    }

    // MARK: - Key verification (M9)

    /// Checks the configured key against whichever probe this descriptor names.
    ///
    /// Nothing is transcribed and nothing is billed: four of the five descriptors have a free
    /// metadata `GET`, and the fifth — a self-hosted endpoint that need not implement one — gets a
    /// body that is deliberately not audio.
    public func verifyAPIKey() async -> APIKeyVerdict {
        if apiKey.isEmpty {
            // Nothing to send, so nothing to ask. A self-hosted endpoint that runs unauthenticated
            // is *correctly* configured with no key (O2) and the caller should not be blocked; a
            // hosted one has a hole where its key should be, and the round trip would only confirm
            // what is already visible here.
            return descriptor.requiresKey
                ? .invalid("no API key is configured for \(descriptor.name)")
                : .valid
        }

        let headers = ["Authorization": "Bearer \(apiKey)"]
        switch descriptor.keyProbe {
        case .metadataGET(let path):
            return await APIKeyProbe.metadataGET(
                url: Self.probeURL(baseURL: baseURL, path: path), headers: headers,
                provider: descriptor.name)
        case .junkAudio:
            return await APIKeyProbe.junkAudio(
                endpoint: Self.endpointURL(for: baseURL), headers: headers, model: model,
                provider: descriptor.name)
        }
    }

    /// The metadata endpoint for `path`, derived from the same base the uploads go to.
    ///
    /// Trailing slashes go, and a base that is already a full transcriptions endpoint is walked back
    /// to its parent first — a consumer may hold one URL for both purposes, and `…/audio/transcriptions/models`
    /// exists nowhere.
    static func probeURL(baseURL: URL, path: String) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL.appending(path: path)
        }
        components.scheme = components.scheme?.lowercased()
        var base = components.path
        while base.hasSuffix("/") { base.removeLast() }
        if base.lowercased().hasSuffix("/audio/transcriptions") {
            base.removeLast("/audio/transcriptions".count)
        }
        components.path = base + "/" + path
        return components.url ?? baseURL.appending(path: path)
    }

    // MARK: - Request composition

    /// Builds the multipart upload. Internal so the wire shape can be asserted against the request
    /// that actually goes out, rather than a re-derived copy of it.
    static func uploadRequest(
        baseURL: URL, apiKey: String, model: String, descriptor: STTWireDescriptor, hints: STTHints,
        payload: STTUpload.Payload
    ) -> URLRequest {
        Multipart.uploadRequest(
            url: endpointURL(for: baseURL),
            headers: apiKey.isEmpty ? [:] : ["Authorization": "Bearer \(apiKey)"],
            fields: fields(model: model, descriptor: descriptor, hints: hints),
            fileField: "file", filename: payload.filename, mimeType: payload.mimeType,
            fileData: payload.data)
    }

    /// The form fields, in wire order: model, language, prompt, then vocabulary. The file part is
    /// appended last by ``Multipart``.
    static func fields(
        model: String, descriptor: STTWireDescriptor, hints: STTHints
    ) -> [(name: String, value: String)] {
        var fields = [(name: "model", value: model)]

        if let language = descriptor.languageSupport.resolve(hints.language) {
            fields.append((name: descriptor.languageField, value: language))
        }

        // Terms ride the prompt only when the provider has no separate channel for them; sending
        // both would double-bias the same words.
        let termsInPrompt = descriptor.vocabulary == .prompt
        if let promptField = descriptor.promptField,
            let prompt = STTPromptComposer.compose(
                hints, includingTerms: termsInPrompt, characterLimit: descriptor.promptCharacterLimit)
        {
            fields.append((name: promptField, value: prompt))
        }

        if case .repeatedField(let name, let limit) = descriptor.vocabulary {
            let terms = STTPromptComposer.cleanedTerms(hints.terms)
            for term in limit.map({ terms.prefix($0) }) ?? terms[...] {
                fields.append((name: name, value: term))
            }
        }
        return fields
    }

    /// Normalizes a base URL into the transcriptions endpoint (O9).
    ///
    /// Three rules, each earned by a paste that would otherwise 404:
    /// - trailing slashes are stripped, so `…/audio/transcriptions/` is recognized as already being
    ///   the endpoint instead of getting the suffix a second time;
    /// - the scheme is lowercased, because Foundation preserves a pasted URL's casing verbatim and
    ///   `HTTPS://…` is a URL a user will paste;
    /// - the suffix is appended only when the path does not already carry it, matched lowercased.
    ///
    /// Built through `URLComponents` rather than `appending(path:)` so a query string survives — an
    /// Azure-style deployment endpoint carries its `api-version` there, and M9 leaves that door
    /// open.
    static func endpointURL(for baseURL: URL) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return baseURL }
        components.scheme = components.scheme?.lowercased()
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.lowercased().hasSuffix("/audio/transcriptions") == false {
            path += "/audio/transcriptions"
        }
        components.path = path
        return components.url ?? baseURL
    }
}
