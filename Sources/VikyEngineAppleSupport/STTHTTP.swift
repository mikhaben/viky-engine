import Foundation
import VikyEngineCore

/// The cloud adapters' HTTP layer (L4, M8), ported from viky-voice's `HTTPClient` — every rule here
/// has shipped dictation hours behind it, and the receipts are kept with the code rather than in a
/// changelog nobody reads at 3 a.m.
///
/// Throws `EngineFailure` for everything the consumer can act on, and `CancellationError` when the
/// enclosing task was cancelled — a cancelled turn is not a failed one.
/// Public for ``isRetryable(_:)``, and for ``timeout(forUploadBytes:)`` so a consumer can size its
/// own watchdogs against the deadlines below — everything else here is the adapters' business.
///
/// Shared by the speech-*synthesis* adapters too (T6), which is why every failure-producing entry
/// point takes the ``ModuleKind`` to stamp: a TTS request that times out must say `.tts`, or a
/// consumer routing on `EngineFailure.module` sends the user to the transcription pane to fix a
/// synthesis problem. The name still says STT because that is where every rule below was earned;
/// the behavior is protocol-generic.
public enum STTHTTP {

    /// The engine's own wall-clock deadline fired. Private: it never leaves this file, it only
    /// decides whether the one retry below is worth taking.
    private struct DeadlineExceeded: Error {}

    private struct Policy {
        var retriesStaleConnection: Bool
        var followsRedirects: Bool

        static let standard = Policy(retriesStaleConnection: true, followsRedirects: true)
        static let probe = Policy(retriesStaleConnection: false, followsRedirects: true)
        static let singleAttempt = Policy(retriesStaleConnection: false, followsRedirects: false)
    }

