import Foundation
import VikyEngineCore

/// What a key check concluded (L9, M9).
///
/// Three-valued on purpose, and the middle value is the point. An onboarding step that blocks on
/// anything short of a definitive rejection blocks the user on an aeroplane, on a captive-portal
/// Wi-Fi, and behind a corporate proxy — none of which say anything about the key they just pasted.
/// So a check that could not reach an answer is its own outcome, distinct from one that reached the
/// answer "no".
public enum APIKeyVerdict: Sendable, Equatable {
    /// The provider accepted the key.
    case valid
    /// The provider rejected the key. The message is the provider's own where it sent one — it is
    /// far more specific than anything this layer could say ("Incorrect API key provided", "this
    /// key is not scoped for audio").
    case invalid(String)
    /// No answer worth acting on: offline, timed out, an endpoint that is not there, or a status
    /// this probe will not read as a verdict either way.
    case unreachable(String)
}

/// A cloud adapter that can check its own key without doing the work it charges for (L9).
///
/// The probe is provider knowledge — which endpoint is free to call, which header carries the key,
/// which statuses mean "wrong key" rather than "wrong URL" — and it lives with the adapter for the
/// same reason the wire shape does: the alternative is a consumer keeping one mini-client per
/// provider alive purely for onboarding.
///
/// The adapter already holds the key it was constructed with, so there is no parameter: a consumer
/// builds the adapter it is about to use and asks it about itself. Non-throwing by design — every
/// outcome, transport failures included, is one of the three verdicts.
///
/// Engine-neutral by name (T6): four of these accounts are shared between transcription and
/// synthesis, and a `speak`-only consumer verifying its OpenAI key should not have to conform to
/// something spelled `STT…`.
public protocol APIKeyVerifying: Sendable {
    func verifyAPIKey() async -> APIKeyVerdict
}

