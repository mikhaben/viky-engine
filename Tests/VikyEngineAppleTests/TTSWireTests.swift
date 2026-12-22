import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleCloudTTS
@testable import VikyEngineAppleSupport

/// What each cloud synthesis adapter puts on the wire, and how it behaves around that request:
/// exactly one chunk then finish, caps applied before the round trip, style placed where that
/// provider takes it, cancellation honored, keys never assumed.
///
/// No socket is opened: every adapter's network call is injected, so the assertions are against the
/// request the shipping code actually builds.
struct TTSWireTests {

    // MARK: - OpenAI

    @Test func openAISendsModelInputVoiceAndAnExplicitMP3Format() throws {
        let request = try OpenAISpeechTTSEngine.speechRequest(
            apiKey: "sk-test", model: "gpt-4o-mini-tts", voice: "marin", style: nil, text: "hello")

        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/audio/speech")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        let body = try json(request)
        #expect(body["model"] as? String == "gpt-4o-mini-tts")
        #expect(body["input"] as? String == "hello")
        #expect(body["voice"] as? String == "marin")
        // Explicit even though mp3 is the documented default: the decoder is told what to expect.
        #expect(body["response_format"] as? String == "mp3")
        #expect(body["instructions"] == nil)
    }

    /// The `instructions` field is OpenAI's alone (T9), and an empty one is a steering note that
    /// says nothing — dropped entirely rather than sent as `""`.
    @Test(arguments: [
        ("speak slowly", "speak slowly"), ("  speak slowly  ", "speak slowly"), ("", nil), ("   ", nil),
    ])
    func openAISendsAStyleOnlyWhenItHasContent(style: String, expected: String?) throws {
        let request = try OpenAISpeechTTSEngine.speechRequest(
            apiKey: "sk-test", model: "gpt-4o-mini-tts", voice: "marin", style: style, text: "hello")

        #expect(try json(request)["instructions"] as? String == expected)
        #expect(OpenAISpeechTTSEngine.supportsVoiceInstructions)
    }

    @Test func openAIsNilStyleIsTheSameAsNoStyle() throws {
        let request = try OpenAISpeechTTSEngine.speechRequest(
            apiKey: "sk-test", model: "gpt-4o-mini-tts", voice: "marin", style: nil, text: "hello")
        #expect(try json(request)["instructions"] == nil)
    }

