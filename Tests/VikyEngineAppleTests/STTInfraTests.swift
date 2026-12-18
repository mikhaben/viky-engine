import AVFoundation
import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleCloudSTT
@testable import VikyEngineAppleFluidSTT
@testable import VikyEngineAppleSTTSupport
@testable import VikyEngineAppleSupport
@testable import VikyEngineAppleWhisperSTT

/// The STT infrastructure the adapters share: hints, the prompt composer, the HTTP layer's pure
/// decisions, the upload preparer, the wire descriptors, and the single-entry cache.
///
/// Nothing here reaches the network or loads a model. Everything that *would* is either a pure
/// function or takes an injected stand-in.
struct STTInfraTests {

    // MARK: - Composer: ordering

    /// Primer → context → terms. The order is the whole point: a Whisper-style prompt weights later
    /// tokens more, so the user's vocabulary has to be last.
    @Test func theComposerPutsThePrimerFirstAndTheTermsLast() throws {
        let hints = STTHints(language: "en", context: "A design review.", terms: ["SwiftUI", "Voxtral"])
        let prompt = try #require(STTPromptComposer.compose(hints, includingTerms: true, characterLimit: nil))

        #expect(prompt == "Hello there, how's your day going so far? A design review. SwiftUI, Voxtral")
    }

    /// A primer alone *is* the whole prompt — a fixed greeting the user never wrote, conditioning
    /// every take's punctuation and register on it.
    @Test func thePrimerIsOmittedWhenItWouldBeTheEntirePrompt() {
        #expect(STTPromptComposer.compose(STTHints(language: "en"), includingTerms: true, characterLimit: nil) == nil)
    }

    @Test func anUnknownOrAbsentLanguageContributesNoPrimer() throws {
        let noLanguage = try #require(
            STTPromptComposer.compose(STTHints(context: "Notes."), includingTerms: true, characterLimit: nil))
        #expect(noLanguage == "Notes.")