/// The probe shapes and the status→verdict decisions behind them (M9).
///
/// Split into pure mapping functions and thin async wrappers around them: the mapping is where all
/// the judgement lives, and it is testable across the whole status matrix without a socket.
package enum APIKeyProbe {

    /// Long enough for a cold TLS handshake on a slow link, short enough that a wedged endpoint does
    /// not hold an onboarding step hostage. The metadata bodies are a few KB at most, so unlike the
    /// upload deadline there is nothing here to scale with.
    static let timeout = Duration.seconds(10)

    /// Constant URL literal, valid by inspection.
    package static let openAIModelsURL = URL(string: "https://api.openai.com/v1/models")!

    /// Statuses the junk-audio probe reads as "the key authenticated".
    ///
    /// The probe deliberately sends something that is not audio, so a *rejection of the body* is the
    /// success signal: the endpoint got far enough to look at what was uploaded, which it only does
    /// after it has accepted the caller. 400 (bad request), 415 (unsupported media type) and 422
    /// (unprocessable) are the three spellings servers in this family use for that; 200 is what a
    /// tolerant server returns after transcribing the junk into nothing.
    static let junkAudioSuccess: Set<Int> = [200, 400, 415, 422]

    // MARK: - Metadata GET

    /// Runs an authenticated metadata `GET`.
    package static func metadataGET(
        url: URL, headers: [String: String], provider: String, module: ModuleKind = .stt
    ) async -> APIKeyVerdict {
        if let refusal = insecureEndpointRefusal(url, provider: provider) { return refusal }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        return await run(request, provider: provider, module: module, verdict: metadataVerdict)
    }

    /// Status → verdict for a metadata `GET`.
    ///
    /// **Only a 401 rejects.** A 403 does not, and that asymmetry is a shipped receipt rather than
    /// caution: a key scoped to the transcription endpoint alone legitimately lacks catalogue
    /// access, so treating 403 as a bad key would fail exactly the users who did the *safer* thing
    /// when they minted it. Anything else — a 404 from a moved endpoint, a 5xx, a proxy's 200 with
    /// an HTML body — is not a statement about the key either.
    static func metadataVerdict(status: Int, body: Data, provider: String) -> APIKeyVerdict {
        switch status {
        case 200..<300:
            guard let object = try? JSONSerialization.jsonObject(with: body),
                object is [String: Any] || object is [Any]
            else {
                return .unreachable(
                    "received a non-JSON response from \(provider) while checking the key")
            }
            return .valid
        case 401: return .invalid(message(status: status, body: body, provider: provider))
        default: return .unreachable(message(status: status, body: body, provider: provider))
        }
    }

    // MARK: - Junk audio

    /// Runs the junk-audio probe against a transcriptions endpoint.
    ///
    /// - Parameters:
    ///   - endpoint: the fully-resolved transcriptions URL, not a base.
    ///   - model: sent as `model`, because a server that validates fields before auth would
    ///     otherwise answer about the missing field instead of about the key.
    package static func junkAudio(
        endpoint: URL, headers: [String: String], model: String, provider: String
    ) async -> APIKeyVerdict {
        if let refusal = insecureEndpointRefusal(endpoint, provider: provider) { return refusal }

        let request = Multipart.uploadRequest(
            url: endpoint, headers: headers, fields: [(name: "model", value: model)], fileField: "file",
            filename: "probe.wav", mimeType: "audio/wav", fileData: junkBody)
        return await run(request, provider: provider, module: .stt) { status, body, provider in
            junkAudioVerdict(status: status, body: body, provider: provider, endpoint: endpoint)
        }
    }

    /// Status → verdict for the junk-audio probe.
    ///
    /// 403 rejects here where it did not for a metadata `GET`, and the difference is real: this
    /// probe hits the *transcriptions* endpoint itself, so "forbidden" means this key cannot do the
    /// one thing it is about to be asked to do. 404 is the single most common custom-endpoint
    /// mistake — a base URL pointing at the host, or at a path that does not exist — and it is a
    /// configuration problem, not a key problem, so it says which.
    static func junkAudioVerdict(
        status: Int, body: Data, provider: String, endpoint: URL
    ) -> APIKeyVerdict {
        if junkAudioSuccess.contains(status) { return .valid }
        switch status {
        case 401, 403: return .invalid(message(status: status, body: body, provider: provider))
        case 404:
            return .unreachable(
                "nothing is listening at \(Redaction.url(endpoint.absoluteString)) (HTTP 404) — that "
                    + "is the wrong URL, not a wrong key. Check the base URL in settings.")
        default: return .unreachable(message(status: status, body: body, provider: provider))
        }
    }

    /// A few bytes that are definitively not audio. Any real audio here would be a transcription
    /// the user is billed for; this is the cheapest body that still reaches the endpoint's auth.
    private static let junkBody = Data("this is not audio".utf8)

    // MARK: - Deliberately-invalid JSON body

    /// Runs an authenticated `POST` carrying a body the endpoint is *expected* to reject, and hands
    /// the answer to the caller's own mapping.
    ///
    /// The junk-audio idiom generalized to a JSON endpoint: an endpoint that complains about the
    /// body has already accepted the caller. What does **not** generalize is the *reading* of that
    /// complaint — see ``GoogleTTSEngine/keyVerdict(status:body:)``, where one provider answers a
    /// bad key with the very status that means "bad body" everywhere else — so the verdict stays
    /// the caller's and only the sending is shared.
    ///
    /// - Parameter body: serialized JSON, small on purpose. Nothing here should reach a model, and
    ///   a request rejected during validation is not billed.
    package static func invalidBodyPOST(
        endpoint: URL, headers: [String: String], body: Data, provider: String, module: ModuleKind,
        verdict: @escaping @Sendable (_ status: Int, _ body: Data, _ provider: String) -> APIKeyVerdict
    ) async -> APIKeyVerdict {
        if let refusal = insecureEndpointRefusal(endpoint, provider: provider) { return refusal }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.httpBody = body
        return await run(request, provider: provider, module: module, verdict: verdict)
    }

    // MARK: - Shared

    /// Refuses to hand a key to a plaintext endpoint that is not on this machine.
    ///
    /// `nil` when the endpoint is safe to probe. This is the one thing the key check will not do:
    /// the user pasted the base URL themselves, and `http://` to anywhere but loopback puts their
    /// key on the wire in the clear. Reported as ``APIKeyVerdict/unreachable(_:)`` rather than
    /// `invalid` because the key was never tested — the URL is what is wrong.
    static func insecureEndpointRefusal(_ url: URL, provider: String) -> APIKeyVerdict? {
        let scheme = url.scheme?.lowercased()
        if scheme == "https" { return nil }
        let host = url.host()?.lowercased()
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" { return nil }
        return .unreachable(
            "\(provider) is configured over plain HTTP at \(Redaction.url(url.absoluteString)) — the "
                + "key was not sent, because that would put it on the network unencrypted. Use https, or "
                + "a loopback address for a server on this machine.")
    }

    /// Sends `request` through the hardened transport and maps whatever comes back.
    private static func run(
        _ request: URLRequest, provider: String, module: ModuleKind,
        verdict: @Sendable (_ status: Int, _ body: Data, _ provider: String) -> APIKeyVerdict
    ) async -> APIKeyVerdict {
        do {
            let (status, body) = try await STTHTTP.probe(request, timeout: timeout, module: module)
            return verdict(status, body, provider)
        } catch {
            return transportVerdict(error, provider: provider)
        }
    }

    /// A probe that never got a status. Everything here is ``APIKeyVerdict/unreachable(_:)`` — an
    /// offline machine has no opinion about a key.
    static func transportVerdict(_ error: any Error, provider: String) -> APIKeyVerdict {
        if error is CancellationError {
            return .unreachable("the \(provider) key check was cancelled before it finished")
        }
        if let failure = error as? EngineFailure { return .unreachable(failure.message) }
        return .unreachable("could not reach \(provider) to check the key")
    }

    /// The provider's own words where it sent any, this layer's otherwise — and redacted either
    /// way, since a rejection body is the single most likely place for a key to be echoed back.
    /// Reuses ``STTHTTP/failure(status:body:retryAfter:endpoint:requestBytes:module:)``' ladder so a
    /// probe message and a request failure never word the same status two different ways.
    ///
    /// The module only steers wording that this ladder does not use for a probe, so `.stt` here is
    /// the ladder's, not a claim about the caller.
    package static func message(status: Int, body: Data, provider: String) -> String {
        STTHTTP.failure(
            status: status, body: body, retryAfter: nil, endpoint: provider, requestBytes: 0,
            module: .stt
        ).message
    }
}