    /// The documented 4 096-character ceiling, enforced before the round trip and naming both
    /// numbers — a client-side cap that only says "too long" is worse than no cap.
    @Test func openAIRefusesAnOverLongInputByNameWithoutCallingTheEndpoint() async throws {
        let engine = OpenAISpeechTTSEngine(
            apiKey: "sk-test", model: "gpt-4o-mini-tts", voice: "marin", style: nil,
            send: { _, _ in
                Issue.record("an over-long input reached the network")
                return Data()
            })
        let text = String(repeating: "a", count: 4_097)

        do {
            _ = try await collect(engine.synthesize(request(text: text)))
            Issue.record("an over-long input was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-input-too-long")
            #expect(failure.module == .tts)
            #expect(failure.message.contains("4096"))
            #expect(failure.message.contains("4097"))
        }
        // And the boundary itself goes through — the cap is `>`, not `>=`.
        #expect(OpenAISpeechTTSEngine.inputCharacterLimit == 4_096)
        let atTheLimit = OpenAISpeechTTSEngine(
            apiKey: "sk-test", model: "gpt-4o-mini-tts", voice: "marin", style: nil,
            send: { _, _ in AudioBytesDecoderTests.mp3Fixture })
        #expect(
            try await collect(
                atTheLimit.synthesize(request(text: String(repeating: "a", count: 4_096)))
            ).count == 1)
    }

    @Test func openAIPublishesItsThirteenWireVoices() {
        let ids = OpenAISpeechTTSEngine.voices.map(\.id)

        #expect(ids.count == 13)
        #expect(ids.prefix(2) == ["marin", "cedar"])
        #expect(ids.contains("alloy"))
        #expect(Set(ids).count == 13)  // no duplicates
        #expect(OpenAISpeechTTSEngine.defaultVoice == "alloy")
        // The roster is closed, so a consumer can validate against it without a round trip.
        #expect(
            OpenAISpeechTTSEngine(apiKey: "k", model: "m").capabilities.voices == ids)
    }

    // MARK: - ElevenLabs

    @Test func elevenLabsPutsTheVoiceInThePathAndAuthenticatesWithXIAPIKey() throws {
        let request = try ElevenLabsTTSEngine.speechRequest(
            apiKey: "el-test", model: "eleven_flash_v2_5", voice: "voice-abc", text: "hello")

        #expect(request.url?.absoluteString == "https://api.elevenlabs.io/v1/text-to-speech/voice-abc/stream")
        #expect(request.value(forHTTPHeaderField: "xi-api-key") == "el-test")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)  // not Bearer auth

        let body = try json(request)
        #expect(body["text"] as? String == "hello")
        #expect(body["model_id"] as? String == "eleven_flash_v2_5")
        #expect(body["voice"] == nil)  // the voice is the path, not a field
        // Not sent: the default `mp3_44100_128` is what this adapter decodes, and a second place to
        // say so is a second place for the two to drift.
        #expect(body["output_format"] == nil)
    }

    /// The caps are per model (T8), and an unknown model gets the conservative catch-all rather than
    /// the permissive one.
    @Test(arguments: [
        ("eleven_flash_v2_5", 40_000), ("eleven_turbo_v2_5", 40_000), ("eleven_multilingual_v2", 10_000),
        ("eleven_v3", 5_000), ("something_new_they_ship_next_year", 5_000),
    ])
    func elevenLabsCapsInputPerModel(model: String, limit: Int) {
        #expect(ElevenLabsTTSEngine.inputCharacterLimit(forModel: model) == limit)
    }

    @Test func elevenLabsAppliesTheModelsOwnCap() async throws {
        let engine = ElevenLabsTTSEngine(
            apiKey: "el-test", model: "eleven_multilingual_v2", voice: "voice-abc",
            send: { _, _ in
                Issue.record("an over-long input reached the network")
                return Data()
            })
        do {
            _ = try await collect(engine.synthesize(request(text: String(repeating: "a", count: 10_001))))
            Issue.record("an over-long input was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-input-too-long")
            #expect(failure.message.contains("10000"))
            #expect(failure.message.contains("eleven_multilingual_v2"))
        }
    }

    /// The empty-voice rejection is client-side and has its own code: the voice id is this account's,
    /// so there is nothing to fall back to, and POSTing to `…/text-to-speech/` would earn an opaque
    /// 404 instead of an answer a consumer can route on.
    @Test func elevenLabsRefusesToSynthesizeWithoutAVoice() async throws {
        let engine = ElevenLabsTTSEngine(
            apiKey: "el-test", model: "eleven_flash_v2_5", voice: "",
            send: { _, _ in
                Issue.record("a voiceless request reached the network")
                return Data()
            })
        do {
            _ = try await collect(engine.synthesize(request(text: "hello")))
            Issue.record("a voiceless request was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-no-voice")
            #expect(failure.module == .tts)
            #expect(failure.message.contains("ElevenLabs"))
        }
    }

    /// The voice is a *path component* here, not a body field, so its value steers the URL. A
    /// pasted id carrying a separator would silently retarget the request and come back as an
    /// inscrutable 404 — the one failure this adapter already goes out of its way to prevent.
    @Test(arguments: ["../../v1/models", "abc/def", "abc?x=1", "abc#frag", "..", "."])
    func elevenLabsRefusesAVoiceIdThatWouldChangeTheURL(voice: String) async throws {
        let engine = ElevenLabsTTSEngine(
            apiKey: "el-test", model: "eleven_flash_v2_5", voice: voice,
            send: { request, _ in
                Issue.record("a request went to \(request.url?.absoluteString ?? "?")")
                return Data()
            })
        do {
            _ = try await collect(engine.synthesize(request(text: "hello")))
            Issue.record("a URL-steering voice id was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-no-voice")
            #expect(failure.message.contains("URL"))
        }
    }

    /// The whole matrix, including — and this is the half worth pinning — what must *not* be
    /// refused.
    ///
    /// A dot segment survives `appending(path:)` untouched and goes out on the wire verbatim, so a
    /// normalizing proxy resolves it a level up and the request lands somewhere else. A
    /// percent-encoded separator does the opposite: `appending(path:)` escapes the `%` itself, so
    /// `%2F` arrives as the literal `%252F` and merely names a resource nobody has. Refusing that
    /// one would be a guard rejecting ids the endpoint would only 404 — a different failure, and
    /// the wrong one to claim.
    @Test func onlyASeparatorOrADotSegmentCountsAsURLSteering() {
        for steering in ["/", "a/b", "?", "a?x=1", "#", "a#frag", "..", ".", "../..", "a/../b"] {
            #expect(ElevenLabsTTSEngine.steersTheURL(steering), "\(steering) should be refused")
        }
        for inert in ["abc123", "%2F", "%2e%2e", "a%23b", "...", "..a", "a..", "a b", "voice.v2"] {
            #expect(ElevenLabsTTSEngine.steersTheURL(inert) == false, "\(inert) should be accepted")
        }
    }

    /// Nothing to enumerate without a round trip, which is exactly what `capabilities.voices == []`
    /// is contracted to mean.
    @Test func elevenLabsPublishesNoStaticRoster() {
        #expect(ElevenLabsTTSEngine.voices.isEmpty)
        #expect(
            ElevenLabsTTSEngine(apiKey: "k", model: "eleven_flash_v2_5").capabilities.voices.isEmpty)
        #expect(ElevenLabsTTSEngine.supportsVoiceInstructions == false)
    }

    // MARK: - ElevenLabs voice listing (T3)

    @Test func theVoiceListingWalksTheCursorAndKeepsEveryPage() async throws {
        let log = RequestLog()
        let engine = ElevenLabsTTSEngine(
            apiKey: "el-test", model: "eleven_flash_v2_5", voice: "v",
            send: { request, _ in
                log.append(request)
                let token = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "next_page_token" }?.value
                switch token {
                case nil:
                    return Data(
                        #"{"voices":[{"voice_id":"a","name":"Aria","category":"premade"}],"#
                            + #""has_more":true,"next_page_token":"p2"}"#)
                case "p2":
                    return Data(
                        #"{"voices":[{"voice_id":"b","name":"Brian"}],"has_more":false,"#
                            + #""next_page_token":null}"#)
                default:
                    Issue.record("the walk asked for an unexpected page: \(token ?? "nil")")
                    return Data(#"{"voices":[],"has_more":false}"#)
                }
            })

        let voices = try await engine.listVoices()

        try #require(voices.count == 2)
        #expect(voices.map(\.id) == ["a", "b"])
        #expect(voices.map(\.displayName) == ["Aria", "Brian"])
        #expect(voices[0].note == "premade")  // the provider's own word for where it came from
        #expect(voices[1].note == nil)
        // `#require`, not `#expect`: the indexing below would trap rather than fail by name.
        try #require(log.requests.count == 2)
        // v2, page_size=100, and the key on every page.
        #expect(log.requests[0].url?.absoluteString.hasPrefix("https://api.elevenlabs.io/v2/voices") == true)
        #expect(log.requests[0].url?.query()?.contains("page_size=100") == true)
        #expect(log.requests[1].url?.query()?.contains("next_page_token=p2") == true)
        #expect(log.requests[1].value(forHTTPHeaderField: "xi-api-key") == "el-test")
    }

    /// A page without a `next_page_token` ends the walk even when the older `has_more` flag is true.
    @Test func theVoiceListingStopsWhenTheCursorGoesMissing() async throws {
        let engine = ElevenLabsTTSEngine(
            apiKey: "el-test", model: "m", voice: "v",
            send: { _, _ in Data(#"{"voices":[{"voice_id":"a","name":"Aria"}],"has_more":true}"#) })

        #expect(try await engine.listVoices().map(\.id) == ["a"])
    }

    /// A server that pages forever hits a named ceiling rather than paging until the process dies —
    /// and the failure says how many pages and how many voices, never truncating in silence.
    @Test func anEndlesslyPagingServerHitsANamedCeiling() async throws {
        let engine = ElevenLabsTTSEngine(
            apiKey: "el-test", model: "m", voice: "v",
            send: { _, _ in
                Data(#"{"voices":[{"voice_id":"a","name":"Aria"}],"has_more":true,"next_page_token":"next"}"#)
            })
        do {
            _ = try await engine.listVoices()
            Issue.record("an endless pager was followed forever")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-voice-list-too-long")
            #expect(failure.message.contains("\(ElevenLabsTTSEngine.voicePageLimit)"))
        }
    }

    @Test func theVoiceListingNeedsAKey() async throws {
        let engine = ElevenLabsTTSEngine(
            apiKey: "", model: "m", voice: "v",
            send: { _, _ in
                Issue.record("an unauthenticated listing reached the network")
                return Data()
            })
        await #expect(throws: EngineFailure.self) { _ = try await engine.listVoices() }
    }

    /// A captive portal answering 200 with HTML must not decode into "this account has no voices".
    @Test func aNonJSONVoiceListIsNamedRatherThanReadAsAnEmptyRoster() async throws {
        let engine = ElevenLabsTTSEngine(
            apiKey: "el-test", model: "m", voice: "v",
            send: { _, _ in Data("<html>captive portal</html>") })
        do {
            _ = try await engine.listVoices()
            Issue.record("an undecodable voice list was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "bad-response")
            #expect(failure.module == .tts)
            #expect(failure.underlying?.contains("captive portal") == true)
        }
    }

    // MARK: - Google

    @Test func googleSendsTheInteractionsShapeWithTheVoiceInSpeechConfig() throws {
        let request = try GoogleTTSEngine.speechRequest(
            apiKey: "goog-test", model: "gemini-2.5-flash-preview-tts", voice: "Kore", text: "hello",
            style: nil)

        #expect(
            request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "goog-test")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)

        let body = try json(request)
        #expect(body["model"] as? String == "gemini-2.5-flash-preview-tts")
        #expect(body["input"] as? String == "hello")
        #expect(body["stream"] as? Bool == true)
        #expect((body["response_format"] as? [String: Any])?["type"] as? String == "audio")
        let speechConfig = (body["generation_config"] as? [String: Any])?["speech_config"] as? [[String: Any]]
        #expect(speechConfig?.count == 1)
        #expect(speechConfig?.first?["voice"] as? String == "Kore")
        // No `instructions` anywhere: this provider has no such parameter (T9).
        #expect(body["instructions"] == nil)
    }

    /// Gemini 3.8 reads its input as a verbatim transcript, so a director's note in the text would be
    /// spoken aloud. Outside the legacy set the style travels as a `speech_metadata` annotation on
    /// a structured `user_input` item, and the transcript is sent untouched.
    @Test func googleSendsTheStyleAsASpeechMetadataAnnotationOutsideTheLegacyModels() async throws {
        let request = try await Self.googleSpeechRequest(
            model: "gemini-3.8-flash-tts", style: "cheerful", text: "Have a wonderful day!")

        let body = try json(request)
        let input = try #require(body["input"] as? [[String: Any]])
        #expect(input.count == 1)
        #expect(input.first?["type"] as? String == "user_input")
        let content = try #require(input.first?["content"] as? [[String: Any]])
        #expect(content.count == 1)
        #expect(content.first?["type"] as? String == "text")
        #expect(content.first?["text"] as? String == "Have a wonderful day!")
        let annotations = try #require(content.first?["annotations"] as? [[String: Any]])
        #expect(annotations.count == 1)
        #expect(annotations.first?["type"] as? String == "speech_metadata")
        #expect(annotations.first?["style"] as? String == "cheerful")

        let serialized = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(serialized.contains("without reading this instruction aloud") == false)
    }

    /// No style means no annotation at all — not an empty one the model could misread.
    @Test func googleLeavesTheAnnotationOutWhenTheStyleIsBlank() async throws {
        let request = try await Self.googleSpeechRequest(
            model: "gemini-3.8-flash-tts", style: "   ", text: "Have a wonderful day!")

        let input = try #require(try json(request)["input"] as? [[String: Any]])
        let content = try #require(input.first?["content"] as? [[String: Any]])
        #expect(content.first?["text"] as? String == "Have a wonderful day!")
        #expect(content.first?.keys.contains("annotations") == false)
    }

    /// The legacy preview models keep the shipped plain-string input with the director's note.
    @Test func googleKeepsTheDirectorsNoteForTheLegacyModels() async throws {
        let request = try await Self.googleSpeechRequest(
            model: "gemini-3.1-flash-tts-preview", style: "cheerful", text: "Have a wonderful day!")

        #expect(
            try json(request)["input"] as? String
                == GoogleTTSEngine.styledInput(style: "cheerful", text: "Have a wonderful day!"))
    }

    /// The director's note is ported verbatim, wording included — it is the version with shipped
    /// hours behind it, and rewording a prompt is a behavior change wearing a refactor's clothes.
    @Test func googleBakesTheStyleIntoTheSpokenTextAsALabeledDirectorsNote() {
        #expect(
            GoogleTTSEngine.styledInput(style: "cheerful", text: "Have a wonderful day!")
                == "Say in the following style, without reading this instruction aloud — cheerful: "
                + "Have a wonderful day!")
        // Nothing to steer with means the transcript is sent untouched, not prefixed with an empty note.
        #expect(GoogleTTSEngine.styledInput(style: nil, text: "plain") == "plain")
        #expect(GoogleTTSEngine.styledInput(style: "", text: "plain") == "plain")
        #expect(GoogleTTSEngine.styledInput(style: "   ", text: "plain") == "plain")
        #expect(GoogleTTSEngine.supportsVoiceInstructions)  // true *via template*
    }

    @Test func googleCountsTheDirectorsNoteAgainstTheInputCap() async throws {
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "m", voice: "Kore", style: "cheerful",
            send: { _, _ in
                Issue.record("an over-long input reached the network")
                return Data()
            })
        // Under the cap on its own; over it once the note is prepended.
        let text = String(repeating: "a", count: GoogleTTSEngine.inputCharacterLimit)

        do {
            _ = try await collect(engine.synthesize(request(text: text)))
            Issue.record("an over-long input was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-input-too-long")
            #expect(failure.message.contains("32000"))
        }
    }

    @Test func googleRefusesToSynthesizeWithoutAVoice() async throws {
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "m", voice: "", style: nil,
            send: { _, _ in
                Issue.record("a voiceless request reached the network")
                return Data()
            })
        do {
            _ = try await collect(engine.synthesize(request(text: "hello")))
            Issue.record("a voiceless request was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-no-voice")
            #expect(failure.message.contains("Google"))
        }
    }

    /// Transcribed from the speech-generation guide's list; a slip here ships a voice that 400s.
    @Test func googlePublishesItsThirtyDocumentedVoicesWithTheirDescriptors() {
        let ids = GoogleTTSEngine.voices.map(\.id)

        #expect(ids.count == 30)
        #expect(Set(ids).count == 30)  // no duplicates
        #expect(ids.contains("Kore"))
        #expect(ids.contains("Sulafat"))
        #expect(GoogleTTSEngine.voices.first { $0.id == "Kore" }?.note == "Firm")
        #expect(GoogleTTSEngine.voices.allSatisfy { $0.displayName == $0.id && $0.note?.isEmpty == false })
        #expect(GoogleTTSEngine(apiKey: "k", model: "m").capabilities.voices == ids)
        #expect(GoogleTTSEngine(apiKey: "k", model: "m").capabilities.defaultVoice == nil)
    }

    // MARK: - Google account voices (Voices API)

    @Test func theGoogleVoiceListingPagesWithTheDocumentedQueryAndTheKey() async throws {
        let log = RequestLog()
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "gemini-3.8-flash-tts", voice: "", style: nil,
            send: { request, _ in
                log.append(request)
                return log.requests.count == 1
                    ? Data(#"{"voices":[{"id":"a"}],"next_page_token":"p+2="}"#)
                    : Data(#"{"voices":[{"id":"b"}]}"#)
            })

        _ = try await engine.fetchVoices()

        try #require(log.requests.count == 2)
        for request in log.requests {
            #expect(request.httpMethod == "GET")
            #expect(request.url?.host() == "generativelanguage.googleapis.com")
            #expect(request.url?.path() == "/v1beta/voices")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "goog-test")
        }
        let firstURL = try #require(log.requests[0].url)
        let first = try #require(URLComponents(url: firstURL, resolvingAgainstBaseURL: false))
        #expect(first.queryItems?.first { $0.name == "page_size" }?.value == "1000")
        #expect(first.queryItems?.contains { $0.name == "page_token" } == false)
        // `+` and `=` travel encoded, so the server cannot read the token's `+` as a space.
        #expect(log.requests[1].url?.query() == "page_size=1000&page_token=p%2B2%3D")
    }

    @Test func theGoogleVoiceListingKeepsEveryPageAndReadsTheSnakeCaseFields() async throws {
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "gemini-3.8-flash-tts", voice: "", style: nil,
            send: { request, _ in
                let token = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "page_token" }?.value
                switch token {
                case nil:
                    return Data(
                        #"{"voices":[{"id":"lib_fr","display_name":"Camille","type":"prebuilt","#
                            + #""language_code":"fr-FR","gender":"female","accent":"Parisian","#
                            + #""description":"Soft"}],"next_page_token":"p2"}"#)
                case "p2":
                    return Data(
                        #"{"voices":[{"id":"voice_abc","type":"prompted","model":"gemini-3.8-flash-tts"},"#
                            + #"{"display_name":"no id"}],"next_page_token":""}"#)
                default:
                    Issue.record("the walk asked for an unexpected page: \(token ?? "nil")")
                    return Data(#"{}"#)
                }
            })

        let voices = try await engine.fetchVoices()

        #expect(
            voices == [
                GoogleVoice(
                    id: "lib_fr", displayName: "Camille", type: "prebuilt", languageCode: "fr-FR",
                    gender: "female", accent: "Parisian", description: "Soft", model: nil),
                // No display_name: the id stands in, so a picker never shows a blank row.
                GoogleVoice(
                    id: "voice_abc", displayName: "voice_abc", type: "prompted", languageCode: nil,
                    gender: nil, accent: nil, description: nil, model: "gemini-3.8-flash-tts"),
            ])
    }

    /// A page with no `voices` array is a page of zero voices, not a failure.
    @Test func aGooglePageWithoutVoicesIsEmpty() async throws {
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "m", voice: "", style: nil,
            send: { _, _ in Data(#"{}"#) })

        #expect(try await engine.fetchVoices().isEmpty)
    }

    @Test func anEndlessGoogleCursorHitsANamedCeilingAfterExactlyTenPages() async throws {
        let log = RequestLog()
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "m", voice: "", style: nil,
            send: { request, _ in
                log.append(request)
                return Data(#"{"voices":[{"id":"a"}],"next_page_token":"next"}"#)
            })
        do {
            _ = try await engine.fetchVoices()
            Issue.record("an endless pager was followed forever")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-voice-list-too-long")
            #expect(
                failure.message
                    == "Google is still reporting more voices after 10 pages of 1000 (10 collected); "
                    + "the roster was not truncated silently — stopping instead.")
        }
        #expect(log.requests.count == GoogleTTSEngine.voicePageLimit)
        #expect(GoogleTTSEngine.voicePageLimit == 10)
    }

    @Test func aNonJSONGoogleVoiceListIsNamedRatherThanReadAsAnEmptyRoster() async throws {
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "m", voice: "", style: nil,
            send: { _, _ in Data("<html>captive portal</html>") })
        do {
            _ = try await engine.fetchVoices()
            Issue.record("an undecodable voice list was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "bad-response")
            #expect(failure.message.contains("Google"))
        }
    }

    @Test func designingAGoogleVoiceSendsAStoredPromptedVoiceForTheEnginesModel() async throws {
        let log = RequestLog()
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "gemini-3.8-flash-lite-tts", voice: "", style: nil,
            send: { request, _ in
                log.append(request)
                return Data(
                    #"{"id":"voice_new","display_name":"Astronomer","type":"prompted","#
                        + #""model":"gemini-3.8-flash-lite-tts","sample_audio":{"data":"AAAA"}}"#)
            })

        let voice = try await engine.designVoice(
            displayName: " Astronomer ", description: "A warm, thoughtful astronomer.\n")

        #expect(voice.id == "voice_new")
        #expect(voice.displayName == "Astronomer")
        let request = try #require(log.requests.first)
        #expect(log.requests.count == 1)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/voices")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "goog-test")
        let body = try json(request)
        #expect(body["store"] as? Bool == true)
        let sent = try #require(body["voice"] as? [String: Any])
        #expect(sent["type"] as? String == "prompted")
        #expect(sent["model"] as? String == "gemini-3.8-flash-lite-tts")
        #expect(sent["display_name"] as? String == "Astronomer")
        #expect((sent["prompted"] as? [String: Any])?["input"] as? String == "A warm, thoughtful astronomer.")
        #expect(sent["gender"] == nil)
        #expect(sent["language_code"] == nil)
    }

    @Test(arguments: [("", "a description", "name"), ("Name", "  \n", "description")])
    func aBlankGoogleVoiceDesignFieldIsRefusedWithoutARequest(
        name: String, description: String, field: String
    ) async throws {
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "gemini-3.8-flash-tts", voice: "", style: nil,
            send: { _, _ in
                Issue.record("a blank voice design reached the network")
                return Data()
            })
        do {
            _ = try await engine.designVoice(displayName: name, description: description)
            Issue.record("a blank voice design was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-bad-request")
            #expect(failure.message.contains(field))
        }
    }

    @Test func aCreatedGoogleVoiceWithoutAnIdIsABadResponse() async throws {
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "gemini-3.8-flash-tts", voice: "", style: nil,
            send: { _, _ in Data(#"{"display_name":"Astronomer"}"#) })
        do {
            _ = try await engine.designVoice(displayName: "Astronomer", description: "warm")
            Issue.record("a voice without an id was returned")
        } catch let failure as EngineFailure {
            #expect(failure.code == "bad-response")
        }
    }

    @Test func deletingAGoogleVoiceSendsDeleteWithTheIdAsOnePathSegment() async throws {
        let log = RequestLog()
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: "m", voice: "", style: nil,
            send: { request, _ in
                log.append(request)
                return Data()
            })

        try await engine.deleteVoice(id: "voice_abc")
        try await engine.deleteVoice(id: "../models")

        try #require(log.requests.count == 2)
        #expect(log.requests[0].httpMethod == "DELETE")
        #expect(
            log.requests[0].url?.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/voices/voice_abc")
        #expect(log.requests[0].value(forHTTPHeaderField: "x-goog-api-key") == "goog-test")
        // A separator in the id stays inside the segment rather than retargeting the request.
        #expect(
            log.requests[1].url?.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/voices/..%2Fmodels")
    }

    @Test func everyGoogleAccountCallNeedsAKey() async throws {
        let engine = GoogleTTSEngine(
            apiKey: "", model: "m", voice: "", style: nil,
            send: { _, _ in
                Issue.record("an unauthenticated account call reached the network")
                return Data()
            })
        for call in [
            { _ = try await engine.fetchVoices() },
            { _ = try await engine.designVoice(displayName: "n", description: "d") },
            { try await engine.deleteVoice(id: "voice_abc") },
        ] as [@Sendable () async throws -> Void] {
            do {
                try await call()
                Issue.record("a keyless account call was accepted")
            } catch let failure as EngineFailure {
                #expect(failure.code == "missing-api-key")
            }
        }
    }

    // MARK: - Google response decoding

    /// The generated audio is in the *newest* step's *last* audio block. An envelope carrying an
    /// earlier step's audio, or a non-audio block after it, must not win.
    @Test func googleReadsTheNewestStepsLastAudioBlock() async throws {
        let envelope = """
            {"steps":[
              {"content":[{"type":"audio","data":"\(Self.base64PCM(value: 1_000))","mime_type":"audio/l16",
                           "sample_rate":16000}]},
              {"content":[{"type":"text","data":"ignored"},
                          {"type":"audio","data":"\(Self.base64PCM(value: 8_000))","mime_type":"audio/l16",
                           "sample_rate":24000}]}
            ]}
            """
        let chunk = try await GoogleTTSEngine.decodeAudio(Data(envelope))

        #expect(chunk.sampleRate == 24_000)  // the newest step's, not the first's
        #expect(abs((chunk.samples.first ?? 0) - Float(8_000) / Float(32_768)) < 0.001)
    }

    /// `output_audio` is an SDK convenience the raw HTTP response may omit — a fallback, never the
    /// first place to look.
    @Test func googleFallsBackToOutputAudioWhenTheStepsCarryNone() async throws {
        let envelope = """
            {"steps":[{"content":[{"type":"text","data":"no audio here"}]}],
             "output_audio":{"type":"audio","data":"\(Self.base64PCM(value: 4_000))","sample_rate":24000}}
            """
        let chunk = try await GoogleTTSEngine.decodeAudio(Data(envelope))

        #expect(chunk.sampleRate == 24_000)
        #expect(abs((chunk.samples.first ?? 0) - Float(4_000) / Float(32_768)) < 0.001)
    }

    /// Raw PCM is recognized by `l16`, by `pcm`, and by no mime type at all — and an absent
    /// `sample_rate` means the documented 24 kHz default.
    @Test(arguments: ["audio/l16", "audio/pcm", "AUDIO/L16;rate=24000", ""])
    func googleTreatsEveryPCMSpellingAsHeaderlessSamples(mime: String) async throws {
        let mimeField = mime.isEmpty ? "" : #""mime_type":"\#(mime)","#
        let envelope = """
            {"output_audio":{"type":"audio",\(mimeField)"data":"\(Self.base64PCM(value: 2_000))"}}
            """
        let chunk = try await GoogleTTSEngine.decodeAudio(Data(envelope))

        #expect(chunk.sampleRate == 24_000)  // the documented default, with no metadata to say otherwise
        #expect(chunk.samples.count == 1)
        #expect(abs((chunk.samples.first ?? 0) - Float(2_000) / Float(32_768)) < 0.001)
    }

    /// Gemini 3.8 answers `audio/wav` by default: a RIFF container, decoded at its own rate. Read as
    /// raw PCM, the 44-byte header would play as a click, lengthen the take and take the 24 kHz default.
    @Test func googleDecodesAWAVBlockThroughItsContainer() async throws {
        let wav = WAVCodec.wavData(from: [0.25, -0.25, 0.5, -0.5], sampleRate: 16_000)
        let envelope = """
            {"steps":[{"content":[{"type":"audio","data":"\(wav.base64EncodedString())","mime_type":"audio/wav"}]}]}
            """
        let chunk = try await GoogleTTSEngine.decodeAudio(Data(envelope))

        #expect(chunk.sampleRate == 16_000)
        #expect(chunk.samples.count == 4)
    }

    @Test func googleUsesTheMimeRateWhenJSONOmitsIt() async throws {
        let envelope = """
            {"output_audio":{"type":"audio","data":"\(Self.base64PCM(value: 2_000))",
             "mime_type":"audio/l16;codec=pcm;rate=16000"}}
            """
        let chunk = try await GoogleTTSEngine.decodeAudio(Data(envelope))
        #expect(chunk.sampleRate == 16_000)
    }

    /// T8's correction: the `channels` field is honored rather than hardcoded to mono. Getting this
    /// wrong is silent corruption — a stereo answer read as mono plays at double speed.
    @Test func googleHonorsTheChannelCountInsteadOfAssumingMono() async throws {
        // Four Int16 samples: as stereo that is two frames, L=+8000/R=0 then L=0/R=+8000, each of
        // which averages to half amplitude.
        let interleaved = Self.base64PCM(values: [8_000, 0, 0, 8_000])
        let envelope = """
            {"output_audio":{"type":"audio","data":"\(interleaved)","mime_type":"audio/l16",
             "sample_rate":24000,"channels":2}}
            """
        let stereo = try await GoogleTTSEngine.decodeAudio(Data(envelope))

        try #require(stereo.samples.count == 2)  // frames, not samples — the speed check
        let expected = Float(8_000) / Float(32_768) / 2
        #expect(abs(stereo.samples[0] - expected) < 0.001)
        #expect(abs(stereo.samples[1] - expected) < 0.001)

        // The same bytes with the field absent are four mono samples, which is the shipped default.
        let mono = try await GoogleTTSEngine.decodeAudio(
            Data(#"{"output_audio":{"type":"audio","data":"\#(interleaved)","mime_type":"audio/l16"}}"#))
        #expect(mono.samples.count == 4)
    }

    /// `channels` is the provider's number arriving as an unvalidated `Int`, and it multiplies into
    /// a frame stride — `Int.max * 2` is an arithmetic overflow, which in a consumer's process is a
    /// crash, not an error. Bounded, and the refusal names what it got.
    @Test(arguments: [0, -1, 9, Int.max, Int.min])
    func googleRefusesAnImpossibleChannelCountInsteadOfTrappingOnIt(channels: Int) async throws {
        let envelope = """
            {"output_audio":{"type":"audio","data":"\(Self.base64PCM(values: [1, 2, 3, 4]))",
             "mime_type":"audio/l16","channels":\(channels)}}
            """
        do {
            _ = try await GoogleTTSEngine.decodeAudio(Data(envelope))
            Issue.record("channels=\(channels) was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-unsupported-buffer")
            #expect(failure.message.contains("\(channels)"))
        }
        #expect(GoogleTTSEngine.supportedChannelRange == 1...8)
    }

    /// The headerless branch is the one place a rate reaches a consumer straight out of the
    /// provider's JSON — no container was opened, so nothing else can have rejected it. The sibling
    /// of the `channels` check above, and of the one the shared decoder makes on the container path.
    ///
    /// A floor and no ceiling, deliberately: zero and negative are not rates, while a merely
    /// implausible one is still the endpoint's own answer and this package has no standing to
    /// second-guess it.
    @Test(arguments: [0, -1, Int.min])
    func googleRefusesAPCMBlockThatDeclaresNoRate(rate: Int) async throws {
        let envelope = """
            {"output_audio":{"type":"audio","data":"\(Self.base64PCM(values: [1_000, 2_000]))",
             "mime_type":"audio/l16","sample_rate":\(rate)}}
            """
        do {
            _ = try await GoogleTTSEngine.decodeAudio(Data(envelope))
            Issue.record("sample_rate=\(rate) was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-unsupported-buffer")
            #expect(failure.message.contains("\(rate)"))
        }
    }

    /// An audio block that is present but carries nothing decodable is a *failure*, not a successful
    /// synthesis of silence — `Data(base64Encoded: "")` succeeds, so this needs its own guard, and
    /// it must not borrow the "no audio block" message, which points a debugger somewhere else.
    @Test(arguments: [
        (#"{"output_audio":{"type":"audio","data":""}}"#, "empty"),
        (#"{"output_audio":{"type":"audio","data":"!!!not base64!!!"}}"#, "undecodable"),
    ])
    func googleNamesAnAudioBlockThatCarriesNothing(envelope: String, wording: String) async throws {
        do {
            _ = try await GoogleTTSEngine.decodeAudio(Data(envelope))
            Issue.record("an empty audio block was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-empty-audio")
            #expect(failure.message.contains(wording))
        }
    }

    /// Fewer bytes than one frame is the same thing: zero samples reaching a consumer as a
    /// successful synthesis looks like broken playback rather than a bad response.
    @Test func googleNamesAPCMPayloadShorterThanOneFrame() async throws {
        let envelope = #"{"output_audio":{"type":"audio","data":"AA==","mime_type":"audio/l16"}}"#
        do {
            _ = try await GoogleTTSEngine.decodeAudio(Data(envelope))
            Issue.record("a single byte was accepted as audio")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-empty-audio")
        }
    }

    @Test func googleNamesAnEnvelopeThatCarriesNoAudio() async throws {
        do {
            _ = try await GoogleTTSEngine.decodeAudio(
                Data(#"{"steps":[{"content":[{"type":"text","data":"sorry"}]}]}"#))
            Issue.record("an audioless envelope was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-no-audio")
            #expect(failure.module == .tts)
        }
    }

    @Test func googleNamesABodyThatIsNotAnInteractionsResponse() async throws {
        do {
            _ = try await GoogleTTSEngine.decodeAudio(Data("<html>captive portal</html>"))
            Issue.record("HTML was accepted as an Interactions response")
        } catch let failure as EngineFailure {
            #expect(failure.code == "bad-response")
            #expect(failure.underlying?.contains("captive portal") == true)
        }
    }

    // MARK: - Google key probe (the first one)

    /// The probe's whole reason for existing: Gemini answers an invalid key with **400**, the same
    /// status the junk-body idiom reads as success. So the body decides, and the machine-readable
    /// `reason` is matched before the prose.
    @Test func googleReadsAnInvalidKeyOutOfA400ThatWouldOtherwiseLookLikeSuccess() {
        let keyBody = Data(
            #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","#
                + #""status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#)
        #expect(name(GoogleTTSEngine.keyVerdict(status: 400, body: keyBody)) == "invalid")

        // A 400 about the *body* — which is what `{}` earns from an authenticated caller — is the
        // success signal, exactly as the junk-audio probe reads one.
        let bodyBody = Data(
            #"{"error":{"code":400,"message":"Invalid JSON payload received. Unknown name \"\": Root "#
                + #"element must be a message.","status":"INVALID_ARGUMENT"}}"#)
        #expect(name(GoogleTTSEngine.keyVerdict(status: 400, body: bodyBody)) == "valid")
    }

    @Test(arguments: [
        (200, "valid"), (401, "invalid"), (403, "invalid"),
        (404, "unreachable"), (429, "unreachable"), (500, "unreachable"),
    ])
    func theGoogleProbeMapsTheRestOfTheStatusMatrix(status: Int, expected: String) {
        #expect(name(GoogleTTSEngine.keyVerdict(status: status, body: Data())) == expected)
    }

    /// Matched on the stable half first. Either spelling is enough, and neither is confused by an
    /// ordinary body.
    @Test func onlyAKeyComplaintCountsAsAKeyComplaint() {
        #expect(GoogleTTSEngine.namesAnInvalidKey(Data(#"{"error":{"status":"API_KEY_INVALID"}}"#)))
        #expect(GoogleTTSEngine.namesAnInvalidKey(Data("API key not valid. Please pass a valid API key.")))
        #expect(GoogleTTSEngine.namesAnInvalidKey(Data(#"{"error":{"message":"Unknown name"}}"#)) == false)
        #expect(GoogleTTSEngine.namesAnInvalidKey(Data()) == false)
    }

    @Test func a404OnTheProbeIsAboutTheEndpointNotTheKey() throws {
        let verdict = GoogleTTSEngine.keyVerdict(status: 404, body: Data())
        guard case .unreachable(let message) = verdict else {
            Issue.record("a 404 was read as a statement about the key: \(verdict)")
            return
        }
        #expect(message.contains("generativelanguage.googleapis.com"))
    }

    // MARK: - xAI

    @Test func xaiSendsNoModelFieldAndAsksForMP3() throws {
        let request = try XAITTSEngine.speechRequest(apiKey: "xai-test", voice: "eve", text: "hello")

        #expect(request.url?.absoluteString == "https://api.x.ai/v1/tts")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer xai-test")

        let body = try json(request)
        #expect(body["text"] as? String == "hello")
        #expect(body["voice_id"] as? String == "eve")
        #expect(body["language"] as? String == "auto")
        #expect((body["output_format"] as? [String: Any])?["codec"] as? String == "mp3")
        // The endpoint serves one model and takes no model parameter at all.
        #expect(body["model"] == nil)
        #expect(body["model_id"] == nil)
        #expect(body["instructions"] == nil)
        #expect(body["voice"] == nil)  // it is `voice_id`, not `voice`
    }

    @Test func xaiCapsInputAtFifteenThousandCharacters() async throws {
        #expect(XAITTSEngine.inputCharacterLimit == 15_000)
        let engine = XAITTSEngine(
            apiKey: "xai-test", voice: "eve",
            send: { _, _ in
                Issue.record("an over-long input reached the network")
                return Data()
            })
        do {
            _ = try await collect(engine.synthesize(request(text: String(repeating: "a", count: 15_001))))
            Issue.record("an over-long input was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-input-too-long")
            #expect(failure.message.contains("15000"))
            #expect(failure.message.contains("15001"))
        }
    }

    @Test func xaiPublishesItsFiveBuiltInVoicesButAcceptsClonedOnes() {
        let ids = XAITTSEngine.voices.map(\.id)

        #expect(ids == ["eve", "ara", "leo", "rex", "sal"])
        #expect(XAITTSEngine.voices.first?.note == "Default")
        #expect(XAITTSEngine.defaultVoice == "eve")
        #expect(XAITTSEngine.supportsVoiceInstructions == false)
        // The capabilities carry the built-in wire roster; callers may still pass a cloned id
        // explicitly because the endpoint accepts voices outside this list.
        #expect(XAITTSEngine(apiKey: "k").capabilities.voices == ids)
    }

    @Test func xaiFallsBackToTheEndpointsOwnDefaultVoice() async throws {
        let log = RequestLog()
        let engine = XAITTSEngine(
            apiKey: "xai-test", voice: "",
            send: { request, _ in
                log.append(request)
                return AudioBytesDecoderTests.mp3Fixture
            })
        _ = try await collect(engine.synthesize(request(text: "hello")))

        #expect(try json(#require(log.requests.first))["voice_id"] as? String == "eve")
    }

    // MARK: - OpenRouter

    @Test func openRouterSendsAnExplicitMP3FormatBecauseItsDefaultIsHeaderlessPCM() throws {
        let request = try OpenRouterTTSEngine.speechRequest(
            apiKey: "or-test", model: "minimax/speech-2.8-hd", voice: "voice-x", style: nil, text: "hello")

        #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/audio/speech")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer or-test")

        let body = try json(request)
        #expect(body["model"] as? String == "minimax/speech-2.8-hd")
        #expect(body["input"] as? String == "hello")
        #expect(body["voice"] as? String == "voice-x")
        // Not optional here the way it is on OpenAI's endpoint: the default is headerless PCM, which
        // no container-sniffing decoder can read.
        #expect(body["response_format"] as? String == "mp3")
    }

    /// Model-conditional passthrough (T9), correcting the shipped client's "the endpoint has none".
    /// `instructions` is OpenAI's field; a strict vendor could 400 on it, so it goes only where it
    /// belongs — and a style that cannot be delivered is dropped rather than failing the utterance.
    @Test func openRouterPassesInstructionsOnlyToModelsThatTakeThem() throws {
        let openAI = try OpenRouterTTSEngine.speechRequest(
            apiKey: "or-test", model: "openai/gpt-4o-mini-tts", voice: "alloy", style: "warmly",
            text: "hello")
        #expect(try json(openAI)["instructions"] as? String == "warmly")

        for model in ["minimax/speech-2.8-hd", "microsoft/mai-voice-2", "hexgrad/kokoro-82m"] {
            let request = try OpenRouterTTSEngine.speechRequest(
                apiKey: "or-test", model: model, voice: "v", style: "warmly", text: "hello")
            #expect(try json(request)["instructions"] == nil)
            #expect(OpenRouterTTSEngine.supportsVoiceInstructions(forModel: model) == false)
        }
        #expect(OpenRouterTTSEngine.supportsVoiceInstructions(forModel: "openai/gpt-4o-mini-tts"))
    }

    /// The MiniMax+alloy pairing, gone: a default is offered only where the routed vendor is one
    /// this engine also speaks to natively, so the value is that adapter's own receipted constant.
    @Test func openRouterDefaultsItsVoicePerModelAndNeverAcrossVendors() {
        #expect(OpenRouterTTSEngine.defaultVoice(forModel: "openai/gpt-4o-mini-tts") == "alloy")
        #expect(OpenRouterTTSEngine.defaultVoice(forModel: "x-ai/grok-voice-tts-1.0") == "eve")

        for model in [
            "minimax/speech-2.8-hd", "minimax/speech-2.8-turbo", "microsoft/mai-voice-2",
            "google/gemini-3.1-flash-tts-preview", "hexgrad/kokoro-82m",
        ] {
            #expect(OpenRouterTTSEngine.defaultVoice(forModel: model) == nil)
        }
    }

    /// And a model with no default fails by name rather than being paired with another vendor's
    /// voice — the whole point of T8's correction.
    @Test func openRouterRefusesToInventAVoiceForAVendorItDoesNotKnow() async throws {
        let engine = OpenRouterTTSEngine(
            apiKey: "or-test", model: "minimax/speech-2.8-hd", voice: "", style: nil,
            send: { _, _ in
                Issue.record("a voiceless request reached the network")
                return Data()
            })
        do {
            _ = try await collect(engine.synthesize(request(text: "hello")))
            Issue.record("a voiceless request was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "tts-no-voice")
            #expect(failure.message.contains("minimax/speech-2.8-hd"))
        }
    }

    @Test func openRouterEnforcesNoInputCapOfItsOwn() {
        // The limit belongs to whichever vendor the model routes to; inventing one here would refuse
        // text a vendor would have accepted.
        #expect(OpenRouterTTSEngine.inputCharacterLimit == nil)
    }

    // MARK: - The shared adapter contract

    /// T2: these are whole-response engines. Exactly one chunk, carrying the *decoder's* rate rather
    /// than the capability's hint, and then the stream finishes.
    @Test func everyCloudAdapterYieldsExactlyOneChunkThenFinishes() async throws {
        let mp3 = AudioBytesDecoderTests.mp3Fixture
        let streams: [(String, AsyncThrowingStream<TTSChunk, Error>)] = [
            (
                "OpenAI",
                OpenAISpeechTTSEngine(
                    apiKey: "k", model: "gpt-4o-mini-tts", voice: "marin", style: nil,
                    send: { _, _ in mp3 }
                ).synthesize(request(text: "hello"))
            ),
            (
                "ElevenLabs",
                ElevenLabsTTSEngine(
                    apiKey: "k", model: "eleven_flash_v2_5", voice: "v", send: { _, _ in mp3 }
                ).synthesize(request(text: "hello"))
            ),
            (
                "xAI",
                XAITTSEngine(apiKey: "k", voice: "eve", send: { _, _ in mp3 })
                    .synthesize(request(text: "hello"))
            ),
            (
                "OpenRouter",
                OpenRouterTTSEngine(
                    apiKey: "k", model: "minimax/speech-2.8-hd", voice: "v", style: nil,
                    send: { _, _ in mp3 }
                ).synthesize(request(text: "hello"))
            ),
            (
                "Google",
                GoogleTTSEngine(
                    apiKey: "k", model: "m", voice: "Kore", style: nil,
                    send: { _, _ in
                        Data(
                            """
                            {"output_audio":{"type":"audio","data":"\(Self.base64PCM(value: 6_000))",
                             "mime_type":"audio/l16","sample_rate":24000}}
                            """)
                    }
                ).synthesize(request(text: "hello"))
            ),
        ]

        for (provider, stream) in streams {
            let chunks = try await collect(stream)
            #expect(chunks.count == 1, "\(provider) yielded \(chunks.count) chunks")
            #expect(chunks.first?.samples.isEmpty == false, "\(provider) yielded no samples")
            #expect((chunks.first?.sampleRate ?? 0) > 0, "\(provider) yielded no sample rate")
        }
    }

    /// The four MP3 adapters report 22 050 Hz for this fixture — the rate LAME encoded it at — and
    /// *not* the 24 000/44 100 their capabilities advertise. That is the contract: the hint sizes a
    /// graph before the first buffer, the chunk is the authority once one exists.
    @Test func theChunksRateComesFromTheDecoderNotFromTheCapability() async throws {
        let engine = ElevenLabsTTSEngine(
            apiKey: "k", model: "eleven_flash_v2_5", voice: "v",
            send: { _, _ in AudioBytesDecoderTests.mp3Fixture })

        #expect(engine.capabilities.outputSampleRate == 44_100)
        let chunks = try await collect(engine.synthesize(request(text: "hello")))
        #expect(chunks.first?.sampleRate == 22_050)
    }

    @Test func streamingCloudAdaptersAdvertiseStreamingWhileUnaryXAIStaysFalse() {
        let streaming = [
            OpenAISpeechTTSEngine(apiKey: "k", model: "m").capabilities,
            ElevenLabsTTSEngine(apiKey: "k", model: "m").capabilities,
            GoogleTTSEngine(apiKey: "k", model: "m").capabilities,
            OpenRouterTTSEngine(apiKey: "k", model: "m").capabilities,
        ]
        #expect(streaming.allSatisfy { $0.streamingAudioOut == true })
        #expect(XAITTSEngine(apiKey: "k").capabilities.streamingAudioOut == false)
    }

    @Test func capabilitiesCarryOpenAIAndXAIWireFacts() {
        let openAI = OpenAISpeechTTSEngine(apiKey: "k", model: "m").capabilities
        #expect(openAI.voices == OpenAISpeechTTSEngine.voices.map(\.id))
        #expect(openAI.defaultVoice == OpenAISpeechTTSEngine.defaultVoice)
        #expect(openAI.supportsVoiceInstructions == OpenAISpeechTTSEngine.supportsVoiceInstructions)
        #expect(openAI.inputCharacterLimit == OpenAISpeechTTSEngine.inputCharacterLimit)

        let xAI = XAITTSEngine(apiKey: "k").capabilities
        #expect(xAI.voices == XAITTSEngine.voices.map(\.id))
        #expect(xAI.defaultVoice == XAITTSEngine.defaultVoice)
        #expect(xAI.supportsVoiceInstructions == XAITTSEngine.supportsVoiceInstructions)
        #expect(xAI.inputCharacterLimit == XAITTSEngine.inputCharacterLimit)
    }

    /// A missing key is answered without a round trip, on every adapter, with the code the consumer
    /// already routes on.
    @Test func noAdapterSendsAnUnauthenticatedRequest() async throws {
        let refuse: @Sendable (URLRequest, Duration) async throws -> Data = { _, _ in
            Issue.record("an unauthenticated request reached the network")
            return Data()
        }
        let streams: [AsyncThrowingStream<TTSChunk, Error>] = [
            OpenAISpeechTTSEngine(apiKey: "", model: "m", voice: "marin", style: nil, send: refuse)
                .synthesize(request(text: "hello")),
            ElevenLabsTTSEngine(apiKey: "", model: "m", voice: "v", send: refuse)
                .synthesize(request(text: "hello")),
            GoogleTTSEngine(apiKey: "", model: "m", voice: "Kore", style: nil, send: refuse)
                .synthesize(request(text: "hello")),
            XAITTSEngine(apiKey: "", voice: "eve", send: refuse).synthesize(request(text: "hello")),
            OpenRouterTTSEngine(apiKey: "", model: "m", voice: "v", style: nil, send: refuse)
                .synthesize(request(text: "hello")),
        ]

        for stream in streams {
            do {
                _ = try await collect(stream)
                Issue.record("a keyless request was accepted")
            } catch let failure as EngineFailure {
                #expect(failure.code == "missing-api-key")
                #expect(failure.module == .tts)
            }
        }
        // And each one says so without a network round trip when asked directly.
        #expect(name(await OpenAISpeechTTSEngine(apiKey: "", model: "m").verifyAPIKey()) == "invalid")
        #expect(name(await ElevenLabsTTSEngine(apiKey: "", model: "m").verifyAPIKey()) == "invalid")
        #expect(name(await GoogleTTSEngine(apiKey: "", model: "m").verifyAPIKey()) == "invalid")
        #expect(name(await XAITTSEngine(apiKey: "").verifyAPIKey()) == "invalid")
        #expect(name(await OpenRouterTTSEngine(apiKey: "", model: "m").verifyAPIKey()) == "invalid")
    }

    /// Nothing to say is the caller's mistake on every adapter, named client-side rather than paid
    /// for: an endpoint asked to synthesize an empty string bills a request to answer with silence,
    /// and "nothing came out" is the hardest bug class to trace back to an empty string.
    @Test(arguments: ["", "   ", "\n\t"])
    func noAdapterPaysForARequestWithNothingToSay(text: String) async throws {
        let refuse: @Sendable (URLRequest, Duration) async throws -> Data = { _, _ in
            Issue.record("an empty request reached the network")
            return Data()
        }
        let streams: [AsyncThrowingStream<TTSChunk, Error>] = [
            OpenAISpeechTTSEngine(apiKey: "k", model: "m", voice: "marin", style: nil, send: refuse)
                .synthesize(request(text: text)),
            ElevenLabsTTSEngine(apiKey: "k", model: "m", voice: "v", send: refuse)
                .synthesize(request(text: text)),
            GoogleTTSEngine(apiKey: "k", model: "m", voice: "Kore", style: nil, send: refuse)
                .synthesize(request(text: text)),
            XAITTSEngine(apiKey: "k", voice: "eve", send: refuse).synthesize(request(text: text)),
            OpenRouterTTSEngine(
                apiKey: "k", model: "openai/gpt-4o-mini-tts", voice: "v", style: nil, send: refuse
            ).synthesize(request(text: text)),
        ]
        for stream in streams {
            do {
                _ = try await collect(stream)
                Issue.record("an empty request was accepted")
            } catch let failure as EngineFailure {
                #expect(failure.code == "tts-empty-text")
                #expect(failure.module == .tts)
            }
        }
    }

    /// Every adapter's cap goes through one function, and that function counts Swift `Character`s —
    /// grapheme clusters, what a user would call a character. Pinned at the boundary and with
    /// multi-byte input, because the three plausible spellings are one-word edits apart and only
    /// this one is right:
    ///
    /// - `text.count` (this): a family emoji is 1, matching how a user counts.
    /// - `text.unicodeScalars.count`: the same emoji is 7, so a cap would bite 7× early.
    /// - `text.utf8.count`: it is 25, so 25× early.
    ///
    /// Grapheme counting is also the *permissive* reading wherever an endpoint counts scalars, and
    /// permissive is the right side to err on: over-counting refuses text the endpoint would have
    /// taken, while under-counting costs at worst one provider 400 carrying that provider's own
    /// explanation.
    @Test func theInputCapCountsGraphemeClustersAndAllowsExactlyTheLimit() throws {
        let family = "👨‍👩‍👧‍👦"  // one Character, 7 scalars, 25 UTF-8 bytes
        #expect(family.count == 1)
        #expect(family.unicodeScalars.count == 7)
        #expect(family.utf8.count == 25)

        let limit = 4
        // cap−1 and cap both go through untouched: the check is `>`, not `>=`.
        for count in [limit - 1, limit] {
            let text = String(repeating: family, count: count)
            #expect(try CloudTTS.checkedInput(text, limit: limit, provider: "p", detail: "d") == text)
        }
        do {
            _ = try CloudTTS.checkedInput(
                String(repeating: family, count: limit + 1), limit: limit, provider: "p", detail: "d")
            Issue.record("a text one grapheme past the cap was accepted")
        } catch {
            #expect(error.code == "tts-input-too-long")
            // The limit, the actual length, and the ask — a cap that only says "too long" is worse
            // than no cap.
            #expect(error.message.contains("\(limit)"))
            #expect(error.message.contains("\(limit + 1)"))
        }
        // And no cap means no cap, whatever the length — OpenRouter's case.
        let long = String(repeating: family, count: 1_000)
        #expect(try CloudTTS.checkedInput(long, limit: nil, provider: "p", detail: "d") == long)
    }

    /// The table `cancel(_:)` and the post-registration re-check both consult: a registration is
    /// live until it is cancelled, superseded, or released, and never after.
    @Test func theInFlightTableTracksExactlyOneLiveRegistrationPerRequest() async throws {
        let inFlight = TTSRequestStream.InFlight()
        let id = TTSRequestID(rawValue: "one")
        let (_, first) = AsyncThrowingStream<TTSChunk, Error>.makeStream()
        let (_, second) = AsyncThrowingStream<TTSChunk, Error>.makeStream()

        let firstToken = inFlight.adopt(first, for: id)
        #expect(inFlight.isLive(id, token: firstToken))

        // Superseding retires the first registration without disturbing the second.
        let secondToken = inFlight.adopt(second, for: id)
        #expect(firstToken != secondToken)
        #expect(inFlight.isLive(id, token: firstToken) == false)
        #expect(inFlight.isLive(id, token: secondToken))

        // A superseded run unwinding must not clear its successor.
        inFlight.release(id, token: firstToken)
        #expect(inFlight.isLive(id, token: secondToken))

        inFlight.cancel(id)
        #expect(inFlight.isLive(id, token: secondToken) == false)
        inFlight.cancel(id)  // idempotent
    }

    @Test func availabilityIsAKeyCheckAndNotARoundTrip() async {
        #expect(await OpenAISpeechTTSEngine(apiKey: "", model: "m").isAvailable() == false)
        #expect(await OpenAISpeechTTSEngine(apiKey: "k", model: "m").isAvailable())
        #expect(await ElevenLabsTTSEngine(apiKey: "", model: "m").isAvailable() == false)
        #expect(await GoogleTTSEngine(apiKey: "", model: "m").isAvailable() == false)
        #expect(await XAITTSEngine(apiKey: "").isAvailable() == false)
        #expect(await OpenRouterTTSEngine(apiKey: "", model: "m").isAvailable() == false)
    }

    /// Each probe URL is derived from, or pinned beside, the endpoint it vouches for, so the two
    /// cannot drift onto different hosts or API versions.
    @Test func everyProbeTargetsItsOwnProvider() {
        #expect(OpenAISpeechTTSEngine.probeURL.absoluteString == "https://api.openai.com/v1/models")
        #expect(ElevenLabsTTSEngine.probeURL.absoluteString == "https://api.elevenlabs.io/v1/user")
        #expect(XAITTSEngine.probeURL.absoluteString == "https://api.x.ai/v1/api-key")
        // `/key`, not the catalogue: OpenRouter's model list answers unauthenticated, so it would
        // call any string a valid key.
        #expect(OpenRouterTTSEngine.probeURL.absoluteString == "https://openrouter.ai/api/v1/key")
        // Google has no free metadata probe worth trusting — it probes the synthesis endpoint itself.
        #expect(
            GoogleTTSEngine.endpoint.absoluteString
                == "https://generativelanguage.googleapis.com/v1beta/interactions")
    }

    /// A server error reaches the consumer with the provider's own words and a `.tts` module stamp —
    /// the whole reason `STTHTTP` had to stop hardcoding `.stt` (T6).
    @Test func aProviderErrorArrivesStampedTTSWithItsOwnMessage() async throws {
        let engine = OpenAISpeechTTSEngine(
            apiKey: "k", model: "m", voice: "marin", style: nil,
            send: { _, _ in
                throw STTHTTP.failure(
                    status: 429, body: Data(#"{"error":{"message":"Rate limit reached"}}"#),
                    retryAfter: "30", endpoint: "https://api.openai.com/v1/audio/speech", requestBytes: 0,
                    module: .tts)
            })
        do {
            _ = try await collect(engine.synthesize(request(text: "hello")))
            Issue.record("a rate-limited request was reported as success")
        } catch let failure as EngineFailure {
            #expect(failure.module == .tts)
            #expect(failure.code == "http-429")
            #expect(failure.message.contains("Rate limit reached"))
            #expect(failure.message.contains("retry in 30s"))
            #expect(STTHTTP.isRetryable(failure.code))
        }
    }

    /// Cancelling the consumer aborts the request in flight rather than leaving it running against a
    /// consumer nobody is waiting for.
    @Test func cancellingTheStreamAbortsTheRequestInFlight() async throws {
        let (started, startSignal) = AsyncStream<Void>.makeStream()
        let (aborted, abortSignal) = AsyncStream<Void>.makeStream()
        let engine = OpenAISpeechTTSEngine(
            apiKey: "k", model: "m", voice: "marin", style: nil,
            send: { _, _ in
                try await hangingRequest(started: startSignal, aborted: abortSignal)
            })
        let stream = engine.synthesize(request(text: "hello"))
        let consumer = Task { _ = try await collect(stream) }

        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        consumer.cancel()

        var abortedIterator = aborted.makeAsyncIterator()
        #expect(await abortedIterator.next() != nil)
    }

    /// `cancel(_:)` is contracted to *terminate the request's stream*, which a stateless value
    /// cannot do — so these hold an in-flight table. Without it the call would return successfully
    /// and change nothing, which is the worst shape a cancel can have.
    @Test func cancelByRequestIDEndsTheStreamAndAbortsTheRequest() async throws {
        let (started, startSignal) = AsyncStream<Void>.makeStream()
        let (aborted, abortSignal) = AsyncStream<Void>.makeStream()
        let engine = XAITTSEngine(
            apiKey: "k", voice: "eve",
            send: { _, _ in
                try await hangingRequest(started: startSignal, aborted: abortSignal)
            })
        let id = TTSRequestID(rawValue: UUID().uuidString)
        let stream = engine.synthesize(TTSRequest(id: id, text: "hello"))
        let consumer = Task { try await collect(stream) }

        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        await engine.cancel(id)

        // The stream ends — with no chunk, because none was ever produced — and the request aborts.
        #expect(try await consumer.value.isEmpty)
        var abortedIterator = aborted.makeAsyncIterator()
        #expect(await abortedIterator.next() != nil)
    }

    /// Idempotent, like every other cancel here: one for an id that never ran, or that already
    /// finished, is a no-op rather than an error.
    @Test func cancellingAnUnknownRequestIsANoOp() async throws {
        let engine = XAITTSEngine(apiKey: "k", voice: "eve", send: { _, _ in Data() })
        await engine.cancel(TTSRequestID(rawValue: "never-started"))
        await engine.cancel(TTSRequestID(rawValue: "never-started"))
    }

    /// `TTSRequest.voice` wins over the adapter's construction voice — one adapter can serve a
    /// consumer that switches voice per utterance.
    @Test func aRequestsOwnVoiceOverridesTheOneTheAdapterWasBuiltWith() async throws {
        let log = RequestLog()
        let engine = OpenAISpeechTTSEngine(
            apiKey: "k", model: "m", voice: "marin", style: nil,
            send: { request, _ in
                log.append(request)
                return AudioBytesDecoderTests.mp3Fixture
            })
        _ = try await collect(
            engine.synthesize(
                TTSRequest(id: TTSRequestID(rawValue: UUID().uuidString), text: "hi", voice: "coral")))

        #expect(try json(#require(log.requests.first))["voice"] as? String == "coral")
    }

    @Test func voiceResolutionPrefersTheRequestThenTheAdapterThenTheProvider() {
        #expect(TTSRequestStream.voice(requested: "a", configured: "b", providerDefault: "c") == "a")
        #expect(TTSRequestStream.voice(requested: nil, configured: "b", providerDefault: "c") == "b")
        #expect(TTSRequestStream.voice(requested: "", configured: "b", providerDefault: "c") == "b")
        #expect(TTSRequestStream.voice(requested: "  ", configured: "", providerDefault: "c") == "c")
        #expect(TTSRequestStream.voice(requested: nil, configured: "", providerDefault: nil).isEmpty)
        // A voice id pasted out of a console arrives with whitespace often enough to be worth one call.
        #expect(
            TTSRequestStream.voice(requested: " voice-abc\n", configured: "", providerDefault: nil) == "voice-abc")
    }

    /// The flat deadline, and the reason it is flat: these requests are tiny and their responses are
    /// the large part, so there is nothing on the request side worth scaling with.
    @Test func synthesisUsesTheFlatDeadlineNotTheUploadScaledOne() async throws {
        let deadlines = Mutex<[Duration]>([])
        let engine = XAITTSEngine(
            apiKey: "k", voice: "eve",
            send: { _, timeout in
                deadlines.withLock { $0.append(timeout) }
                return AudioBytesDecoderTests.mp3Fixture
            })
        _ = try await collect(engine.synthesize(request(text: "hello")))

        #expect(deadlines.withLock { $0 } == [.seconds(30)])
        #expect(STTHTTP.flatTimeout == .seconds(30))
    }

    // MARK: - Fixtures

    /// The request a Google engine hands its network seam for one synthesis of `text`.
    static func googleSpeechRequest(model: String, style: String?, text: String) async throws -> URLRequest {
        let log = RequestLog()
        let engine = GoogleTTSEngine(
            apiKey: "goog-test", model: model, voice: "Kore", style: style,
            send: { request, _ in
                log.append(request)
                return Data(#"{"output_audio":{"type":"audio","data":"\#(base64PCM(value: 1_000))"}}"#)
            })
        _ = try await collect(engine.synthesize(request(text: text)))
        return try #require(log.requests.first)
    }

    static func base64PCM(value: Int16) -> String { base64PCM(values: [value]) }

    /// Little-endian 16-bit samples, base64'd — the shape Gemini's raw-PCM answer carries.
    static func base64PCM(values: [Int16]) -> String {
        var data = Data()
        for value in values { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        return data.base64EncodedString()
    }
}

// MARK: - Helpers

private func request(text: String) -> TTSRequest {
    TTSRequest(id: TTSRequestID(rawValue: UUID().uuidString), text: text)
}

/// The requests a stubbed adapter was handed. A class because `Mutex` is non-copyable.
private final class RequestLog: Sendable {
    private let storage = Mutex<[URLRequest]>([])

    func append(_ request: URLRequest) { storage.withLock { $0.append(request) } }
    var requests: [URLRequest] { storage.withLock { $0 } }
}

/// The request's JSON body, parsed back into an object — never string-matched: `JSONEncoder`'s key
/// order is not guaranteed, so a golden built on the serialized text would be flaky by construction.
private func json(_ request: URLRequest) throws -> [String: Any] {
    let body = try #require(request.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
}

private func collect(_ stream: AsyncThrowingStream<TTSChunk, Error>) async throws -> [TTSChunk] {
    var chunks: [TTSChunk] = []
    for try await chunk in stream { chunks.append(chunk) }
    return chunks
}

extension Data {
    /// Test-local sugar so a JSON literal reads as one line rather than three.
    fileprivate init(_ json: String) { self.init(json.utf8) }
}
