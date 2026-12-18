import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleCloudSTT
@testable import VikyEngineAppleSTTSupport
@testable import VikyEngineAppleSupport

/// What the OpenAI-compatible adapter puts on the wire, per descriptor (M3), and how it behaves
/// around that request: exactly one `.final`, failures surfaced with the provider's own message,
/// cancellation honored, hints read late and never shared between takes.
///
/// No socket is opened: the adapter's network call is injected, so every assertion here is against
/// the request the shipping code actually builds.
struct STTWireTests {

    // MARK: - Per-descriptor field shapes

    private static let hints = STTHints(
        language: "en", context: "A design review.", terms: ["SwiftUI", "Voxtral"])

    /// OpenAI `gpt-transcribe`: the language is an array field, vocabulary rides `keywords[]`, and
    /// the prompt carries the context *without* the terms.
    @Test func openAISendsLanguagesArrayAndKeywordsArray() {
        let fields = OpenAICompatibleSTTEngine.fields(
            model: "gpt-transcribe", descriptor: .openAI, hints: Self.hints)

        #expect(values(fields, "model") == ["gpt-transcribe"])
        #expect(values(fields, "languages[]") == ["en"])
        #expect(values(fields, "language").isEmpty)  // "Don't send both fields."
        #expect(values(fields, "keywords[]") == ["SwiftUI", "Voxtral"])
        let prompt = values(fields, "prompt").first
        #expect(prompt?.contains("A design review.") == true)
        #expect(prompt?.contains("SwiftUI") == false)
    }

