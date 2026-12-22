import Foundation
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

/// What the five *cloud* synthesis adapters share: the JSON request they all POST, the input caps
/// they enforce before spending a round trip, and the failures they all raise.
///
/// Deliberately not a base class or a descriptor table. Unlike the five OpenAI-compatible *STT*
/// endpoints — which differ only in data and share one implementation — these five differ in auth
/// header, body shape, response encoding and error vocabulary. What is genuinely common is only
/// what is here.
///
/// The stream shape and the cancellation table live in ``TTSRequestStream`` instead: those are
/// shared with the three on-device adapters, which have no wire at all.
enum CloudTTS {

    // MARK: - Requests

    /// A JSON `POST` with the caller's auth headers.
    ///
    /// Internal so each adapter's wire shape is asserted against the request it actually builds.
    static func jsonPOST(
        url: URL, headers: [String: String], body: some Encodable, provider: String
    ) throws(EngineFailure) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            // Unreachable for the fixed-shape bodies here (no `Date`, no `Float.nan`, no custom
            // `encode(to:)`), and named rather than force-tried so a future field cannot turn a
            // programmer error into a crash in a consumer's menu bar.
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-request-encoding-failed",
                message: "the \(provider) synthesis request could not be encoded as JSON",
                underlying: String(describing: error))
        }
        return request
    }

    // MARK: - Input caps (T8)

    /// Enforces the provider's documented input ceiling before spending a round trip on a rejection.
    ///
    /// Counted in Swift `Character`s — grapheme clusters, i.e. what a user would call a character.
    /// That is the *permissive* reading where an endpoint counts scalars instead (an emoji is one
    /// here, possibly two there), and permissive is the right side to err on: over-counting would
    /// refuse text the endpoint would have accepted, while under-counting costs at worst one
    /// provider 400 carrying that provider's own explanation.
    ///
    /// The failure names the limit, the actual length, and the ask — a client-side cap that says
    /// only "too long" is worse than no cap.
    /// The lower bound comes from ``TTSRequestStream/nonEmpty(_:source:)``, which every adapter
    /// shares: an endpoint asked to synthesize nothing bills a request to answer with silence, or
    /// rejects it in its own words a round trip later.
    static func checkedInput(
        _ text: String, limit: Int?, provider: String, detail: String
    ) throws(EngineFailure) -> String {
        let text = try TTSRequestStream.nonEmpty(text, source: provider)
        guard let limit, text.count > limit else { return text }
        throw EngineFailure(
            module: .tts, kind: .recoverable, code: "tts-input-too-long",
            message: "\(provider) accepts at most \(limit) characters per request \(detail); this text is "
                + "\(text.count). Speak it in shorter pieces.")
    }

    // MARK: - Shared failures

    static func missingKey(provider: String, adapter: String) -> EngineFailure {
        EngineFailure(
            module: .tts, kind: .recoverable, code: "missing-api-key",
            message: "no API key for \(provider); supply one when constructing \(adapter)")
    }

    /// No voice to speak with, decided client-side.
    ///
    /// Its own code rather than a generic bad-request, because the consumer's response is specific:
    /// this one sends the user to a voice picker, and nothing else does.
    static func noVoice(provider: String, detail: String) -> EngineFailure {
        EngineFailure(
            module: .tts, kind: .recoverable, code: "tts-no-voice",
            message: "no voice is selected for \(provider) — \(detail)")
    }

    static func streamFromSend(
        _ send: @escaping @Sendable (URLRequest, Duration) async throws -> Data
    ) -> @Sendable (URLRequest, Duration) async throws -> StreamedHTTPResponse {
        { request, timeout in
            let data = try await send(request, timeout)
            let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            if data.isEmpty == false { continuation.yield(data) }
            continuation.finish()
            return StreamedHTTPResponse(contentType: nil, chunks: chunks)
        }
    }
}
