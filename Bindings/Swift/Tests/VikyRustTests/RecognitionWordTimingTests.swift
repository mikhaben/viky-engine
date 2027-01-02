import Foundation
import Synchronization
import Testing
import VikyEngineAppleSTT
import VikyEngineCore

@testable import VikyRustRecognition

@Suite(.timeLimit(.minutes(1)))
struct RecognitionWordTimingTests {
    private static let timed = #"""
        {"text":"two words","words":[{"word":"two","start":0.5,"end":0.75},{"text":"words","start":1,"end":0.5},
        {"word":"untimed"},{"start":2,"end":3},{"word":"early","start":-1,"end":1}]}
        """#
    private static let expected = [
        WordTiming(word: "two", start: 0.5, end: 0.75), WordTiming(word: "words", start: 1, end: 1),
    ]
    private static let onePart = STTAudioSource.samples(tone(5_000), sampleRate: 1_000)

    private final class Answers: Sendable {
        private let answers: Mutex<[Result<String, EngineFailure>]>
        let bodies = Mutex<[Data]>([])

        init(_ answers: Result<String, EngineFailure>...) {
            self.answers = Mutex(answers)
        }

        var send: RustCloudSTTEngine.Send {
            { request, _ in
                self.bodies.withLock { $0.append(request.httpBody ?? Data()) }
                return Data(try self.answers.withLock { $0.removeFirst() }.get().utf8)
            }
        }
    }

    private static func engine(
        _ answers: Answers, _ timings: RustCloudSTTEngine.WordTimings?
    ) throws -> RustCloudSTTEngine {
        let route = RustCloudSTTEngine.Route.openAICompatible(
            STTWireDescriptor(
                name: "Example", baseURL: nil, languageField: "language", languageSupport: .any,
                promptField: "prompt", promptCharacterLimit: nil, vocabulary: .prompt, uploadByteCeiling: nil,
                requiresKey: true, keyProbe: .junkAudio, segmentSeconds: 10),
            baseURL: try #require(URL(string: "https://stt.example.test/v1")), model: "m")
        guard let timings else {
            return RustCloudSTTEngine(route: route, apiKey: "synthetic-key", send: answers.send, retryWait: { _ in })
        }
        return RustCloudSTTEngine(
            route: route, apiKey: "synthetic-key", wordTimings: timings, send: answers.send, retryWait: { _ in })
    }

    @Test func wordTimingIsOffUnlessAsked() async throws {
        let answers = Answers(.success(Self.timed))
        let heard = try await results(of: Self.engine(answers, nil).transcribe(Self.onePart))

        #expect(heard.map(\.text) == ["two words"])
        #expect(heard.first?.words == nil)
        let body = try #require(answers.bodies.withLock { $0 }.first)
        #expect(body.range(of: Data("verbose_json".utf8)) == nil)
    }

    @Test func returnedWordsAreReadWithoutAskingForThem() async throws {
        let answers = Answers(.success(Self.timed))
        let heard = try await results(of: Self.engine(answers, .ifReturned).transcribe(Self.onePart))

        #expect(heard.first?.words == Self.expected)
        let body = try #require(answers.bodies.withLock { $0 }.first)
        #expect(body.range(of: Data("timestamp_granularities".utf8)) == nil)
    }

    @Test func groqIsAskedForWordsBeforeTheOrdinaryFields() async throws {
        let answers = Answers(.success(Self.timed))
        let heard = try await results(of: Self.engine(answers, .groq).transcribe(Self.onePart))

        #expect(heard.first?.words == Self.expected)
        let body = try #require(answers.bodies.withLock { $0 }.first)
        let format = try #require(body.range(of: Data("name=\"response_format\"\r\n\r\nverbose_json\r\n".utf8)))
        let granularity = try #require(
            body.range(of: Data("name=\"timestamp_granularities[]\"\r\n\r\nword\r\n".utf8)))
        let model = try #require(body.range(of: Data("name=\"model\"\r\n\r\nm\r\n".utf8)))
        #expect(format.upperBound < granularity.lowerBound)
        #expect(granularity.upperBound < model.lowerBound)
    }

    @Test func aTakeWithoutWordsDoesNotReportTheLastOnes() async throws {
        let engine = try Self.engine(Answers(.success(Self.timed), .success(#"{"text":"two words"}"#)), .groq)
        #expect(try await results(of: engine.transcribe(Self.onePart)).first?.words == Self.expected)
        let second = try await results(of: engine.transcribe(Self.onePart))
        #expect(second.map(\.text) == ["two words"])
        #expect(second.first?.words == nil)
    }

    @Test func aSegmentedTakeReportsNoWords() async throws {
        let answers = Answers(.success(Self.timed), .success(Self.timed))
        let take = STTAudioSource.samples(tone(15_000), sampleRate: 1_000)
        let heard = try await results(of: Self.engine(answers, .groq).transcribe(take))

        #expect(heard.first?.segments?.count == 2)
        #expect(heard.first?.words == nil)
    }

    @Test func overlappingTakesKeepTheirOwnWords() async throws {
        let engine = RustCloudSTTEngine(
            route: .xai, apiKey: "synthetic-key", compress: false, wordTimings: .ifReturned,
            send: { request, _ in
                let isLong = (request.httpBody?.count ?? 0) > 60_000
                if isLong { try await Task.sleep(for: .milliseconds(20)) }
                let word = isLong ? "long" : "short"
                return Data(#"{"text":"\#(word)","words":[{"word":"\#(word)","start":0,"end":1}]}"#.utf8)
            })
        try await withThrowingTaskGroup(of: (String?, String?).self) { group in
            for count in [16_000, 64_000, 16_000, 64_000] {
                group.addTask {
                    let heard = try await results(of: engine.transcribe(.samples(tone(count), sampleRate: 16_000)))
                    return (heard.first?.text, heard.first?.words?.first?.word)
                }
            }
            for try await (text, word) in group {
                #expect(text != nil)
                #expect(text == word)
            }
        }
    }
}