    /// Groq: singular `language`, one free-text `prompt` that carries everything.
    @Test func groqSendsASingularLanguageAndOnePrompt() {
        let fields = OpenAICompatibleSTTEngine.fields(
            model: "whisper-large-v3", descriptor: .groq, hints: Self.hints)

        #expect(values(fields, "language") == ["en"])
        #expect(values(fields, "languages[]").isEmpty)
        #expect(values(fields, "keywords[]").isEmpty)
        #expect(
            values(fields, "prompt") == ["Hello there, how's your day going so far? A design review. SwiftUI, Voxtral"])
    }

    /// Mistral: repeated `context_bias`, no prompt at all — Voxtral's only hint is the term list.
    @Test func mistralSendsRepeatedContextBiasAndNoPrompt() {
        let fields = OpenAICompatibleSTTEngine.fields(
            model: "voxtral-mini-latest", descriptor: .mistral, hints: Self.hints)

        #expect(values(fields, "context_bias") == ["SwiftUI", "Voxtral"])
        #expect(values(fields, "prompt").isEmpty)
        #expect(values(fields, "language") == ["en"])
    }

    @Test func mistralsTermListIsCappedAtOneHundred() {
        let hints = STTHints(terms: (1...150).map { "term\($0)" })
        let fields = OpenAICompatibleSTTEngine.fields(
            model: "voxtral-mini-latest", descriptor: .mistral, hints: hints)

        #expect(values(fields, "context_bias").count == 100)
        #expect(values(fields, "context_bias").last == "term100")
    }

    /// The cap is only meaningful over a deduped list: three spellings of one word must not burn
    /// three of the user's hundred slots.
    @Test func repeatedVocabularyFieldsAreDedupedBeforeTheCapApplies() {
        let hints = STTHints(terms: ["SwiftUI", "swiftui", " SwiftUI ", "SWIFTUI", "", "Combine"])
        let fields = OpenAICompatibleSTTEngine.fields(
            model: "voxtral-mini-latest", descriptor: .mistral, hints: hints)

        #expect(values(fields, "context_bias") == ["SwiftUI", "Combine"])
    }

    /// OpenRouter documents that it accepts `prompt` and ignores it, so nothing is sent — a hint on
    /// the wire that provably does nothing sends the next debugger to the wrong place.
    @Test func openRouterSendsNoHintAtAll() {
        let fields = OpenAICompatibleSTTEngine.fields(
            model: "openai/whisper-large-v3", descriptor: .openRouter, hints: Self.hints)

        #expect(fields.map(\.name) == ["model", "language"])
    }

    @Test func aCustomEndpointGetsTheOriginalWhisperShape() {
        let fields = OpenAICompatibleSTTEngine.fields(model: "whisper-1", descriptor: .custom, hints: Self.hints)

        #expect(values(fields, "language") == ["en"])
        #expect(values(fields, "prompt").first?.contains("SwiftUI, Voxtral") == true)
    }

    /// L3 as data: Voxtral has no Ukrainian, so the hint resolves to auto-detect rather than being
    /// sent as a code the endpoint silently ignores.
    @Test func anUnsupportedLanguageIsNotSentAtAll() {
        let ukrainian = STTHints(language: "uk")
        #expect(
            OpenAICompatibleSTTEngine.fields(model: "m", descriptor: .mistral, hints: ukrainian).map(\.name)
                == ["model"])
        // Groq accepts any Whisper code, so the same hint does go out there.
        #expect(
            values(OpenAICompatibleSTTEngine.fields(model: "m", descriptor: .groq, hints: ukrainian), "language")
                == ["uk"])
    }

    // MARK: - Descriptor data

    /// M5: ceilings are per-provider data, and one of them is not what the plan recorded — Groq's
    /// multipart *attachment* cap is 25 MB on every tier, not the 100 MB dev-tier file limit.
    @Test func everyDescriptorCarriesItsOwnDocumentedCeiling() {
        #expect(STTWireDescriptor.openAI.uploadByteCeiling == 25 * 1024 * 1024)
        #expect(STTWireDescriptor.groq.uploadByteCeiling == 25 * 1024 * 1024)
        #expect(STTWireDescriptor.openRouter.uploadByteCeiling == 25 * 1024 * 1024)
        #expect(STTWireDescriptor.mistral.uploadByteCeiling == nil)  // duration-bounded, no byte cap
        #expect(STTWireDescriptor.custom.uploadByteCeiling == nil)  // their box, their ceiling
    }

    /// O2: only a self-hosted endpoint may run keyless.
    @Test func everyHostedDescriptorCarriesItsCanonicalBaseURL() throws {
        let expected: [(STTWireDescriptor, String)] = [
            (.openAI, "https://api.openai.com/v1"),
            (.groq, "https://api.groq.com/openai/v1"),
            (.mistral, "https://api.mistral.ai/v1"),
            (.openRouter, "https://openrouter.ai/api/v1"),
            (.fireworks, "https://api.fireworks.ai/inference/v1"),
        ]
        for (descriptor, url) in expected {
            #expect(descriptor.baseURL?.absoluteString == url)
        }
        #expect(STTWireDescriptor.custom.baseURL == nil)
        #expect(STTWireDescriptor.builtIns.count == 5)
    }

    @Test func onlyTheCustomDescriptorToleratesAMissingKey() async throws {
        let base = try #require(URL(string: "https://api.example.com/v1"))
        for descriptor in [STTWireDescriptor.openAI, .groq, .mistral, .openRouter] {
            let engine = OpenAICompatibleSTTEngine(baseURL: base, apiKey: "", model: "m", descriptor: descriptor)
            #expect(await engine.isAvailable() == false)
        }
        let custom = OpenAICompatibleSTTEngine(baseURL: base, apiKey: "", model: "m", descriptor: .custom)
        #expect(await custom.isAvailable() == true)
    }

    @Test func onlyGroqCapsThePromptAndOnlyMistralHasNoPromptField() {
        #expect(STTWireDescriptor.groq.promptCharacterLimit == 890)
        #expect(STTWireDescriptor.openAI.promptCharacterLimit == nil)
        #expect(STTWireDescriptor.mistral.promptField == nil)
        #expect(STTWireDescriptor.openRouter.promptField == nil)
    }

    // MARK: - Endpoint normalization (O9)

    @Test(arguments: [
        ("https://api.example.com/v1", "https://api.example.com/v1/audio/transcriptions"),
        ("https://api.example.com/v1/", "https://api.example.com/v1/audio/transcriptions"),
        ("https://api.example.com/v1/audio/transcriptions", "https://api.example.com/v1/audio/transcriptions"),
        ("https://api.example.com/v1/audio/transcriptions/", "https://api.example.com/v1/audio/transcriptions"),
        ("https://api.example.com/v1/Audio/Transcriptions", "https://api.example.com/v1/Audio/Transcriptions"),
        ("HTTPS://api.example.com/v1", "https://api.example.com/v1/audio/transcriptions"),
        ("http://localhost:8080", "http://localhost:8080/audio/transcriptions"),
        // A query string survives: an Azure-style deployment endpoint carries `api-version` there.
        (
            "https://x.openai.azure.com/openai/deployments/d/audio/transcriptions?api-version=2026-01-01",
            "https://x.openai.azure.com/openai/deployments/d/audio/transcriptions?api-version=2026-01-01"
        ),
    ])
    func theTranscriptionsSuffixIsAppendedExactlyOnce(base: String, expected: String) throws {
        let url = OpenAICompatibleSTTEngine.endpointURL(for: try #require(URL(string: base)))
        #expect(url.absoluteString == expected)
    }

    // MARK: - The assembled request

    @Test func theUploadRequestCarriesTheKeyTheFileAndTheFieldsInOrder() throws {
        let payload = STTUpload.Payload(data: Data("audio-bytes".utf8), filename: "audio.m4a", mimeType: "audio/m4a")
        let request = OpenAICompatibleSTTEngine.uploadRequest(
            baseURL: try #require(URL(string: "https://api.groq.com/openai/v1")), apiKey: "sk-test",
            model: "whisper-large-v3", descriptor: .groq, hints: STTHints(language: "en"), payload: payload)

        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.groq.com/openai/v1/audio/transcriptions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")

        let parsed = try multipart(request)
        #expect(parsed.fields.map(\.name) == ["model", "language"])
        #expect(parsed.fileField == "file")
        #expect(parsed.filename == "audio.m4a")
        #expect(parsed.mimeType == "audio/m4a")
    }

    /// A keyless self-hosted endpoint must not get an empty `Authorization` header — some servers
    /// 401 on the header's presence rather than its value.
    @Test func noKeyMeansNoAuthorizationHeader() throws {
        let request = OpenAICompatibleSTTEngine.uploadRequest(
            baseURL: try #require(URL(string: "http://localhost:8080/v1")), apiKey: "", model: "whisper-1",
            descriptor: .custom, hints: STTHints(),
            payload: STTUpload.Payload(data: Data(), filename: "audio.wav", mimeType: "audio/wav"))

        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    /// A field value carrying a CR/LF would be read as part-header framing by a strict parser.
    @Test func fieldValuesCannotBreakThePartFraming() throws {
        let hints = STTHints(terms: ["one\r\nContent-Disposition: form-data; name=\"injected\""])
        let request = OpenAICompatibleSTTEngine.uploadRequest(
            baseURL: try #require(URL(string: "https://api.mistral.ai/v1")), apiKey: "k", model: "m",
            descriptor: .mistral, hints: hints,
            payload: STTUpload.Payload(data: Data(), filename: "audio.wav", mimeType: "audio/wav"))

        let parsed = try multipart(request)
        #expect(parsed.fields.map(\.name) == ["model", "context_bias"])
    }

    // MARK: - Adapter behavior

    @Test func aSuccessfulTakeYieldsExactlyOneFinalResult() async throws {
        let engine = try stubbed { _ in Data(#"{"text":"  hello there  ","language":"en"}"#.utf8) }
        let results = try await collect(engine.engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))

        #expect(results.count == 1)
        #expect(results.first?.state == .final)
        #expect(results.first?.text == "hello there")
        #expect(results.first?.language == "en")
    }

    /// O11: `language` is echoed only when the endpoint reported one. Echoing the hint would claim a
    /// detection that never happened.
    @Test func theResultLanguageIsNilWhenTheEndpointDidNotReportOne() async throws {
        let engine = try stubbed(hints: STTHints(language: "fr")) { _ in Data(#"{"text":"bonjour"}"#.utf8) }
        let results = try await collect(engine.engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))

        #expect(results.first?.language == nil)
    }

    @Test func aServerErrorReachesTheConsumerWithItsCodeAndMessage() async throws {
        let body = Data(#"{"error":{"message":"Incorrect API key provided"}}"#.utf8)
        let engine = try stubbed { _ in
            throw STTHTTP.failure(
                status: 401, body: body, retryAfter: nil, endpoint: "https://api.example.com/v1", requestBytes: 0,
                module: .stt)
        }
        do {
            _ = try await collect(engine.engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))
            Issue.record("the stream finished instead of reporting the server's rejection")
        } catch let failure as EngineFailure {
            #expect(failure.code == "http-401")
            #expect(failure.message == "Incorrect API key provided")
        }
    }

    @Test func a2xxBodyWithoutATextFieldIsNamedRatherThanDecodedIntoSilence() async throws {
        let engine = try stubbed { _ in Data("<html>captive portal</html>".utf8) }
        do {
            _ = try await collect(engine.engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))
            Issue.record("an undecodable body was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "bad-response")
            #expect(failure.underlying?.contains("captive portal") == true)
        }
    }

    /// Cancelling the stream must abort the upload, not leave it running against a turn nobody is
    /// waiting for.
    @Test func cancellingTheStreamAbortsTheUploadInFlight() async throws {
        let (started, startSignal) = AsyncStream<Void>.makeStream()
        let (aborted, abortSignal) = AsyncStream<Void>.makeStream()
        let engine = try stubbed { _ in
            try await hangingRequest(started: startSignal, aborted: abortSignal)
        }
        let stream = engine.engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000))
        let consumer = Task { _ = try await collect(stream) }

        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        consumer.cancel()

        var abortedIterator = aborted.makeAsyncIterator()
        #expect(await abortedIterator.next() != nil)
    }

    @Test func aStreamingSourceIsRefusedBeforeAnythingIsUploaded() async throws {
        let engine = try stubbed { _ in
            Issue.record("a streaming source reached the network")
            return Data()
        }
        let (samples, continuation) = AsyncStream<[Float]>.makeStream()
        continuation.finish()

        do {
            _ = try await collect(engine.engine.transcribe(.stream(samples, sampleRate: 16_000)))
            Issue.record("the stream finished without reporting the mismatch")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-batch-only")
        }
    }

    @Test func aMissingKeyFailsBeforeTheUploadIsEvenBuilt() async throws {
        let engine = try stubbed(apiKey: "") { _ in
            Issue.record("an unauthenticated request reached the network")
            return Data()
        }
        do {
            _ = try await collect(engine.engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))
            Issue.record("a keyless request was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "missing-api-key")
            #expect(failure.message.contains("Groq"))
        }
    }

    // MARK: - Hints: late binding and per-take isolation (M1)

    /// The adapter reads its store at transcribe-time, not at construction: the consumer is often
    /// still deciding while the audio is being captured.
    @Test func hintsSetAfterTheAdapterWasBuiltStillReachTheWire() async throws {
        let store = STTHintStore()
        let stub = try stubbed(hints: store) { _ in Data(#"{"text":"ok"}"#.utf8) }
        store.set(STTHints(language: "fr", context: "Revue de design", terms: ["Voxtral"]))

        _ = try await collect(stub.engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))

        let fields = try multipart(#require(stub.recorded.first)).fields
        #expect(values(fields, "language") == ["fr"])
        #expect(values(fields, "prompt").first?.contains("Revue de design") == true)
        #expect(values(fields, "prompt").first?.hasPrefix("Bonjour") == true)
    }

    /// Two takes in flight at once must not read each other's hints.
    ///
    /// Handing each engine a pre-filled store would prove nothing — two separate stores cannot leak
    /// into each other no matter what the adapter does, and the test would pass even if hints were
    /// captured at construction. So take one is held mid-flight while take two's store is written
    /// *and* take one's store is rewritten underneath it: the assertion is that take one uploaded
    /// what its own store said when *it* read, and take two saw only its own.
    @Test func aTakeInFlightIsUnaffectedByAnotherTakesHints() async throws {
        let (started, startSignal) = AsyncStream<Void>.makeStream()
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()

        let firstStore = STTHintStore(STTHints(language: "fr", context: "Take one"))
        let first = try stubbed(hints: firstStore) { _ in
            startSignal.yield()
            var iterator = release.makeAsyncIterator()
            _ = await iterator.next()
            return Data(#"{"text":"one"}"#.utf8)
        }
        let samples = tone(seconds: 1)
        async let one = collect(first.engine.transcribe(.samples(samples, sampleRate: 16_000)))

        // Take one has read its hints and built its request; now churn the world around it.
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        firstStore.set(STTHints(language: "es", context: "Rewritten mid-flight"))

        let second = try stubbed(hints: STTHints(language: "de", context: "Take two")) { _ in
            Data(#"{"text":"two"}"#.utf8)
        }
        _ = try await collect(second.engine.transcribe(.samples(samples, sampleRate: 16_000)))
        releaseSignal.yield()
        _ = try await one

        let firstFields = try multipart(#require(first.recorded.first)).fields
        let secondFields = try multipart(#require(second.recorded.first)).fields
        #expect(values(firstFields, "language") == ["fr"])  // not "es", not "de"
        #expect(values(firstFields, "prompt").first?.contains("Take one") == true)
        #expect(values(secondFields, "language") == ["de"])
        #expect(values(secondFields, "prompt").first?.contains("Take two") == true)
    }

    @Test func openAICompatibleQueuedAndRetriedPartsKeepTheTakesHints() async throws {
        let sent = try await fieldsSentWhileHintsChange(samples: Self.fivePartTake, sampleRate: 1_000) {
            OpenAICompatibleSTTEngine(
                baseURL: try #require(URL(string: "https://api.groq.com/openai/v1")), apiKey: "sk-test",
                model: "m", descriptor: .groq, hints: $0, compress: false, send: $1, retryWait: { _ in })
        }
        #expect(sent.count == 6)
        for fields in sent {
            #expect(values(fields, "language") == ["fr"])
            #expect(values(fields, "prompt").first?.hasSuffix("Voxtral") == true)
        }
    }

    @Test func xaiQueuedAndRetriedPartsKeepTheTakesHints() async throws {
        let sent = try await fieldsSentWhileHintsChange(samples: Self.fivePartTake, sampleRate: 1_000) {
            XAISTTEngine(apiKey: "xai-test", hints: $0, compress: false, send: $1, retryWait: { _ in })
        }
        #expect(sent.count == 6)
        for fields in sent {
            #expect(values(fields, "language") == ["fr"])
            #expect(values(fields, "keyterm") == ["Voxtral"])
        }
    }

    @Test func elevenLabsRetriedPartKeepsTheTakesHints() async throws {
        let silentFirstPart = [Float](repeating: 0, count: 1_200 * 16_000)
        let sent = try await fieldsSentWhileHintsChange(
            samples: silentFirstPart + tone(seconds: 2), sampleRate: 16_000
        ) {
            ElevenLabsSTTEngine(apiKey: "el-test", hints: $0, send: $1, retryWait: { _ in })
        }
        #expect(sent.count == 2)
        for fields in sent {
            #expect(values(fields, "language_code") == ["fr"])
            #expect(values(fields, "keyterms") == ["Voxtral"])
        }
    }

    private static let fivePartTake = [Float](repeating: 0.5, count: 2_450_000)

    private func fieldsSentWhileHintsChange(
        samples: [Float], sampleRate: Double,
        engine makeEngine: (
            STTHintStore, @escaping @Sendable (URLRequest, Duration) async throws -> Data
        ) throws -> any STTEngine
    ) async throws -> [[(name: String, value: String)]] {
        let store = STTHintStore(STTHints(language: "fr", terms: ["Voxtral"]))
        let log = RequestLog()
        let engine = try makeEngine(store) { request, _ in
            let position = log.append(request)
            store.set(STTHints(language: "es", terms: ["Rewritten"]))
            guard position > 1 else {
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "http-503", message: "busy", retryable: true)
            }
            return Data(#"{"text":"ok"}"#.utf8)
        }
        _ = try await collect(engine.transcribe(.samples(samples, sampleRate: sampleRate)))
        return try log.requests.map { try multipart($0).fields }
    }
}

/// What ElevenLabs and xAI put on the wire (M6/M7), and how they behave around that request.
///
/// Neither rides ``STTWireDescriptor`` — their shapes diverge past what that table expresses — so
/// each publishes its own wire builder, and these are the goldens for them.
struct ElevenLabsAndXAIWireTests {

    private static let hints = STTHints(
        language: "en", context: "A design review.", terms: ["SwiftUI", "Voxtral"])

    // MARK: - ElevenLabs field shape

    /// `model_id`/`language_code` rather than `model`/`language`, the raw-PCM input format, and one
    /// part per keyterm. No `prompt` anywhere: Scribe has no prompt parameter, so the context has
    /// nowhere to go and the composer is not called at all.
    @Test func elevenLabsSendsModelIdLanguageCodeFileFormatAndKeyterms() {
        let fields = ElevenLabsSTTEngine.fields(hints: Self.hints)

        #expect(fields.map(\.name) == ["model_id", "language_code", "file_format", "keyterms", "keyterms"])
        #expect(values(fields, "model_id") == ["scribe_v2"])
        #expect(values(fields, "language_code") == ["en"])
        #expect(values(fields, "file_format") == ["pcm_s16le_16"])
        #expect(values(fields, "keyterms") == ["SwiftUI", "Voxtral"])
        #expect(values(fields, "prompt").isEmpty)
        #expect(values(fields, "model").isEmpty)
        #expect(values(fields, "language").isEmpty)
    }

    @Test func elevenLabsSendsTheSelectedModelWithTheTakesHints() async throws {
        let log = RequestLog()
        let engine = ElevenLabsSTTEngine(
            apiKey: "el-test", model: "scribe_v3", hints: STTHintStore(Self.hints)
        ) { request, _ in
            log.append(request)
            return Data(#"{"language_code":"en","text":"ok"}"#.utf8)
        }
        _ = try await collect(engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))

        let request = try #require(log.requests.first)
        #expect(log.requests.count == 1)
        #expect(request.url?.absoluteString == "https://api.elevenlabs.io/v1/speech-to-text")
        let parsed = try multipart(request)
        #expect(parsed.fields.map(\.name) == ["model_id", "language_code", "file_format", "keyterms", "keyterms"])
        #expect(parsed.fields.map(\.value) == ["scribe_v3", "en", "pcm_s16le_16", "SwiftUI", "Voxtral"])
        #expect(parsed.fileField == "file")
    }

    @Test func elevenLabsSendsScribeV2WhenNoModelIsSelected() async throws {
        let log = RequestLog()
        let engine = ElevenLabsSTTEngine(apiKey: "el-test", hints: STTHintStore(Self.hints)) { request, _ in
            log.append(request)
            return Data(#"{"language_code":"en","text":"ok"}"#.utf8)
        }
        _ = try await collect(engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))

        let fields = try multipart(#require(log.requests.first)).fields
        #expect(ElevenLabsSTTEngine.model == "scribe_v2")
        #expect(values(fields, "model_id") == ["scribe_v2"])
        #expect(values(fields, "keyterms") == ["SwiftUI", "Voxtral"])
    }

    @Test func elevenLabsSendsNoLanguageWhenTheHintIsUnset() {
        let fields = ElevenLabsSTTEngine.fields(hints: STTHints(context: "notes"))
        #expect(values(fields, "language_code").isEmpty)
        #expect(fields.map(\.name) == ["model_id", "file_format"])
    }

    /// The keyterm cap is billing, not API: past 100 the request bills at a 20 s minimum. The
    /// hygiene rules ride along — over-long, over-wordy and brace-bearing terms are dropped, and the
    /// dedupe runs before the cap so three spellings of one word cannot burn three slots.
    @Test func elevenLabsAppliesTheKeytermHygieneAndTheHundredCap() {
        let capped = ElevenLabsSTTEngine.fields(hints: STTHints(terms: (1...150).map { "term\($0)" }))
        #expect(values(capped, "keyterms").count == 100)
        #expect(values(capped, "keyterms").last == "term100")

        let dirty = STTHints(terms: [
            "SwiftUI", "swiftui", String(repeating: "a", count: 51), "one two three four five six",
            "a[b", "Combine",
        ])
        #expect(values(ElevenLabsSTTEngine.fields(hints: dirty), "keyterms") == ["SwiftUI", "Combine"])
    }

    /// The published preview and the wire, pinned equal.
    ///
    /// A consumer counting how many of a user's terms survived — or judging a transcript against
    /// "what the model was shown" — asks `acceptedKeyterms`; a cap applied without the hygiene is a
    /// false upper bound, and it is false in exactly the cases below, which nothing outside this
    /// package can reproduce: a term past 50 characters and one carrying a reserved brace.
    @Test func elevenLabsAcceptedKeytermsIsExactlyWhatGoesOnTheWire() {
        let terms = ["SwiftUI", String(repeating: "a", count: 51), "Vo{xtral}", "swiftui", "Combine"]
        #expect(ElevenLabsSTTEngine.acceptedKeyterms(terms) == ["SwiftUI", "Combine"])
        #expect(
            values(ElevenLabsSTTEngine.fields(hints: STTHints(terms: terms)), "keyterms")
                == ElevenLabsSTTEngine.acceptedKeyterms(terms))
    }

    // MARK: - ElevenLabs request and body

    @Test func elevenLabsAuthenticatesWithXIAPIKeyAndUploadsHeaderlessPCM() async throws {
        let samples = tone(seconds: 1)
        let payload = try STTUpload.pcm16(
            samples: samples, sampleRate: 16_000, byteCeiling: nil, provider: "ElevenLabs")
        let request = ElevenLabsSTTEngine.uploadRequest(
            apiKey: "el-test", hints: Self.hints, payload: payload)

        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.elevenlabs.io/v1/speech-to-text")
        #expect(request.value(forHTTPHeaderField: "xi-api-key") == "el-test")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)  // not Bearer auth

        let parsed = try multipart(request)
        #expect(parsed.fileField == "file")
        #expect(parsed.filename == "audio.pcm")
        #expect(parsed.mimeType == "application/octet-stream")
        // The samples themselves: no RIFF header, no `ftyp` box, exactly two bytes per frame.
        let body = try #require(request.httpBody)
        #expect(body.range(of: Data("RIFF".utf8)) == nil)
        #expect(body.count > samples.count * 2)
    }

    /// `file_format=pcm_s16le_16` is a promise about the bytes and headerless PCM cannot carry a
    /// correction, so a take at another rate is refused rather than transcribed at the wrong speed.
    @Test func elevenLabsRefusesATakeThatIsNot16kHz() async throws {
        let engine = ElevenLabsSTTEngine(apiKey: "el-test", hints: STTHintStore()) { _, _ in
            Issue.record("a mismatched take reached the network")
            return Data()
        }
        do {
            _ = try await collect(engine.transcribe(.samples(tone(seconds: 1, sampleRate: 44_100), sampleRate: 44_100)))
            Issue.record("the stream finished without reporting the mismatch")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-sample-rate-mismatch")
            #expect(failure.message.contains("16000"))
            #expect(failure.message.contains("44100"))
        }
    }

    /// Scribe reports the language it decided on as an ISO code, so that echo is a real detection
    /// rather than the hint handed back (O11).
    @Test func elevenLabsEchoesTheLanguageCodeItReported() async throws {
        let engine = ElevenLabsSTTEngine(apiKey: "el-test", hints: STTHintStore()) { _, _ in
            Data(#"{"language_code":"fr","language_probability":0.98,"text":"  bonjour  "}"#.utf8)
        }
        let results = try await collect(engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))

        #expect(results.count == 1)
        #expect(results.first?.state == .final)
        #expect(results.first?.text == "bonjour")
        #expect(results.first?.language == "fr")
    }

    @Test func elevenLabsFailsBeforeUploadingWithoutAKey() async throws {
        let engine = ElevenLabsSTTEngine(apiKey: "", hints: STTHintStore()) { _, _ in
            Issue.record("an unauthenticated request reached the network")
            return Data()
        }
        do {
            _ = try await collect(engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))
            Issue.record("a keyless request was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "missing-api-key")
        }
    }

    @Test func cancellingElevenLabsAbortsTheUploadInFlight() async throws {
        let (started, startSignal) = AsyncStream<Void>.makeStream()
        let (aborted, abortSignal) = AsyncStream<Void>.makeStream()
        let engine = ElevenLabsSTTEngine(apiKey: "el-test", hints: STTHintStore()) { _, _ in
            try await hangingRequest(started: startSignal, aborted: abortSignal)
        }
        let stream = engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000))
        let consumer = Task { _ = try await collect(stream) }

        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        consumer.cancel()

        var abortedIterator = aborted.makeAsyncIterator()
        #expect(await abortedIterator.next() != nil)
    }

    // MARK: - xAI field shape

    /// No model field at all — the endpoint serves one model and takes no model parameter (M7).
    @Test func xaiSendsNoModelFieldAndRepeatedKeyterms() {
        let fields = XAISTTEngine.fields(hints: Self.hints)

        #expect(fields.map(\.name) == ["language", "keyterm", "keyterm"])
        #expect(values(fields, "model").isEmpty)
        #expect(values(fields, "model_id").isEmpty)
        #expect(values(fields, "language") == ["en"])
        #expect(values(fields, "keyterm") == ["SwiftUI", "Voxtral"])
        #expect(values(fields, "prompt").isEmpty)
    }

    @Test func xaiCapsKeytermsAtOneHundredAndFiftyCharacters() {
        let capped = XAISTTEngine.fields(hints: STTHints(terms: (1...150).map { "term\($0)" }))
        #expect(values(capped, "keyterm").count == XAISTTEngine.keytermLimit)
        #expect(values(capped, "keyterm").count == 100)

        let overlong = XAISTTEngine.fields(
            hints: STTHints(terms: ["keep", String(repeating: "a", count: 51)]))
        #expect(values(overlong, "keyterm") == ["keep"])
    }

    /// The xAI twin of `elevenLabsAcceptedKeytermsIsExactlyWhatGoesOnTheWire` — same rules, this
    /// endpoint's own cap.
    @Test func xaiAcceptedKeytermsIsExactlyWhatGoesOnTheWire() {
        let terms = ["SwiftUI", String(repeating: "a", count: 51), "Vo{xtral}", "swiftui", "Combine"]
        #expect(XAISTTEngine.acceptedKeyterms(terms) == ["SwiftUI", "Combine"])
        #expect(
            values(XAISTTEngine.fields(hints: STTHints(terms: terms)), "keyterm")
                == XAISTTEngine.acceptedKeyterms(terms))
        #expect(XAISTTEngine.acceptedKeyterms((1...150).map { "term\($0)" }).count == XAISTTEngine.keytermLimit)
    }

    @Test func xaiSendsNothingButTheFileWhenThereIsNoHint() {
        #expect(XAISTTEngine.fields(hints: STTHints()).isEmpty)
        // Context has no channel on this provider either — there is no prompt parameter.
        #expect(XAISTTEngine.fields(hints: STTHints(context: "A design review.")).isEmpty)
    }

    // MARK: - xAI request and behavior

    /// The file part goes last. That is ``Multipart``'s shape and viky-voice's shipped behavior, so
    /// it is kept — but the app's claim that xAI *requires* it is not in the current docs, so the
    /// claim is gone and only the behavior is asserted.
    @Test func xaiAuthenticatesWithBearerAndPutsTheFileLast() throws {
        let payload = STTUpload.Payload(
            data: Data("audio-bytes".utf8), filename: "audio.m4a", mimeType: "audio/m4a")
        let request = XAISTTEngine.uploadRequest(apiKey: "xai-test", hints: Self.hints, payload: payload)

        #expect(request.url?.absoluteString == "https://api.x.ai/v1/stt")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer xai-test")

        let parsed = try multipart(request)
        #expect(parsed.fields.map(\.name) == ["language", "keyterm", "keyterm"])
        #expect(parsed.fileField == "file")
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(
            try #require(body.range(of: "name=\"file\"")).lowerBound
                > #require(body.range(of: "name=\"keyterm\"")).lowerBound)
    }

    /// xAI *does* return a `language`, but it holds a display name ("English"), not the ISO code
    /// `STTResult.language` is contracted to carry. `nil` is the honest value.
    @Test func xaiDoesNotEchoItsDisplayNameLanguage() async throws {
        let engine = XAISTTEngine(apiKey: "xai-test", hints: STTHintStore()) { _, _ in
            Data(#"{"text":"  the balance is $167,983.15  ","language":"English","duration":3.45}"#.utf8)
        }
        let results = try await collect(engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))

        #expect(results.count == 1)
        #expect(results.first?.text == "the balance is $167,983.15")
        #expect(results.first?.language == nil)
    }

    /// E2 rides this adapter too: `compress: false` puts a WAV on the wire past both thresholds.
    @Test func xaiHonorsTheCompressFlag() async throws {
        func filename(compress: Bool) async throws -> String? {
            let log = RequestLog()
            let engine = XAISTTEngine(apiKey: "xai-test", hints: STTHintStore(), compress: compress) {
                request, _ in
                log.append(request)
                return Data(#"{"text":"ok"}"#.utf8)
            }
            _ = try await collect(engine.transcribe(.samples(tone(seconds: 8), sampleRate: 16_000)))
            return try multipart(#require(log.requests.first)).filename
        }
        #expect(try await filename(compress: true) == "audio.m4a")
        #expect(try await filename(compress: false) == "audio.wav")
    }

    @Test func xaiFailsBeforeUploadingWithoutAKey() async throws {
        let engine = XAISTTEngine(apiKey: "", hints: STTHintStore()) { _, _ in
            Issue.record("an unauthenticated request reached the network")
            return Data()
        }
        do {
            _ = try await collect(engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))
            Issue.record("a keyless request was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "missing-api-key")
        }
    }

    @Test func cancellingXAIAbortsTheUploadInFlight() async throws {
        let (started, startSignal) = AsyncStream<Void>.makeStream()
        let (aborted, abortSignal) = AsyncStream<Void>.makeStream()
        let engine = XAISTTEngine(apiKey: "xai-test", hints: STTHintStore()) { _, _ in
            try await hangingRequest(started: startSignal, aborted: abortSignal)
        }
        let consumer = Task {
            _ = try await collect(engine.transcribe(.samples(tone(seconds: 1), sampleRate: 16_000)))
        }
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        consumer.cancel()

        var abortedIterator = aborted.makeAsyncIterator()
        #expect(await abortedIterator.next() != nil)
    }

    // MARK: - Declared provider data (L3/M5)

    @Test func eachAdapterPublishesItsOwnCeilingAndLanguageAuthority() {
        #expect(ElevenLabsSTTEngine.uploadByteCeiling == 5 * 1024 * 1024 * 1024)  // "less than 5.0GB"
        #expect(XAISTTEngine.uploadByteCeiling == 500 * 1024 * 1024)  // "Max 500 MB"

        // ElevenLabs takes ISO-639-1 *or* -3; xAI accepts any code and transcribes its 25 languages
        // regardless of what is sent. Both are honestly `any`.
        #expect(ElevenLabsSTTEngine.languageSupport.codes == nil)
        #expect(ElevenLabsSTTEngine.languageSupport.resolve("uk") == "uk")
        #expect(XAISTTEngine.languageSupport.codes == nil)
        #expect(XAISTTEngine.languageSupport.resolve("uk") == "uk")
    }

    // MARK: - Key probes (M9)

    /// Each probe URL is derived from the adapter's own endpoint, so the two cannot drift onto
    /// different hosts or API versions.
    @Test func eachProbeURLIsDerivedFromTheAdaptersOwnEndpoint() {
        #expect(ElevenLabsSTTEngine.probeURL.absoluteString == "https://api.elevenlabs.io/v1/user")
        #expect(XAISTTEngine.probeURL.absoluteString == "https://api.x.ai/v1/api-key")
    }

    @Test(arguments: [
        ("https://api.groq.com/openai/v1", "models", "https://api.groq.com/openai/v1/models"),
        ("https://api.openai.com/v1/", "models", "https://api.openai.com/v1/models"),
        ("https://openrouter.ai/api/v1", "key", "https://openrouter.ai/api/v1/key"),
        // A base that is already a full endpoint is walked back first — `…/audio/transcriptions/models`
        // exists nowhere.
        ("https://api.groq.com/openai/v1/audio/transcriptions", "models", "https://api.groq.com/openai/v1/models"),
        ("HTTPS://api.groq.com/openai/v1", "models", "https://api.groq.com/openai/v1/models"),
    ])
    func theMetadataProbeURLIsDerivedFromTheUploadBase(base: String, path: String, expected: String) throws {
        let url = OpenAICompatibleSTTEngine.probeURL(baseURL: try #require(URL(string: base)), path: path)
        #expect(url.absoluteString == expected)
    }

    /// Each descriptor names the probe its provider actually publishes: a free metadata GET for the
    /// four hosted ones, and — for a self-hosted server that need not implement `/models` at all —
    /// the transcriptions endpoint itself.
    @Test func everyDescriptorNamesItsOwnProbe() {
        #expect(STTWireDescriptor.openAI.keyProbe == .metadataGET(path: "models"))
        #expect(STTWireDescriptor.groq.keyProbe == .metadataGET(path: "models"))
        #expect(STTWireDescriptor.mistral.keyProbe == .metadataGET(path: "models"))
        // `/key`, not the model catalogue: OpenRouter's catalogue answers unauthenticated, so it
        // would call any string a valid key.
        #expect(STTWireDescriptor.openRouter.keyProbe == .metadataGET(path: "key"))
        #expect(STTWireDescriptor.custom.keyProbe == .junkAudio)
    }

    /// A key check that needs no network: a hosted provider with no key is rejected on the spot, and
    /// a self-hosted endpoint that legitimately runs keyless is not blocked (O2).
    @Test func anEmptyKeyIsAnsweredWithoutARoundTrip() async throws {
        let base = try #require(URL(string: "https://api.example.com/v1"))
        let hosted = OpenAICompatibleSTTEngine(baseURL: base, apiKey: "", model: "m", descriptor: .groq)
        #expect(name(await hosted.verifyAPIKey()) == "invalid")

        let selfHosted = OpenAICompatibleSTTEngine(baseURL: base, apiKey: "", model: "m", descriptor: .custom)
        #expect(name(await selfHosted.verifyAPIKey()) == "valid")

        #expect(name(await ElevenLabsSTTEngine(apiKey: "").verifyAPIKey()) == "invalid")
        #expect(name(await XAISTTEngine(apiKey: "").verifyAPIKey()) == "invalid")
    }
}

// MARK: - Stub transport

/// The requests a stubbed adapter was handed. A class because `Mutex` is non-copyable.
private final class RequestLog: Sendable {
    private let storage = Mutex<[URLRequest]>([])

    @discardableResult
    func append(_ request: URLRequest) -> Int {
        storage.withLock {
            $0.append(request)
            return $0.count
        }
    }
    var requests: [URLRequest] { storage.withLock { $0 } }
}

/// An adapter whose network call is a closure, plus the requests it was handed.
private struct StubbedEngine {
    let engine: OpenAICompatibleSTTEngine
    let log: RequestLog

    var recorded: [URLRequest] { log.requests }
}

private func stubbed(
    apiKey: String = "sk-test",
    descriptor: STTWireDescriptor = .groq,
    hints: STTHintStore = STTHintStore(),
    respond: @escaping @Sendable (URLRequest) async throws -> Data
) throws -> StubbedEngine {
    let log = RequestLog()
    let engine = OpenAICompatibleSTTEngine(
        baseURL: try #require(URL(string: "https://api.groq.com/openai/v1")), apiKey: apiKey, model: "m",
        descriptor: descriptor, hints: hints,
        send: { request, _ in
            log.append(request)
            return try await respond(request)
        })
    return StubbedEngine(engine: engine, log: log)
}

private func stubbed(
    apiKey: String = "sk-test",
    descriptor: STTWireDescriptor = .groq,
    hints: STTHints,
    respond: @escaping @Sendable (URLRequest) async throws -> Data
) throws -> StubbedEngine {
    try stubbed(apiKey: apiKey, descriptor: descriptor, hints: STTHintStore(hints), respond: respond)
}

// MARK: - Multipart parsing

private struct ParsedMultipart {
    var fields: [(name: String, value: String)]
    var fileField: String?
    var filename: String?
    var mimeType: String?
}

/// Parses a multipart body back into its parts. Decoding the whole body as UTF-8 is lossy over the
/// binary file payload — which is fine, because every part this asserts on precedes it and the
/// file part's own header is ASCII.
private func multipart(_ request: URLRequest) throws -> ParsedMultipart {
    let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
    let boundary = try #require(contentType.components(separatedBy: "boundary=").last)
    let body = String(decoding: try #require(request.httpBody), as: UTF8.self)

    var parsed = ParsedMultipart(fields: [], fileField: nil, filename: nil, mimeType: nil)
    for part in body.components(separatedBy: "--\(boundary)") {
        guard let nameStart = part.range(of: "name=\""),
            let nameEnd = part[nameStart.upperBound...].firstIndex(of: "\""),
            let bodyStart = part.range(of: "\r\n\r\n")
        else { continue }
        let name = String(part[nameStart.upperBound..<nameEnd])

        if let filenameStart = part.range(of: "filename=\""),
            let filenameEnd = part[filenameStart.upperBound...].firstIndex(of: "\"")
        {
            parsed.fileField = name
            parsed.filename = String(part[filenameStart.upperBound..<filenameEnd])
            parsed.mimeType = part.range(of: "Content-Type: ").map { range in
                String(part[range.upperBound...].prefix { $0.isNewline == false })
            }
            continue
        }
        var value = String(part[bodyStart.upperBound...])
        // CRLF is a *single* grapheme cluster in Swift, so one `removeLast()` drops the whole line
        // terminator — `removeLast(2)` would take the value's last character with it.
        if value.hasSuffix("\r\n") { value.removeLast() }
        parsed.fields.append((name: name, value: value))
    }
    return parsed
}

private func values(_ fields: [(name: String, value: String)], _ name: String) -> [String] {
    fields.filter { $0.name == name }.map(\.value)
}

private func collect(_ stream: AsyncThrowingStream<STTResult, Error>) async throws -> [STTResult] {
    var results: [STTResult] = []
    for try await result in stream { results.append(result) }
    return results
}