    private final class RedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }

    // MARK: - Sending

    /// Performs `request` and returns the 2xx body.
    ///
    /// **Every attempt runs on a session created for that call alone — never `URLSession.shared`.**
    /// Two independent receipts, from two different failure modes, land on the same conclusion:
    ///
    /// 1. viky-voice's own network (`HTTPClient.swift:59-67`): the shared pool keeps idle HTTP/3
    ///    connections alive for minutes, a Wi-Fi/NAT blip kills them silently, and the next
    ///    dictation hangs on the corpse until the deadline. Observed repeatedly — connections
    ///    reused after 1-2 minutes idle were dead every time.
    /// 2. VoiceInk's users (M8): behind a VPN that drops all datagrams, a cached `Alt-Svc: h3`
    ///    upgrade sends the upload down a QUIC path that blackholes. A fresh ephemeral session
    ///    starts without the cached upgrade, so uploads begin on TCP.
    ///
    /// The extra handshake costs ~60 ms — noise next to a dictation round trip, and far cheaper
    /// than a 45 s hang.
    ///
    /// A hard wall-clock deadline backstops `URLRequest.timeoutInterval`, which resets on every
    /// received byte: a server that accepts the connection and then trickles forever fails here
    /// rather than wedging the turn. **One** retry, and only for the stale-connection signature —
    /// the body is an in-memory `Data`, so resending is safe. Note that a retry taken after a
    /// deadline costs a second full deadline; that is the price of recovering a dead pooled
    /// connection, and it is the shipped viky-voice behavior. 429 and 5xx are *not* retried inside
    /// a turn (M8); ``isRetryable(_:)`` is how a consumer decides to try again later.
    /// Sends an HTTP request with the engine's ephemeral-session, deadline, retry, redaction, and
    /// status-mapping policy. The app delegates its JSON clients here so both repos share one policy.
    public static func send(_ request: URLRequest, timeout: Duration, module: ModuleKind) async throws -> Data {
        try await successBody(for: request, timeout: timeout, module: module, policy: .standard)
    }

    public static func sendOnce(
        _ request: URLRequest, timeout: Duration, module: ModuleKind
    ) async throws -> Data {
        try await successBody(for: request, timeout: timeout, module: module, policy: .singleAttempt)
    }

    private static func successBody(
        for request: URLRequest, timeout: Duration, module: ModuleKind, policy: Policy
    ) async throws -> Data {
        let (data, http) = try await response(for: request, timeout: timeout, module: module, policy: policy)
        // 2xx only. A 3xx that URLSession did not follow, or a 1xx, is not a result.
        guard (200..<300).contains(http.statusCode) else {
            throw failure(
                status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                endpoint: Redaction.url(request.url?.absoluteString ?? "the endpoint"),
                requestBytes: request.httpBody?.count ?? 0, module: module)
        }
        return data
    }

    /// ``send(_:timeout:module:)`` with the module bound, in the shape every adapter's injectable
    /// network seam has: `(URLRequest, Duration) async throws -> Data`.
    ///
    /// Exists so the module is chosen once per adapter, at the one line that wires the real
    /// transport in, rather than defaulted somewhere it can silently stay `.stt` on a TTS failure.
    package static func sender(for module: ModuleKind) -> @Sendable (URLRequest, Duration) async throws -> Data {
        { request, timeout in try await send(request, timeout: timeout, module: module) }
    }

    /// Performs `request` and reports the status it came back with, non-2xx included.
    ///
    /// Only the key probes want this. For them a 400 or a 415 is a *success* signal — the endpoint
    /// authenticated the caller and then rejected the deliberate junk it was sent (M9) — so
    /// ``send(_:timeout:)``'s 2xx gate would throw away the answer they came for.
    ///
    /// **One attempt, never two.** A probe's deadline is an interactive budget — an onboarding step
    /// waiting on it — and the retry below spends a second full one, so a wedged endpoint held the
    /// step for *twice* the number ``APIKeyProbe/timeout`` names: measured at 20.9 s against a
    /// server that accepts and never answers, for a documented 10 s. The retry also cannot change a
    /// probe's outcome for the better: a deadline miss maps to ``APIKeyVerdict/unreachable(_:)``,
    /// which is already the "no answer worth acting on" verdict and blocks nobody. Halving the
    /// deadline instead would be worse, not better — a cold TLS handshake on a slow link needs its
    /// ten seconds in one attempt, not two of five.
    static func probe(
        _ request: URLRequest, timeout: Duration, module: ModuleKind
    ) async throws -> (status: Int, body: Data) {
        let (data, http) = try await response(for: request, timeout: timeout, module: module, policy: .probe)
        return (http.statusCode, data)
    }

    /// The hardened transport itself: fresh session, wall-clock deadline, optionally one
    /// stale-connection retry, transport errors mapped to coded failures. Status interpretation
    /// belongs to the caller.
    private static func response(
        for request: URLRequest, timeout: Duration, module: ModuleKind, policy: Policy
    ) async throws -> (Data, HTTPURLResponse) {
        let endpoint = Redaction.url(request.url?.absoluteString ?? "the endpoint")
        let replayable: Bool? = policy.retriesStaleConnection ? nil : false
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await attempt(request, timeout: timeout, followsRedirects: policy.followsRedirects)
        } catch let error where policy.retriesStaleConnection && isStaleConnection(error) {
            do {
                (data, response) = try await attempt(
                    request, timeout: timeout, followsRedirects: policy.followsRedirects)
            } catch {
                throw transportFailure(error, endpoint: endpoint, module: module, retryable: replayable)
            }
        } catch {
            throw transportFailure(error, endpoint: endpoint, module: module, retryable: replayable)
        }

        guard let http = response as? HTTPURLResponse else {
            throw EngineFailure(
                module: module, kind: .recoverable, code: "bad-response",
                message: "\(endpoint) answered with a non-HTTP response")
        }
        return (data, http)
    }

    /// One attempt on a throwaway ephemeral session, raced against the wall-clock deadline.
    private static func attempt(
        _ request: URLRequest, timeout: Duration, followsRedirects: Bool
    ) async throws -> (Data, URLResponse) {
        let (request, configuration) = configuredAttempt(request, timeout: timeout)
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let delegate: (any URLSessionTaskDelegate)? = followsRedirects ? nil : RedirectRefusal()
        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask { try await session.data(for: request, delegate: delegate) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw DeadlineExceeded()
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw DeadlineExceeded() }
            return result
        }
    }

    /// The request and session configuration one attempt runs with: both idle timers set to the
    /// attempt's own deadline.
    ///
    /// `URLRequest.timeoutInterval` and `URLSessionConfiguration.timeoutIntervalForRequest` both
    /// default to 60 s and reset only when bytes arrive, so a non-streaming response that needs
    /// more than 60 s of server work fails with `URLError.timedOut` however long the wall-clock
    /// deadline is — and the stale-connection retry then spends a second 60 s on the same wait.
    /// Measured on this machine against a localhost server that answers after 65 s: two
    /// connections ~60 s apart and a failure at ~120 s under a 90 s deadline, and one connection
    /// answered at ~65 s with the timers raised. The wall-clock race still backstops a server
    /// that trickles bytes. The cost: a dead connection on a long-deadline request is detected at
    /// the deadline, not at 60 s.
    package static func configuredAttempt(
        _ request: URLRequest, timeout: Duration
    ) -> (URLRequest, URLSessionConfiguration) {
        let (seconds, attoseconds) = timeout.components
        let interval = Double(seconds) + Double(attoseconds) / 1_000_000_000_000_000_000
        var request = request
        request.timeoutInterval = interval
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = interval
        return (request, configuration)
    }

    /// The failure signature of a silently-dead pooled connection: no byte arrived before the
    /// deadline, URLSession's own idle timeout fired, or the transport reported the connection lost.
    /// Anything else — a refused connection, no route to host, cancellation — is not worth a second
    /// identical attempt.
    ///
    /// Ported as-is from viky-voice, deadline case included (`HTTPError.timedOut` there is this
    /// `DeadlineExceeded`). Note the cost that carries: on a slow uplink rather than a dead socket,
    /// a large upload that misses its deadline is re-sent in full, so the real worst case is *two*
    /// deadlines. Widening the signature is a behavior change L4 does not authorize — flagged rather
    /// than silently "fixed". Internal, not private, so the classification is directly testable.
    static func isStaleConnection(_ error: any Error) -> Bool {
        if Task.isCancelled { return false }
        switch error {
        case is DeadlineExceeded: return true
        case let url as URLError: return url.code == .timedOut || url.code == .networkConnectionLost
        default: return false
        }
    }

    private static func transportFailure(
        _ error: any Error, endpoint: String, module: ModuleKind, retryable: Bool?
    ) -> any Error {
        // Cancellation reaches here as `URLError.cancelled` or as the sleep's own
        // `CancellationError`; either way the turn was abandoned, not broken.
        if Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError {
            return CancellationError()
        }
        if error is DeadlineExceeded {
            return EngineFailure(
                module: module, kind: .recoverable, code: "\(module.rawValue)-timeout",
                message: "\(endpoint) did not answer in time — check the connection and try again",
                retryable: retryable)
        }
        let underlying = error as NSError
        return EngineFailure(
            module: module, kind: .recoverable, code: "network",
            message: "the request to \(endpoint) failed before a response arrived",
            underlying: "\(underlying.domain) \(underlying.code)", retryable: retryable)
    }

    // MARK: - Status → code

    /// Maps one non-2xx response onto the failure a consumer routes on.
    ///
    /// The code is `http-<status>` throughout — the app's error routing keys on the number
    /// (401/403 open the keys pane) and a named alias would only add a translation step. What this
    /// map adds is the *meaning* of the statuses an audio upload actually hits, so a provider added
    /// later inherits the wording instead of inventing its own:
    ///
    /// | status  | what it means for an upload                                                     |
    /// |---------|---------------------------------------------------------------------------------|
    /// | 401/403 | the key is missing, wrong, or not scoped for transcription                       |
    /// | 413     | the upload is over *this endpoint's* ceiling, which may be lower than ours       |
    /// | 415     | the container we sent is not one this endpoint decodes                           |
    /// | 429     | rate limited or out of quota; `Retry-After` seconds are appended when numeric    |
    /// | 5xx     | the provider is down or overloaded                                              |
    ///
    /// The provider's own message wins whenever the body carries one: it is more specific than
    /// anything this table can say, and Phase C shows it verbatim.
    ///
    /// The failure also carries the two facts a caller that retries needs, classified here because
    /// only here is the whole body in hand (the failure keeps a 300-character snippet):
    /// `retryAfterSeconds` from `Retry-After` (see ``retryAfterSeconds(_:now:)``), and `retryable`,
    /// which is `true` for 408, 429, 498, and 5xx and `false` for every other status — except a 429
    /// that carries a quota token (see ``quotaMarkers``). OpenAI's rate-limit guide says never to
    /// retry an `insufficient_quota` 429: it fails every attempt until someone pays. 498 is Groq's
    /// flex-tier "capacity exceeded", a transient refusal like a 503.
    static func failure(
        status: Int, body: Data, retryAfter: String?, endpoint: String, requestBytes: Int,
        module: ModuleKind, now: Date = Date()
    ) -> EngineFailure {
        // Redact before use, not just before logging: this message is shown in a notification and
        // persisted with the recording, and a provider error body can echo the caller's key
        // ("Incorrect API key provided: sk-…"). Mask it at the single point where it is created.
        // Order matters, and it is the shipped order: the provider's structured message, then the
        // raw body, and only then this table's canned text. A self-hosted server answering
        // `text/plain` has no JSON to parse but its words are still the most useful thing anyone
        // will see — substituting "the custom endpoint answered HTTP 400" for them loses the
        // diagnosis (viky-voice `HTTPClient.swift:98-103`).
        var message = Redaction.message(providerErrorMessage(from: body) ?? snippet(body) ?? "")

        if message.isEmpty {
            switch status {
            case 401, 403:
                message = "\(endpoint) rejected the API key (HTTP \(status))"
            case 413:
                message =
                    "\(endpoint) rejected a \(requestBytes)-byte upload as too large (HTTP 413) — "
                    + "its own ceiling is lower than the one this adapter enforces"
            case 415:
                message = "\(endpoint) does not decode the container this upload was sent in (HTTP 415)"
            case 429:
                message = "rate limited — try again shortly"
            case 500..<600:
                message = "\(endpoint) is having trouble (HTTP \(status))"
            default:
                message = "\(endpoint) answered HTTP \(status)"
            }
        }
        if status == 429 {
            // `Retry-After` is either a seconds count or an HTTP-date; only the numeric form renders
            // as seconds (a date would otherwise print as "…GMTs"). The body is still worth keeping:
            // a 429 can mean quota exhaustion, not just a transient rate limit.
            if let seconds = retryAfter.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                message += " (retry in \(seconds)s)"
            }
        }
        return EngineFailure(
            module: module, kind: .recoverable, code: "http-\(status)", message: message,
            underlying: snippet(body), retryAfterSeconds: retryAfterSeconds(retryAfter, now: now),
            retryable: isTransient(status: status, body: body))
    }

    /// Machine tokens that make a 429 a quota or spend refusal rather than a rate limit, matched
    /// lowercased against the whole body.
    ///
    /// Tokens, not words: ordinary rate-limit bodies say "billing" in their upsell text and URLs —
    /// OpenAI's RPM/TPM 429 ends "…adding a payment method to your account at
    /// https://platform.openai.com/account/billing", Groq's free-tier 429 says "Upgrade to Dev Tier
    /// today at https://console.groq.com/settings/billing" — and reading those as quota would end a
    /// whole take on one throttled part. `insufficient_quota` and its message "exceeded your
    /// current quota" are OpenAI's; `spend_limit` covers `enforced_spend_limit_reached` and the
    /// `*_spend_limit_exceeded` codes.
    private static let quotaMarkers = [
        "insufficient_quota", "quota_exceeded", "credit_balance", "spend_limit", "billing_hard_limit",
        "exceeded your current quota",
    ]

    /// Whether resending the request that got `status` may succeed. See ``failure(status:body:retryAfter:endpoint:requestBytes:module:now:)``.
    private static func isTransient(status: Int, body: Data) -> Bool {
        switch status {
        case 429:
            let text = String(decoding: body, as: UTF8.self).lowercased()
            return quotaMarkers.contains { text.contains($0) } == false
        case 408, 498, 500..<600:
            return true
        default:
            return false
        }
    }

    /// `Retry-After` in seconds: a non-negative seconds count (integer or decimal), or an RFC 1123
    /// HTTP-date measured from `now` (a date already past is 0). Anything else is `nil` — a header
    /// that cannot be read is not a wait worth guessing at. RFC 9110 §10.2.3 defines both forms.
    static func retryAfterSeconds(_ header: String?, now: Date) -> Double? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), value.isEmpty == false else { return nil }
        if value.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) {
            guard let seconds = Double(value), seconds.isFinite else { return nil }
            return seconds
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    // MARK: - Bodies that a 2xx is contracted to carry

    /// Decodes a JSON body a 2xx response promised, or names what came back instead.
    ///
    /// The guard, not the convenience, is the point: a captive portal, a corporate proxy, or a
    /// misrouted endpoint all answer **200** with HTML, and `try?`-ing the decode away turns that
    /// into an empty transcript or a silent utterance — a bug that looks like a broken microphone.
    /// The raw body's head rides along as `underlying`, because "it answered 2xx with the wrong
    /// shape" is unactionable without seeing the shape.
    ///
    /// - Parameters:
    ///   - source: names the endpoint in the message. Already-safe text: callers pass
    ///     ``Redaction/url(_:)``'d URLs or a plain provider name, so this does not redact again.
    ///   - expected: what the body was supposed to be, in the caller's own words — it lands as
    ///     "… answered 2xx with a body that is not `<expected>`".
    package static func decode<Body: Decodable>(
        _ type: Body.Type, from data: Data, module: ModuleKind, source: String, expected: String
    ) throws(EngineFailure) -> Body {
        guard let body = try? JSONDecoder().decode(type, from: data) else {
            throw EngineFailure(
                module: module, kind: .recoverable, code: "bad-response",
                message: "\(source) answered 2xx with a body that is not \(expected)",
                underlying: snippet(data))
        }
        return body
    }

    /// Whether a consumer *may* try a failure carrying `code` again later — rate limits and server
    /// faults, nothing else.
    ///
    /// Takes the code because that is what a consumer holds: `EngineFailure.code`. A single-request
    /// take never acts on this; one stale-connection retry is its only automatic retry (M8). The
    /// parts of a long take are retried on the failure's own `retryable`, which also reads the body
    /// (`STTSegmentedRun`). It is public because "is this worth retrying" is provider knowledge, and leaving it
    /// app-side is how two consumers grow two slightly different answers.
    public static func isRetryable(_ code: String) -> Bool {
        guard code.hasPrefix("http-"), let status = Int(code.dropFirst("http-".count)) else { return false }
        return status == 429 || (500..<600).contains(status)
    }

    // MARK: - Bodies

    /// Pulls a human-readable message out of a provider's JSON error body, in priority order:
    /// nested `error.message` → flat `message` → FastAPI/Pydantic `detail[]` joined `"field: msg"`
    /// → `error` as a bare string. `nil` when none match (including a top-level JSON array), so the
    /// caller falls back to the raw-body prefix.
    /// Extracts a provider's structured error message using the same priority as ``failure``.
    public static func providerErrorMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = root["error"] as? [String: Any], let message = error["message"] as? String { return message }
        if let message = root["message"] as? String { return message }
        if let detail = root["detail"] as? [[String: Any]] {
            let parts = detail.compactMap { item -> String? in
                guard let message = item["msg"] as? String else { return nil }
                if let location = item["loc"] as? [Any], let field = location.last { return "\(field): \(message)" }
                return message
            }
            if parts.isEmpty == false { return parts.joined(separator: "; ") }
        }
        if let error = root["error"] as? String { return error }
        return nil
    }

    /// The head of an error body, for the failure's `underlying`.
    ///
    /// Cut twice on purpose. The byte cut bounds an HTML proxy page that can run to tens of KB (4
    /// bytes per scalar is UTF-8's worst case, so the cut can never starve the character limit); the
    /// character cut after it is what keeps a multi-byte scalar straddling the byte boundary from
    /// leaving a replacement character in text a user will read.
    package static func snippet(_ data: Data, characterLimit: Int = 300) -> String? {
        guard data.isEmpty == false else { return nil }
        let byteLimit = characterLimit * 4
        var text = String(decoding: data.prefix(byteLimit), as: UTF8.self)
        while text.last == "\u{FFFD}" { text.removeLast() }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // The ellipsis tracks whether anything was actually dropped, by *either* cut. Keying it off
        // the character count alone hides the case where the byte cut already truncated the body
        // into exactly `characterLimit` characters — a silent cap, which is worse than no cap.
        let truncated = data.count > byteLimit || text.count > characterLimit
        if text.count > characterLimit { text = String(text.prefix(characterLimit)) }
        let redacted = Redaction.message(text)
        guard redacted.isEmpty == false else { return nil }
        return truncated ? redacted + "…" : redacted
    }

    // MARK: - Timeout

    /// Cloud deadline scaled to what is actually being uploaded: a 45 s floor (the historical flat
    /// deadline), +1 s per 100 KB, capped at 5 minutes. A compressed 10-minute take (~2.3 MB) gets
    /// ~68 s; only an uncompressed multi-hundred-MB outlier reaches the ceiling.
    ///
    /// This is the per-*attempt* deadline, not the turn's: a deadline miss is a stale-connection
    /// signature, so the worst case a consumer can observe is two of these back to back — 10 minutes
    /// at the ceiling. See ``isStaleConnection(_:)``.
    public static func timeout(forUploadBytes bytes: Int) -> Duration {
        .seconds(min(300, 45 + max(0, bytes) / 100_000))
    }

    /// The deadline for a request whose *body* is small and whose *response* is the large part —
    /// speech synthesis, where a few KB of text comes back as minutes of audio.
    ///
    /// Flat rather than scaled, because there is nothing on the request side worth scaling with:
    /// the input caps the TTS adapters enforce top out at 40 000 characters, which is under 40 KB
    /// on the wire — noise against ``timeout(forUploadBytes:)``'s 45-second floor. Scaling with the
    /// *response* is not possible: its size is unknown until it has arrived.
    ///
    /// 30 s is viky-voice's shipped `TTSClient.synthesisTimeout`, chosen there to stay bounded well
    /// under the client tool timeouts that call it (the MCP `speak` tool included) so a hung
    /// synthesis fails fast instead of stalling its caller.
    package static let flatTimeout = Duration.seconds(30)
}