        let unknown = try #require(
            STTPromptComposer.compose(
                STTHints(language: "xx", context: "Notes."), includingTerms: true, characterLimit: nil))
        #expect(unknown == "Notes.")
    }

    /// Providers with their own vocabulary channel must not also get the terms in the prompt.
    @Test func termsAreLeftOutWhenTheProviderCarriesThemSeparately() throws {
        let hints = STTHints(language: "en", context: "A design review.", terms: ["SwiftUI"])
        let prompt = try #require(STTPromptComposer.compose(hints, includingTerms: false, characterLimit: nil))

        #expect(prompt.contains("SwiftUI") == false)
        #expect(prompt.hasSuffix("A design review."))
    }

    // MARK: - Composer: head trim (M4)

    @Test func theTrimDropsTheHeadAndResumesAtATermBoundary() {
        let text = "alpha, bravo, charlie, delta, echo"
        let trimmed = STTPromptComposer.trimmedFromHead(text, to: 20)

        #expect(trimmed.count <= 20)
        #expect(text.hasSuffix(trimmed))
        // Starts on a whole term, not mid-word, and keeps the tail — which is where the vocabulary is.
        #expect(trimmed == "charlie, delta, echo")
    }

    @Test func theTrimResumesAtAWordBoundaryWhenThereAreNoTerms() {
        let trimmed = STTPromptComposer.trimmedFromHead("one two three four five", to: 12)

        // The 12-character tail is "ee four five", which starts mid-word; the first word boundary
        // inside it is what the prompt resumes at.
        #expect(trimmed == "four five")
    }

    /// One unbroken run longer than the cap: a hard cut is the only cut available, and it must not
    /// return more than the cap.
    @Test func theTrimHardCutsAnUnbrokenRun() {
        let trimmed = STTPromptComposer.trimmedFromHead(String(repeating: "x", count: 50), to: 10)
        #expect(trimmed == String(repeating: "x", count: 10))
    }

    /// The window's *only* boundary can be its last character — an unbroken run closed with
    /// punctuation, which is what a long identifier, a URL, or a CJK sentence looks like at the cap.
    /// Advancing past it consumes the whole window, and an empty trim is not a trim: `compose`
    /// turns it into no prompt at all, so the cap that exists to preserve the user's vocabulary
    /// would be the thing that silently threw it away.
    @Test func theTrimHardCutsRatherThanReturningNothing() throws {
        #expect(STTPromptComposer.trimmedFromHead(String(repeating: "a", count: 20) + ",", to: 5) == "aaaa,")

        let hints = STTHints(language: "ja", context: String(repeating: "設", count: 20) + "。", terms: [])
        let prompt = try #require(STTPromptComposer.compose(hints, includingTerms: true, characterLimit: 5))
        #expect(prompt == "設設設設。")
    }

    @Test func theComposerAppliesTheDescriptorsCap() throws {
        let hints = STTHints(
            language: "en", context: String(repeating: "background ", count: 200), terms: ["Voxtral", "Parakeet"])
        let prompt = try #require(STTPromptComposer.compose(hints, includingTerms: true, characterLimit: 60))

        #expect(prompt.count <= 60)
        #expect(prompt.hasSuffix("Voxtral, Parakeet"))
        #expect(prompt.contains("Hello there") == false)  // the primer is the first thing to go
    }

    // MARK: - Keyterm hygiene (M6)

    @Test func keytermHygieneDropsOverlongAndOverwordyTerms() {
        let terms = [
            "SwiftUI",
            String(repeating: "a", count: 51),
            "one two three four five",  // exactly five words: kept
            "one two three four five six",  // six: dropped
        ]
        #expect(STTPromptComposer.keyterms(terms) == ["SwiftUI", "one two three four five"])
    }

    @Test(arguments: ["a<b", "a>b", "a{b", "a}b", "a[b", "a]b", #"a\b"#])
    func keytermHygieneRejectsTheReservedCharacters(term: String) {
        #expect(STTPromptComposer.keyterms(["keep", term]) == ["keep"])
    }

    /// Case-insensitive dedupe, keeping the *first* casing: the user typed `SwiftUI` for a reason.
    @Test func keytermHygieneDedupesCaseInsensitivelyKeepingTheFirstCasing() {
        #expect(STTPromptComposer.keyterms(["SwiftUI", "swiftui", "SWIFTUI", "Combine"]) == ["SwiftUI", "Combine"])
    }

    /// CJK has no ASCII spaces or commas, so an ASCII-only boundary set would send every trim in
    /// those scripts down the hard-cut path.
    @Test func theTrimFindsBoundariesInScriptsWithoutASCIISpaces() {
        let japanese = "設計レビュー、音声認識、話者分離、書き起こし"
        let trimmed = STTPromptComposer.trimmedFromHead(japanese, to: 12)

        #expect(trimmed.count <= 12)
        #expect(japanese.hasSuffix(trimmed))
        #expect(trimmed == "話者分離、書き起こし")  // resumed at the ideographic comma, not mid-word
    }

    @Test func keytermHygieneCapsAtOneHundredByDefault() {
        let terms = (1...150).map { "term\($0)" }
        let kept = STTPromptComposer.keyterms(terms)

        #expect(kept.count == 100)
        #expect(kept.last == "term100")
        #expect(STTPromptComposer.keyterms(terms, limit: 5).count == 5)
    }

    // MARK: - HTTP: timeout scaling

    @Test(arguments: [(0, 45), (100_000, 46), (2_300_000, 68), (1_000_000_000, 300), (-5, 45)])
    func theUploadDeadlineScalesWithTheBytesAndStopsAtFiveMinutes(bytes: Int, seconds: Int) {
        #expect(STTHTTP.timeout(forUploadBytes: bytes) == .seconds(seconds))
    }

    // MARK: - HTTP: provider error extraction

    @Test func theProviderMessageIsPulledFromEveryShapeTheseAPIsUse() throws {
        func message(_ json: String) -> String? {
            STTHTTP.providerErrorMessage(from: Data(json.utf8))
        }
        #expect(message(#"{"error":{"message":"Incorrect API key"}}"#) == "Incorrect API key")
        #expect(message(#"{"message":"quota exceeded"}"#) == "quota exceeded")
        #expect(message(#"{"error":"bad request"}"#) == "bad request")
        // FastAPI/Pydantic — the shape a self-hosted OpenAI-compatible server returns.
        #expect(
            message(#"{"detail":[{"loc":["body","file"],"msg":"field required"}]}"#) == "file: field required")
        // A top-level array has no message; the caller falls back to the raw-body prefix.
        #expect(message("[1,2,3]") == nil)
        #expect(message("<html>502 Bad Gateway</html>") == nil)
    }

    // MARK: - HTTP: status → code map (M8)

    @Test(arguments: [401, 403, 413, 415, 429, 500, 503, 418])
    func everyStatusBecomesAnHTTPCodedRecoverableFailure(status: Int) {
        let failure = STTHTTP.failure(
            status: status, body: Data(), retryAfter: nil, endpoint: "https://api.example.com/v1",
            requestBytes: 1_024, module: .stt)

        #expect(failure.code == "http-\(status)")
        #expect(failure.kind == .recoverable)
        #expect(failure.module == .stt)
        #expect(failure.message.isEmpty == false)
    }

    /// 413 has to name the number it hit — a bare "too large" is a bug report nobody can act on.
    @Test func aRejectedUploadNamesItsOwnSize() {
        let failure = STTHTTP.failure(
            status: 413, body: Data(), retryAfter: nil, endpoint: "https://api.groq.com/openai/v1",
            requestBytes: 26_214_400, module: .stt)

        #expect(failure.message.contains("26214400"))
    }

    @Test func aRateLimitAppendsOnlyANumericRetryAfter() {
        let numeric = STTHTTP.failure(
            status: 429, body: Data(), retryAfter: " 30 ", endpoint: "e", requestBytes: 0, module: .stt)
        #expect(numeric.message.contains("(retry in 30s)"))

        // An HTTP-date `Retry-After` is legal and must not render as "…GMTs".
        let date = STTHTTP.failure(
            status: 429, body: Data(), retryAfter: "Wed, 21 Oct 2026 07:28:00 GMT", endpoint: "e", requestBytes: 0,
            module: .stt)
        #expect(date.message.contains("retry in") == false)
    }

    @Test func theProvidersOwnMessageWinsOverTheGenericOne() {
        let body = Data(#"{"error":{"message":"model `whisper-x` does not exist"}}"#.utf8)
        let failure = STTHTTP.failure(
            status: 404, body: body, retryAfter: nil, endpoint: "e", requestBytes: 0, module: .stt)

        #expect(failure.message == "model `whisper-x` does not exist")
    }

    @Test func onlyRateLimitsAndServerFaultsAreWorthRetryingLater() {
        #expect(STTHTTP.isRetryable("http-429"))
        #expect(STTHTTP.isRetryable("http-503"))
        #expect(STTHTTP.isRetryable("http-401") == false)
        #expect(STTHTTP.isRetryable("http-413") == false)
        // Not every failure is an HTTP one, and none of the others are the engine's to classify.
        #expect(STTHTTP.isRetryable("network") == false)
        #expect(STTHTTP.isRetryable("stt-timeout") == false)
        #expect(STTHTTP.isRetryable("http-nonsense") == false)
    }

    // MARK: - HTTP: retry classification

    @Test func retryAfterIsReadAsSecondsOrAsAnHTTPDate() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-10-21T07:26:00Z"))
        func seconds(_ header: String?) -> Double? {
            STTHTTP.failure(
                status: 429, body: Data(), retryAfter: header, endpoint: "e", requestBytes: 0, module: .stt,
                now: now
            ).retryAfterSeconds
        }
        #expect(seconds("7") == 7)
        #expect(seconds(" 1.5 ") == 1.5)
        #expect(seconds("Wed, 21 Oct 2026 07:28:00 GMT") == 120)
        // A date already past is a wait of nothing, not a negative one.
        #expect(seconds("Wed, 21 Oct 2026 07:20:00 GMT") == 0)
        #expect(seconds("garbage") == nil)
        #expect(seconds("-5") == nil)
        #expect(seconds(nil) == nil)
        // Any status carries it, not only 429.
        let unavailable = STTHTTP.failure(
            status: 503, body: Data(), retryAfter: "30", endpoint: "e", requestBytes: 0, module: .stt)
        #expect(unavailable.retryAfterSeconds == 30)
    }

    @Test(arguments: [
        (408, true), (429, true), (498, true), (500, true), (503, true), (599, true),
        (400, false), (401, false), (403, false), (404, false), (413, false), (415, false),
    ])
    func transientStatusesAreRetryableAndTheRestAreNot(status: Int, retryable: Bool) {
        let failure = STTHTTP.failure(
            status: status, body: Data(), retryAfter: nil, endpoint: "e", requestBytes: 0, module: .stt)
        #expect(failure.retryable == retryable)
    }

    @Test func aRateLimit429IsRetryable() {
        let body = Data(#"{"error":{"message":"Rate limit reached","type":"requests"}}"#.utf8)
        let failure = STTHTTP.failure(
            status: 429, body: body, retryAfter: nil, endpoint: "e", requestBytes: 0, module: .stt)
        #expect(failure.retryable == true)
    }

    /// Ordinary rate limits mention billing in upsell text and URLs; only a quota token makes a 429
    /// final, or one throttled part would end the whole take.
    @Test(arguments: [
        #"{"error":{"message":"Rate limit reached for gpt-transcribe in organization org-x on requests per min (RPM): Limit 500, Used 500, Requested 1. Please try again in 120ms. Visit https://platform.openai.com/account/rate-limits to learn more. You can increase your rate limit by adding a payment method to your account at https://platform.openai.com/account/billing.","type":"requests","param":null,"code":"rate_limit_exceeded"}}"#,
        #"{"error":{"message":"Rate limit reached for model `whisper-large-v3` in organization `org_x` service tier `on_demand` on audio seconds per hour (ASPH): Limit 7200, Used 7100, Requested 600. Please try again in 50s. Need more tokens? Upgrade to Dev Tier today at https://console.groq.com/settings/billing","type":"audio_seconds","code":"rate_limit_exceeded"}}"#,
    ])
    func aRateLimit429ThatMentionsBillingIsStillRetryable(body: String) {
        let failure = STTHTTP.failure(
            status: 429, body: Data(body.utf8), retryAfter: nil, endpoint: "e", requestBytes: 0, module: .stt)
        #expect(failure.retryable == true)
    }

    @Test(arguments: [
        #"{"error":{"message":"You exceeded your current quota, please check your plan and billing details.","type":"insufficient_quota","code":"insufficient_quota"}}"#,
        #"{"type":"error","error":{"type":"rate_limit_error","message":"Your workspace spend limit has been reached.","error_code":"enforced_spend_limit_reached"}}"#,
    ])
    func aQuota429IsNotRetryable(body: String) {
        let failure = STTHTTP.failure(
            status: 429, body: Data(body.utf8), retryAfter: nil, endpoint: "e", requestBytes: 0, module: .stt)
        #expect(failure.retryable == false)
    }

    /// The quota marker sits past the 300-character snippet and outside the message, so only a
    /// classification that reads the whole body sees it.
    @Test func aQuota429IsNotRetryableEvenWhenOnlyTheFullBodySaysSo() {
        let padding = String(repeating: "x", count: 400)
        let body = Data(
            #"{"error":{"message":"Request failed","detail":"\#(padding)","code":"insufficient_quota"}}"#.utf8)
        let failure = STTHTTP.failure(
            status: 429, body: body, retryAfter: nil, endpoint: "e", requestBytes: 0, module: .stt)
        #expect(failure.message.contains("quota") == false)
        #expect(failure.underlying?.contains("quota") == false)
        #expect(failure.retryable == false)
    }

    // MARK: - HTTP: attempt configuration

    /// Both idle timers default to 60 s and each alone cuts a slow response short, so both must
    /// carry the attempt's deadline.
    @Test func anAttemptsIdleTimersFollowItsDeadline() throws {
        let request = URLRequest(url: try #require(URL(string: "https://api.example.com/v1/audio/transcriptions")))
        let (configured, configuration) = STTHTTP.configuredAttempt(request, timeout: .seconds(237))
        #expect(configured.timeoutInterval == 237)
        #expect(configuration.timeoutIntervalForRequest == 237)
        #expect(configured.url == request.url)

        let (_, fractional) = STTHTTP.configuredAttempt(request, timeout: .milliseconds(1_500))
        #expect(fractional.timeoutIntervalForRequest == 1.5)
    }

    // MARK: - HTTP: the real transport

    /// The one path that cannot be stubbed: a request that never reaches a server must still leave
    /// as a coded `EngineFailure`, never as a raw `URLError`. Loopback to a port nothing listens on,
    /// with a short deadline so a sandbox that blackholes instead of refusing cannot stall the suite.
    @Test func aRequestThatNeverLandsBecomesACodedFailure() async throws {
        let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:1/v1/audio/transcriptions")))
        do {
            _ = try await STTHTTP.send(request, timeout: .milliseconds(200), module: .stt)
            Issue.record("a request to a closed port returned a body")
        } catch let failure as EngineFailure {
            #expect(["network", "stt-timeout"].contains(failure.code))
            #expect(failure.kind == .recoverable)
            #expect(failure.module == .stt)
        }
    }

    // MARK: - HTTP: redaction and snippets

    /// An error body that echoes the caller's key is the exact case this exists for.
    @Test func anEchoedKeyIsMaskedInTheFailureItself() throws {
        let body = Data(#"{"error":{"message":"Incorrect API key provided: sk-abc123456789xyz"}}"#.utf8)
        let failure = STTHTTP.failure(
            status: 401, body: body, retryAfter: nil, endpoint: "e", requestBytes: 0, module: .stt)

        #expect(failure.message.contains("sk-abc123456789xyz") == false)
        #expect(failure.message.contains("***"))
        #expect(try #require(failure.underlying).contains("sk-abc123456789xyz") == false)
    }

    /// The three shapes a header rule gets wrong if it assumes `Bearer` and an unencoded value.
    ///
    /// `Basic` is the worst of them: without the scheme in the pattern the token run stops at the
    /// space, so the mask lands on the *word* "Basic" and the base64 `user:password` survives behind
    /// a label that now reads as though it had been redacted. A percent-encoded value ends the run
    /// at the `%`, and what follows (`%20sk-…`) has no word boundary in front of it, so the
    /// standalone `sk-` rule cannot fire either. Google's key travels in a `?key=` query far more
    /// often than in a header, so a body echoing the request URL carries one past every header rule.
    @Test func theOtherShapesAnEchoedCredentialArrivesIn() {
        #expect(Redaction.message("Authorization: Basic dXNlcjpwYXNzd29yZA==") == "Authorization: Basic ***")
        #expect(Redaction.message("authorization=Bearer%20sk-abcdefghijklmnop") == "authorization=***")
        #expect(Redaction.message("GET /v1?key=AIzaSyD-1234567890abcdefghijklmnopqrs 403") == "GET /v1?key=*** 403")
        // And still not clobbering ordinary words that merely contain the same letters.
        #expect(Redaction.message("the task-forces met") == "the task-forces met")
    }

    @Test func aURLsCredentialsNeverReachAFailure() {
        #expect(Redaction.url("https://user:pass@host/v1/x?key=secret") == "https://host/v1/x")
        #expect(
            Redaction.url("https://api.groq.com/openai/v1/audio/transcriptions#tok")
                == "https://api.groq.com/openai/v1/audio/transcriptions")
        #expect(Redaction.url("https://api.example.com/v1") == "https://api.example.com/v1")
    }

    /// The byte cut can land mid-scalar; the character cut after it is what keeps a replacement
    /// character out of text a user reads.
    ///
    /// The body has to be *mixed*-width to test anything: a uniform 2- or 4-byte body puts the
    /// 1200-byte cut on a scalar boundary every time, so the repair path never runs. 1 199 ASCII
    /// bytes followed by a 4-byte emoji guarantees the cut lands inside that emoji.
    @Test func theBodySnippetIsUTF8SafeAndBounded() throws {
        let straddling = String(repeating: "a", count: 1_199) + "🎧" + String(repeating: "b", count: 100)
        let repaired = try #require(STTHTTP.snippet(Data(straddling.utf8)))

        #expect(repaired.contains("\u{FFFD}") == false)
        #expect(repaired.hasSuffix("…"))
        #expect(repaired.count == 301)  // 300 characters plus the ellipsis

        #expect(STTHTTP.snippet(Data()) == nil)
        #expect(STTHTTP.snippet(Data("   \n ".utf8)) == nil)
        // Short enough to survive whole: no marker, because nothing was dropped.
        #expect(STTHTTP.snippet(Data("upstream refused".utf8)) == "upstream refused")
    }

    /// A body of 4-byte scalars is exactly 300 characters after the byte cut, so a marker keyed on
    /// the character count alone would silently drop the rest.
    @Test func aSnippetTruncatedByTheByteCutStillSaysSo() throws {
        let emoji = String(repeating: "🎧", count: 1_000)  // 4 000 bytes, 1 000 characters
        let snippet = try #require(STTHTTP.snippet(Data(emoji.utf8)))

        #expect(snippet.hasSuffix("…"))
    }

    /// A `text/plain` error from a self-hosted server has no JSON to parse, and its own words are
    /// still the most useful thing anyone will see.
    @Test func aNonJSONErrorBodyIsShownRatherThanReplacedWithCannedText() {
        let failure = STTHTTP.failure(
            status: 400, body: Data("model 'whisper-x' is not loaded".utf8), retryAfter: nil,
            endpoint: "http://localhost:8080/v1", requestBytes: 0, module: .stt)

        #expect(failure.message == "model 'whisper-x' is not loaded")
    }

    /// Only a genuinely dead socket earns the one automatic retry. The deadline case is ported
    /// behavior and costs a second full deadline — see the note on `isStaleConnection`.
    @Test func onlyADeadSocketSignatureEarnsTheRetry() {
        struct Other: Error {}
        #expect(STTHTTP.isStaleConnection(URLError(.timedOut)))
        #expect(STTHTTP.isStaleConnection(URLError(.networkConnectionLost)))
        #expect(STTHTTP.isStaleConnection(URLError(.cannotConnectToHost)) == false)
        #expect(STTHTTP.isStaleConnection(URLError(.notConnectedToInternet)) == false)
        #expect(STTHTTP.isStaleConnection(CancellationError()) == false)
        #expect(STTHTTP.isStaleConnection(Other()) == false)
    }

    // MARK: - Upload preparation (L5/M5)

    @Test func aShortTakeShipsAsWAV() async throws {
        let payload = try await STTUpload.prepare(
            samples: tone(seconds: 1), sampleRate: 16_000, byteCeiling: nil, provider: "test")

        #expect(payload.filename == "audio.wav")
        #expect(payload.mimeType == "audio/wav")
        #expect(payload.data.prefix(4) == Data("RIFF".utf8))
    }

    /// Past both thresholds the encode pays for itself — and the label follows the bytes.
    @Test func aLongTakeShipsAsAACAndGetsSmaller() async throws {
        let samples = tone(seconds: 8)
        let payload = try await STTUpload.prepare(
            samples: samples, sampleRate: 16_000, byteCeiling: nil, provider: "test")

        #expect(payload.filename == "audio.m4a")
        #expect(payload.mimeType == "audio/m4a")
        #expect(payload.data.count < samples.count * 2)
        // `ftyp` at offset 4 is the ISO base-media (m4a) signature.
        #expect(payload.data.dropFirst(4).prefix(4) == Data("ftyp".utf8))
    }

    /// The converter pump is hand-rolled, and the bugs it can have — a silently truncated take, a
    /// resample that never happened — are invisible to a size or signature check. Decode it back
    /// and count the frames. Fed at 44.1 kHz so the resample to 16 kHz is actually exercised.
    @Test func theAACUploadResamplesTo16kHzAndKeepsTheWholeTake() async throws {
        let payload = try await STTUpload.prepare(
            samples: tone(seconds: 8, sampleRate: 44_100), sampleRate: 44_100, byteCeiling: nil,
            provider: "test")
        #expect(payload.mimeType == "audio/m4a")

        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try payload.data.write(to: url)

        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 16_000)
        #expect(file.fileFormat.channelCount == 1)
        // AAC pads with encoder delay/priming, so the decoded length is close but not exact.
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        #expect(abs(seconds - 8) < 0.25)
    }

    /// Both floors have to clear, and the byte one is what actually binds: 5 s of 16 kHz mono is
    /// 160 044 WAV bytes, comfortably under 200 KB, so nothing compresses until 102 378 samples —
    /// 6.4 s. Pinned at the byte because "5 seconds" is the number a reader assumes is the trigger.
    @Test func theCompressionFloorNeedsBothThresholdsAndBindsToTheByte() async throws {
        func filename(samples: Int) async throws -> String {
            try await STTUpload.prepare(
                samples: tone(seconds: Double(samples) / 16_000), sampleRate: 16_000, byteCeiling: nil,
                provider: "test"
            ).filename
        }
        // 44-byte header + 2 bytes a sample: 102 378 samples is the first take of exactly 200 KB.
        #expect(try await filename(samples: 102_377) == "audio.wav")
        #expect(try await filename(samples: 102_378) == "audio.m4a")
        // Exactly 5.000 s clears the seconds floor and misses the byte floor, so it still ships raw.
        #expect(try await filename(samples: 80_000) == "audio.wav")
    }

    /// "Files up to 25 MB" means 25 MB is accepted. The ceiling rejects what is *over* it — an
    /// off-by-one here refuses a take the endpoint would have taken.
    @Test func anUploadExactlyAtTheCeilingIsAccepted() async throws {
        let samples = tone(seconds: 0.1)
        let bytes = 44 + 2 * samples.count
        let payload = try await STTUpload.prepare(
            samples: samples, sampleRate: 16_000, byteCeiling: bytes, provider: "P")
        #expect(payload.data.count == bytes)

        await #expect(throws: EngineFailure.self) {
            try await STTUpload.prepare(
                samples: samples, sampleRate: 16_000, byteCeiling: bytes - 1, provider: "P")
        }
    }

    @Test func theCeilingFailureNamesBothTheLimitAndTheActualSize() async throws {
        await #expect(throws: EngineFailure.self) {
            try await STTUpload.prepare(
                samples: tone(seconds: 1), sampleRate: 16_000, byteCeiling: 1_000, provider: "Groq")
        }
        do {
            _ = try await STTUpload.prepare(
                samples: tone(seconds: 1), sampleRate: 16_000, byteCeiling: 1_000, provider: "Groq")
        } catch {
            #expect(error.code == "stt-upload-too-large")
            #expect(error.message.contains("1000"))
            #expect(error.message.contains("32044"))  // 16 000 frames × 2 bytes + a 44-byte header
            #expect(error.message.contains("Groq"))
        }
    }

    @Test func anEndpointWithNoDocumentedCeilingRejectsNothing() async throws {
        let payload = try await STTUpload.prepare(
            samples: tone(seconds: 1), sampleRate: 16_000, byteCeiling: nil, provider: "custom")
        #expect(payload.data.isEmpty == false)
    }

    /// E2 — the consumer's "Compress uploads" toggle. `false` ships WAV whatever the size, and the
    /// label has to follow the bytes or a strict endpoint 400s on the mismatch.
    @Test func compressFalseShipsWAVEvenPastBothThresholds() async throws {
        let samples = tone(seconds: 8)  // past 5 s and past 200 KB — the compressed path's trigger
        let compressed = try await STTUpload.prepare(
            samples: samples, sampleRate: 16_000, byteCeiling: nil, provider: "test", compress: true)
        let raw = try await STTUpload.prepare(
            samples: samples, sampleRate: 16_000, byteCeiling: nil, provider: "test", compress: false)

        #expect(compressed.filename == "audio.m4a")
        #expect(raw.filename == "audio.wav")
        #expect(raw.mimeType == "audio/wav")
        #expect(raw.data.prefix(4) == Data("RIFF".utf8))
        #expect(raw.data.count > compressed.data.count)
        // The default is the compressing one — `false` has to be asked for.
        let defaulted = try await STTUpload.prepare(
            samples: samples, sampleRate: 16_000, byteCeiling: nil, provider: "test")
        #expect(defaulted.filename == "audio.m4a")
    }

    /// Below the thresholds the flag changes nothing: WAV was already the answer.
    @Test func compressFalseIsANoOpForAShortTake() async throws {
        let payload = try await STTUpload.prepare(
            samples: tone(seconds: 1), sampleRate: 16_000, byteCeiling: nil, provider: "test", compress: false)
        #expect(payload.filename == "audio.wav")
    }

    /// M6's raw-PCM path: no container at all, so no RIFF header and exactly two bytes per sample.
    @Test func thePCMPayloadIsHeaderlessSamplesAndNothingElse() throws {
        let samples = tone(seconds: 1)
        let payload = try STTUpload.pcm16(
            samples: samples, sampleRate: 16_000, byteCeiling: nil, provider: "ElevenLabs")

        #expect(payload.filename == "audio.pcm")
        #expect(payload.mimeType == "application/octet-stream")
        #expect(payload.data.count == samples.count * 2)
        #expect(payload.data.prefix(4) != Data("RIFF".utf8))
        // The WAV of the same take is this payload plus the 44-byte canonical header.
        #expect(WAVCodec.wavData(from: samples, sampleRate: 16_000).count == payload.data.count + 44)
    }

    @Test func thePCMPayloadEnforcesTheCeilingToo() throws {
        #expect(throws: EngineFailure.self) {
            try STTUpload.pcm16(
                samples: tone(seconds: 1), sampleRate: 16_000, byteCeiling: 1_000, provider: "ElevenLabs")
        }
    }

    // MARK: - Key probes (M9)

    /// Only a definitive 401 rejects a metadata GET. A 403 must not: a key scoped to the
    /// transcription endpoint alone legitimately lacks catalogue access, and blocking there fails
    /// exactly the users who minted the safer key.
    @Test(arguments: [
        (200, Data(#"{"data":[]}"#.utf8), "valid"),
        (200, Data("<html>login</html>".utf8), "unreachable"),
        (204, Data(), "unreachable"),
        (401, Data(), "invalid"),
        (403, Data(), "unreachable"), (404, Data(), "unreachable"),
        (429, Data(), "unreachable"), (500, Data(), "unreachable"),
    ])
    func theMetadataProbeRequiresAJSONBody(
        status: Int, body: Data, expected: String
    ) {
        #expect(name(APIKeyProbe.metadataVerdict(status: status, body: body, provider: "Groq")) == expected)
    }

    @Test func metadataProbeRefusesPlainHTTP() throws {
        let url = try #require(URL(string: "http://box.local/v1/models"))
        let verdict = APIKeyProbe.insecureEndpointRefusal(url, provider: "Groq")
        guard case .unreachable? = verdict else {
            Issue.record("metadata probes must refuse non-loopback HTTP")
            return
        }
    }

    /// The junk-audio probe's success set: the endpoint *rejecting the body* is proof it accepted
    /// the caller first (M9). 403 does reject here — this probe hits the transcriptions endpoint
    /// itself, so "forbidden" means this key cannot do the thing it is about to be asked to do.
    @Test(arguments: [
        (200, "valid"), (400, "valid"), (415, "valid"), (422, "valid"),
        (401, "invalid"), (403, "invalid"),
        (404, "unreachable"), (500, "unreachable"), (503, "unreachable"),
    ])
    func theJunkAudioProbeReadsARejectedBodyAsAnAcceptedKey(status: Int, expected: String) throws {
        let endpoint = try #require(URL(string: "https://box.local/v1/audio/transcriptions"))
        let verdict = APIKeyProbe.junkAudioVerdict(
            status: status, body: Data(), provider: "the custom endpoint", endpoint: endpoint)
        #expect(name(verdict) == expected)
    }

    /// A 404 is the commonest custom-endpoint mistake and it is a *URL* problem — saying "bad key"
    /// would send the user to re-paste a key that was fine.
    @Test func aMissingEndpointSaysWrongURLNotWrongKey() throws {
        let endpoint = try #require(URL(string: "https://box.local/v1/audio/transcriptions"))
        let verdict = APIKeyProbe.junkAudioVerdict(
            status: 404, body: Data(), provider: "the custom endpoint", endpoint: endpoint)

        guard case .unreachable(let message) = verdict else {
            Issue.record("a 404 was read as a statement about the key: \(verdict)")
            return
        }
        #expect(message.contains("wrong URL"))
        #expect(message.contains("box.local"))
    }

    /// The provider's own words survive into the verdict, and a key echoed in the body does not.
    @Test func aRejectionCarriesTheProvidersMessageWithAnyEchoedKeyMasked() {
        let body = Data(#"{"error":{"message":"Incorrect API key provided: sk-abc123456789xyz"}}"#.utf8)
        guard case .invalid(let message) = APIKeyProbe.metadataVerdict(status: 401, body: body, provider: "OpenAI")
        else {
            Issue.record("a 401 was not read as a rejection")
            return
        }
        #expect(message.contains("Incorrect API key provided"))
        #expect(message.contains("sk-abc123456789xyz") == false)
    }

    /// An offline machine has no opinion about a key — every transport outcome is `unreachable`.
    @Test func aProbeThatNeverLandsIsUnreachableNotInvalid() {
        let failure = EngineFailure(
            module: .stt, kind: .recoverable, code: "network", message: "the request failed before a response")
        #expect(name(APIKeyProbe.transportVerdict(failure, provider: "Groq")) == "unreachable")
        #expect(name(APIKeyProbe.transportVerdict(CancellationError(), provider: "Groq")) == "unreachable")
        struct Other: Error {}
        #expect(name(APIKeyProbe.transportVerdict(Other(), provider: "Groq")) == "unreachable")
    }

    /// The one thing the key check refuses to do: put a key on the wire in the clear. Loopback is
    /// exempt — a server on this machine is where a self-hosted endpoint actually lives.
    @Test(arguments: [
        ("https://api.example.com/v1/audio/transcriptions", false),
        ("http://localhost:8080/v1/audio/transcriptions", false),
        ("http://127.0.0.1:8080/v1/audio/transcriptions", false),
        ("http://box.local:8080/v1/audio/transcriptions", true),
        ("http://192.168.1.9/v1/audio/transcriptions", true),
    ])
    func aKeyIsNeverSentInTheClearToAnythingButLoopback(endpoint: String, refused: Bool) throws {
        let url = try #require(URL(string: endpoint))
        let refusal = APIKeyProbe.insecureEndpointRefusal(url, provider: "the custom endpoint")

        #expect((refusal != nil) == refused)
        if case .unreachable(let message)? = refusal {
            // Not `invalid`: the key was never tested, so it is the URL that is wrong.
            #expect(message.contains("plain HTTP"))
        }
    }

    // MARK: - Single-entry cache (L8/M1)

    /// The dedupe contract: a prewarm racing the take it was meant to precede joins one load.
    @Test func concurrentCallersForOneKeyShareASingleLoad() async throws {
        let cache = SingleEntryCache<Int>()
        let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
        let (gate, gateSignal) = AsyncStream<Void>.makeStream()
        let loader: @Sendable () async throws -> Int = {
            enteredSignal.yield()
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
            return 7
        }

        let first = Task { try await cache.value(for: "a", load: loader) }
        var enteredIterator = entered.makeAsyncIterator()
        _ = await enteredIterator.next()  // the load is in flight, so the second caller must join it
        let second = Task { try await cache.value(for: "a", load: loader) }
        gateSignal.yield()

        #expect(try await first.value == 7)
        #expect(try await second.value == 7)
        #expect(await cache.loadCount == 1)
    }

    /// Single-entry: switching keys evicts, it does not accumulate residents.
    @Test func switchingKeysEvictsThePreviousValue() async throws {
        let cache = SingleEntryCache<String>()
        #expect(try await cache.value(for: "a", load: { "A" }) == "A")
        #expect(try await cache.value(for: "a", load: { "A2" }) == "A")  // cached
        #expect(try await cache.value(for: "b", load: { "B" }) == "B")
        #expect(try await cache.value(for: "a", load: { "A3" }) == "A3")  // "a" was evicted
        #expect(await cache.loadCount == 3)
    }

    @Test func aFailedLoadIsNotCached() async throws {
        struct Boom: Error {}
        let cache = SingleEntryCache<Int>()
        for _ in 0..<2 {
            await #expect(throws: Boom.self) { try await cache.value(for: "a", load: { throw Boom() }) }
        }
        #expect(await cache.loadCount == 2)
        #expect(try await cache.value(for: "a", load: { 1 }) == 1)
    }

    /// Cancelling one joined caller must not take the shared load down with it. N callers hold one
    /// `Task`, and letting any of them cancel it would evict a model the other N−1 are still waiting
    /// for — so a cancelled joiner waits the load out and gets the value, and `unload()` stays the
    /// only thing that stops a load.
    ///
    /// The cost is real and belongs here rather than in a surprise: a turn cancelled during a
    /// multi-second model load does not return until that load finishes. `WhisperKitModelCache`
    /// checks cancellation immediately *after* the join for exactly this reason — so what the cancel
    /// buys is a transcription that never starts, not a load that stops.
    @Test func cancellingAJoinedCallerLeavesTheSharedLoadAlone() async throws {
        let cache = SingleEntryCache<Int>()
        let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
        let (gate, gateSignal) = AsyncStream<Void>.makeStream()

        let first = Task {
            try await cache.value(for: "a") {
                enteredSignal.yield()
                var iterator = gate.makeAsyncIterator()
                _ = await iterator.next()
                return 7
            }
        }
        var enteredIterator = entered.makeAsyncIterator()
        _ = await enteredIterator.next()

        // The gate is still shut, so the cache cannot be populated yet: this caller can only join.
        let joiner = Task { try await cache.value(for: "a", load: { 99 }) }
        joiner.cancel()
        gateSignal.yield()

        #expect(try await first.value == 7)
        #expect(try await joiner.value == 7)  // not cancelled out, and not its own 99
        #expect(await cache.loadCount == 1)
    }

    @Test func unloadDropsTheResidentValue() async throws {
        let cache = SingleEntryCache<Int>()
        _ = try await cache.value(for: "a", load: { 1 })
        await cache.unload()
        _ = try await cache.value(for: "a", load: { 2 })
        #expect(await cache.loadCount == 2)
    }

    // MARK: - Prompt echo filter

    /// A transcript equal to the composed prompt is the primer echo — no speech.
    @Test func echoFiresOnATranscriptEqualToTheComposedPrompt() {
        let terms = ["Codex", "Kokoro", "Whisper", "Llama"]
        let prompt = "hello there how's your day going so far codex kokoro whisper llama"
        #expect(PromptEchoFilter.isEcho(transcript: prompt, composedPrompt: prompt, terms: terms))
    }

    /// A genuine sentence that happens to use two glossary words must survive — the
    /// defect is inverted overlap ratios that would reject it.
    @Test func echoStaysSilentOnGenuineSpeechContainingGlossaryTerms() {
        let terms = ["Codex", "Kokoro", "Whisper", "Llama"]
        let prompt = "hello there how's your day going so far codex kokoro whisper llama"
        let genuine = "I went to the store and bought codex and kokoro for the project"
        #expect(PromptEchoFilter.isEcho(transcript: genuine, composedPrompt: prompt, terms: terms) == false)
    }

    /// Below four terms the matcher is inert — a proper noun alone must never trigger it.
    @Test func echoIsInertBelowFourTerms() {
        #expect(
            PromptEchoFilter.isEcho(
                transcript: "anything at all", composedPrompt: "anything at all", terms: ["Codex", "Kokoro"])
                == false)
    }

    // MARK: - Vocabulary correction on the Parakeet path

    /// The Parakeet result path folds the glossary through the corrector; WhisperKit-class paths
    /// do not, so their transcripts are returned verbatim.
    @Test func parakeetAppliesCorrectionOnlyWithTerms() {
        #expect(
            ParakeetSTTEngine.applyVocabularyCorrection("write the code x now", terms: ["Codex"])
                == "write the Codex now")
        #expect(
            ParakeetSTTEngine.applyVocabularyCorrection("write the code x now", terms: []) == "write the code x now")
    }

    // MARK: - Effective hints

    /// The term list the wire frame should carry is the hygiened one, so echo detection and
    /// diagnostics compare against what the model actually saw.
    @Test func effectiveHintsReturnsTheHygienedTermList() {
        let hints = STTHints(terms: ["SwiftUI", "swiftui", "  Kokoro  ", "a<b"])
        // Prompt path trims and dedupes but keeps the braced term; only the keyterm
        // channel applies the stricter hygiene.
        #expect(STTPromptComposer.effectiveTerms(hints) == ["SwiftUI", "Kokoro", "a<b"])
        #expect(STTPromptComposer.effectiveTerms(hints, asKeyterms: true) == ["SwiftUI", "Kokoro"])
    }
}

// MARK: - Fixtures

/// A 440 Hz tone, so the AAC encoder has something real to compress (silence compresses to almost
/// nothing and would make the size assertion vacuous).
func tone(seconds: Double, sampleRate: Double = 16_000) -> [Float] {
    let count = Int(seconds * sampleRate)
    return (0..<count).map { Float(sin(2 * Double.pi * 440 * Double($0) / sampleRate)) }
}

func hangingRequest(
    started: AsyncStream<Void>.Continuation,
    aborted: AsyncStream<Void>.Continuation
) async throws -> Data {
    started.yield()
    do {
        try await Task.sleep(for: .seconds(30))
    } catch {
        aborted.yield()
        throw error
    }
    return Data()
}

/// The verdict's case, for table-driven assertions that care about the branch and not the wording.
func name(_ verdict: APIKeyVerdict) -> String {
    switch verdict {
    case .valid: "valid"
    case .invalid: "invalid"
    case .unreachable: "unreachable"
    }
}