/// Strips secrets before a string reaches a failure a consumer will log, notify, or persist.
///
/// Ported from viky-voice's `LogRedact`. Pure string functions, no state: applied at the single
/// point where a failure carrying an endpoint URL or a provider body is constructed, so there is no
/// path that produces an unredacted one.
public enum Redaction {

    /// Drops user-info, query, and fragment — kills a `?key=` parameter, any `user:pass@`
    /// credential, and a token smuggled in the fragment. Scheme/host/path (the diagnostic part)
    /// survive. Input that is not a URL comes back percent-encoded rather than unchanged
    /// (`URLComponents` accepts almost anything); harmless, since every caller passes a real URL.
    public static func url(_ raw: String) -> String {
        guard var components = URLComponents(string: raw) else { return raw }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? raw
    }

    /// Masks secret-bearing header values (`Authorization: Bearer …`, `xi-api-key`, `x-api-key`,
    /// `x-goog-api-key`) and standalone `sk-`/`gsk_`/`xai-`/`AIza` tokens to `***`, keeping the
    /// surrounding label so the line stays readable. Applied to provider response bodies too — an
    /// echoed key must be masked even there.
    /// Masks credential-bearing headers, URLs, and provider keys before a message is shown or saved.
    public static func message(_ raw: String) -> String {
        var text = raw
        // "Authorization: <token>" / "Authorization: Bearer <token>" and the JSON-rendered
        // `"Authorization": "Bearer <token>"` form → keep the label (and the scheme), mask the token.
        // The `"?` absorbs the quote a JSON encoder places after the name and before the value.
        //
        // `basic` is listed alongside `bearer` because the alternative is worse than not matching at
        // all: without it the token run stops at the space and masks the *word* "Basic", leaving the
        // base64 `user:password` behind a label that now reads as though it had been redacted.
        // `%` is in the token run for the same class of reason — a percent-encoded header value
        // (`authorization=Bearer%20sk-…`) otherwise ends the run at the `%`, and the key that follows
        // is not preceded by a word boundary, so the standalone `sk-` rule below does not catch it
        // either.
        text = mask(
            text, #"(authorization"?\s*[:=]\s*"?)((?:bearer|basic)\s+)?[A-Za-z0-9._~+/=%-]+"#,
            with: "$1$2***")
        text = mask(text, #"((?:xi-api-key|x-api-key|x-goog-api-key)"?\s*[:=]\s*"?)[A-Za-z0-9._~+/=-]+"#, with: "$1***")
        // Standalone secret keys, wherever they appear. Length-bounded so ordinary transcript words
        // (`gsk`, `xai`, a bare `sk-`) are not clobbered.
        text = mask(text, #"\bsk-[A-Za-z0-9._-]{6,}"#, with: "***")
        text = mask(text, #"\bgsk_[A-Za-z0-9]{20,}"#, with: "***")
        text = mask(text, #"\bxai-[A-Za-z0-9]{20,}"#, with: "***")
        // Google's own keys, which travel in a `?key=` query far more often than in a header — so a
        // body that echoes the request URL carries one where no header rule can see it. `AIza` plus
        // 35 characters is the documented shape; the bound keeps it off ordinary words.
        text = mask(text, #"\bAIza[A-Za-z0-9_-]{20,}"#, with: "***")
        return text
    }

    private static func mask(_ text: String, _ pattern: String, with template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        return expression.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
