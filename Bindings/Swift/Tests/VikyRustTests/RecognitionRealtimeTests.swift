import Foundation
import Synchronization
import Testing
import VikyEngineAppleSTT
import VikyEngineCore

@testable import VikyRustCore
@testable import VikyRustRecognition

struct RecognitionRealtimeTests {
    private static let opened = #"{"type":"session.updated"}"#

    private static func engine(
        _ socket: ScriptedSocket, model: String = "gpt-transcribe", recording request: RequestLog = RequestLog()
    ) -> RustRealtimeSTTEngine {
        RustRealtimeSTTEngine(
            apiKey: "synthetic-key", model: model, language: "en",
            socket: {
                request.record($0)
                return socket.socket
            })
    }

    @Test(.timeLimit(.minutes(1)))
    func aTakePreviewsLocksAndFinishesOnItsOwnCommit() async throws {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            "input_audio_buffer.append": [
                #"{"type":"input_audio_buffer.speech_started","item_id":"a"}"#,
                #"{"type":"input_audio_buffer.speech_stopped","item_id":"a"}"#,
                #"{"type":"input_audio_buffer.committed","item_id":"a"}"#,
                #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"a","delta":"hel"}"#,
            ],
            ScriptedSocket.commit: [Self.trailingSpeech[0], Self.transcribed, Self.trailingSpeech[1]],
        ])
        let log = RequestLog()
        let engine = Self.engine(socket, recording: log)

        let heard = try await results(
            of: engine.transcribe(.stream(chunked(tone(4_800), by: 2_400), sampleRate: 24_000)))

        #expect(heard.map(\.text) == ["hel", "hello", "hello world", "hello world"])
        #expect(heard.map(\.state) == [.preview, .locked, .locked, .final])
        #expect(
            await socket.sentTypes == [
                "session.update", "input_audio_buffer.append", "input_audio_buffer.append",
                ScriptedSocket.turnDetectionOff, ScriptedSocket.commit,
            ])
        let opening = await socket.openingFrame
        #expect(opening?.contains(#""language":"en""#) == true)
        #expect(opening?.contains(#""turn_detection":{"type":"server_vad"}"#) == true)
        #expect(await socket.isClosed)
        #expect(log.authorization == ["Bearer synthetic-key"])
    }

    private static let acknowledged = #"{"type":"input_audio_buffer.committed","item_id":"a"}"#
    private static let transcribed =
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"hello"}"#

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            ("gpt-live-transcribe", #""languages":["en"]"#, [acknowledged, transcribed]),
            ("gpt-live-transcribe", #""languages":["en"]"#, [transcribed, acknowledged]),
            ("gpt-realtime-whisper", #""language":"en""#, [acknowledged, transcribed]),
        ])
    func aModelWithoutTurnDetectionFinishesOnItsOnlyCommit(
        model: String, language: String, replies: [String]
    ) async throws {
        let socket = ScriptedSocket(replies: ["session.update": [Self.opened], ScriptedSocket.commit: replies])
        let engine = Self.engine(socket, model: model)

        let heard = try await results(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect(heard.allSatisfy { $0.text == "hello" })
        #expect(heard.map(\.state).filter { $0 != .preview } == [.locked, .final])
        #expect(await socket.sentTypes == ["session.update", "input_audio_buffer.append", ScriptedSocket.commit])
        let opening = await socket.openingFrame
        #expect(opening?.contains(language) == true)
        #expect(opening?.contains(#""turn_detection":null"#) == true)
    }

    private static let previewed =
        #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"a","delta":"hel"}"#
    private static let followsA = #"{"type":"input_audio_buffer.committed","item_id":"b","previous_item_id":"a"}"#

    @Test(
        .timeLimit(.minutes(1)), arguments: ["gpt-transcribe", "gpt-live-transcribe"],
        [
            [trailingSpeech[1], followsA, transcribed],
            [trailingSpeech[1], previewed, followsA, transcribed],
            [trailingSpeech[1], transcribed, followsA],
        ])
    func aPredecessorReportedLateNeverReversesTheTake(model: String, replies: [String]) async throws {
        let socket = ScriptedSocket(replies: ["session.update": [Self.opened], ScriptedSocket.commit: replies])
        let engine = Self.engine(socket, model: model)

        let heard = try await results(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        let settled = heard.filter { $0.state != .preview }
        #expect(settled.map(\.text) == ["hello world", "hello world"])
        #expect(settled.map(\.state) == [.locked, .final])
        #expect(await socket.sentTypes.count(where: { $0 == ScriptedSocket.commit }) == 1)
    }

    private static let spokenBeforeA =
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"x","transcript":"say"}"#
    private static let followsX = #"{"type":"input_audio_buffer.committed","item_id":"a","previous_item_id":"x"}"#

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            [trailingSpeech[1], followsA, spokenBeforeA, transcribed, followsX],
            [trailingSpeech[1], followsA, transcribed, spokenBeforeA, followsX],
            [trailingSpeech[1], previewed, followsA, spokenBeforeA, transcribed, followsX],
            [trailingSpeech[1], previewed, followsA, transcribed, spokenBeforeA, followsX],
        ])
    func aPredecessorWithoutItsOwnCommitNeverLocksAheadOfSpeechBeforeIt(chain: [String]) async throws {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            ScriptedSocket.turnDetectionOff: chain + [ScriptedSocket.turnDetectionIsOff],
            ScriptedSocket.commit: [ScriptedSocket.emptyCommit],
        ])
        let engine = Self.engine(socket)

        let heard = try await results(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        let settled = heard.filter { $0.state != .preview }
        #expect(settled.map(\.text) == ["say hello world", "say hello world"])
        #expect(settled.map(\.state) == [.locked, .final])
    }

    @Test(.timeLimit(.minutes(1)))
    func aPredecessorOfTextAlreadyLockedFailsTheTakeInsteadOfRewritingIt() async {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            ScriptedSocket.turnDetectionOff: [
                Self.acknowledged, Self.transcribed,
                #"{"type":"input_audio_buffer.committed","item_id":"a","previous_item_id":"z"}"#,
            ],
        ])
        let engine = Self.engine(socket)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect((error as? EngineFailure)?.code == "stt-realtime-failed")
        #expect((error as? EngineFailure)?.kind == .recoverable)
        #expect(await socket.isClosed)
    }

    @Test(.timeLimit(.minutes(1)))
    func turnDetectionReportedStillOnFailsTheTakeWithoutCommitting() async {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            ScriptedSocket.turnDetectionOff: [
                #"{"type":"session.updated","session":{"audio":{"input":{"turn_detection":{"type":"server_vad"}}}}}"#
            ],
        ])
        let engine = Self.engine(socket)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect((error as? EngineFailure)?.code == "stt-realtime-failed")
        #expect((error as? EngineFailure)?.kind == .recoverable)
        #expect(await socket.sentTypes.contains(ScriptedSocket.commit) == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCommitOfOpenSpeechFailsBecauseEitherSideMayHaveMadeIt() async {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            ScriptedSocket.commit: Self.unmarkedAutomaticCommit,
        ])
        let engine = Self.engine(socket)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect((error as? EngineFailure)?.code == "stt-realtime-failed")
        #expect((error as? EngineFailure)?.kind == .recoverable)
        #expect(await socket.isClosed)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCommitOfOpenSpeechIsKeptOnceTheFinalSpeechIsCommittedToo() async throws {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            ScriptedSocket.commit: [
                Self.unmarkedAutomaticCommit[0], Self.acknowledged, Self.trailingSpeech[0],
                Self.transcribed, Self.trailingSpeech[1],
            ],
        ])
        let engine = Self.engine(socket)

        let heard = try await results(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect(heard.map(\.text) == ["hello", "hello world", "hello world"])
        #expect(heard.map(\.state) == [.locked, .locked, .final])
    }

    private static let unmarkedAutomaticCommit = [
        #"{"type":"input_audio_buffer.speech_started","item_id":"a"}"#,
        #"{"type":"input_audio_buffer.committed","item_id":"a"}"#,
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"hello"}"#,
    ]

    private static let trailingSpeech = [
        #"{"type":"input_audio_buffer.committed","item_id":"b"}"#,
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"b","transcript":"world"}"#,
    ]

    @Test(.timeLimit(.minutes(1)))
    func anAutomaticCommitWithoutItsStopMarkerLeavesTheTakeOpenForItsFinalSpeech() async throws {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            ScriptedSocket.turnDetectionOff: Self.unmarkedAutomaticCommit + [ScriptedSocket.turnDetectionIsOff],
            "input_audio_buffer.commit": Self.trailingSpeech,
        ])
        let engine = Self.engine(socket)

        let heard = try await results(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect(heard.map(\.text) == ["hello", "hello world", "hello world"])
        #expect(heard.map(\.state) == [.locked, .locked, .final])
        #expect(await socket.isClosed)
    }

    @Test(.timeLimit(.minutes(1)))
    func commitsWithoutConfirmationLeaveARecoverableFailureInsteadOfAFinal() async {
        let socket = ScriptedSocket(
            replies: [
                "session.update": [Self.opened],
                ScriptedSocket.turnDetectionOff: Self.unmarkedAutomaticCommit + Self.trailingSpeech,
            ], closesAfter: ScriptedSocket.turnDetectionOff)
        let engine = Self.engine(socket)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect((error as? EngineFailure)?.code == "stt-realtime-failed")
        #expect((error as? EngineFailure)?.kind == .recoverable)
        #expect(await socket.sentTypes.contains("input_audio_buffer.commit") == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func diagnosticsNameEventsWithoutTheirContents() async throws {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            "input_audio_buffer.append": [
                #"{"type":"private.event","detail":"private"}"#
            ],
            "input_audio_buffer.commit": [
                #"{"type":"input_audio_buffer.committed","item_id":"private-item"}"#,
                #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"private-item","delta":"private"}"#,
                #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"private-item","transcript":"private words"}"#,
            ],
        ])
        let lines = DiagnosticLines()
        let engine = RustRealtimeSTTEngine(
            apiKey: "synthetic-key", model: "gpt-transcribe", language: "en",
            socket: { _ in socket.socket }, diagnostics: { lines.append($0) })

        _ = try await results(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect(lines.all.first == "open")
        #expect(lines.all.last == "close reason=finished sent=4 received=6")
        #expect(
            lines.all.dropFirst().dropLast().sorted() == [
                "rx conversation.item.input_audio_transcription.completed",
                "rx conversation.item.input_audio_transcription.delta",
                "rx input_audio_buffer.committed",
                "rx other",
                "rx session.updated",
                "rx session.updated",
                "tx input_audio_buffer.append bytes=4800",
                "tx input_audio_buffer.commit",
                "tx session.update",
                "tx session.update",
            ])
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            (#"{"type":"error","error":{"message":"rejected synthetic-key"}}"#, "rx error"),
            ("synthetic-key is not json", "rx other"),
        ])
    func diagnosticsOfARefusedSessionLeaveOutTheProvidersWords(reply: String, reported: String) async {
        let socket = ScriptedSocket(replies: ["session.update": [reply]])
        let lines = DiagnosticLines()
        let engine = RustRealtimeSTTEngine(
            apiKey: "synthetic-key", model: "gpt-transcribe", language: nil,
            socket: { _ in socket.socket }, diagnostics: { lines.append($0) })

        _ = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect(lines.all == ["open", "tx session.update", reported, "close reason=failed sent=1 received=1"])
    }

    private static let lateAutomaticCommit = [
        #"{"type":"input_audio_buffer.speech_started","item_id":"a"}"#,
        #"{"type":"input_audio_buffer.speech_stopped","item_id":"a"}"#,
        #"{"type":"input_audio_buffer.committed","item_id":"a"}"#,
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"hello"}"#,
    ]

    @Test(.timeLimit(.minutes(1)))
    func aLateAutomaticCommitLeavesTheTakeOpenForItsFinalSpeech() async throws {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            "input_audio_buffer.commit": Self.lateAutomaticCommit + [
                #"{"type":"input_audio_buffer.committed","item_id":"b"}"#,
                #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"b","transcript":"world"}"#,
            ],
        ])
        let engine = Self.engine(socket)

        let heard = try await results(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect(heard.map(\.text) == ["hello", "hello world", "hello world"])
        #expect(heard.map(\.state) == [.locked, .locked, .final])
        #expect(await socket.isClosed)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLateAutomaticCommitFollowedByAnEmptyOneFinishesTheTake() async throws {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened],
            "input_audio_buffer.commit": Self.lateAutomaticCommit + [ScriptedSocket.emptyCommit],
        ])
        let engine = Self.engine(socket)

        let heard = try await results(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect(heard.map(\.text) == ["hello", "hello"])
        #expect(heard.map(\.state) == [.locked, .final])
    }

    @Test(.timeLimit(.minutes(1)))
    func aConnectionLostAfterALateAutomaticCommitIsRecoverableInsteadOfFinal() async {
        let socket = ScriptedSocket(
            replies: [
                "session.update": [Self.opened], "input_audio_buffer.commit": Self.lateAutomaticCommit,
            ], closesAfter: ScriptedSocket.commit)
        let engine = Self.engine(socket)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect((error as? EngineFailure)?.code == "stt-realtime-failed")
        #expect((error as? EngineFailure)?.kind == .recoverable)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAfterALateAutomaticCommitClosesTheSocketWithoutAFinal() async {
        let socket = ScriptedSocket(replies: [
            "session.update": [Self.opened], "input_audio_buffer.commit": Self.lateAutomaticCommit,
        ])
        let engine = Self.engine(socket)
        let (locks, lock) = AsyncStream<Void>.makeStream()
        let take = Task {
            var states: [STTResultState] = []
            do {
                for try await result in engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)) {
                    states.append(result.state)
                    if result.state == .locked { lock.yield() }
                }
            } catch {}
            lock.finish()
            return states
        }

        for await _ in locks { break }
        take.cancel()
        let states = await take.value
        while await socket.isClosed == false { await Task.yield() }

        #expect(states == [.locked])
    }

    @Test(.timeLimit(.minutes(1)))
    func aConnectionLostBeforeTheFinalFailsTheTakeWithoutReconnecting() async {
        let socket = ScriptedSocket(
            replies: ["session.update": [Self.opened]], closesAfter: "input_audio_buffer.commit")
        let log = RequestLog()
        let engine = Self.engine(socket, recording: log)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect((error as? EngineFailure)?.code == "stt-realtime-failed")
        #expect(log.authorization.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusedSessionNamesTheHandshakeAndSendsNoAudio() async {
        let socket = ScriptedSocket(replies: [
            "session.update": [#"{"type":"error","error":{"message":"unknown model"}}"#]
        ])
        let engine = Self.engine(socket)

        let error = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect((error as? EngineFailure)?.code == "stt-realtime-handshake-failed")
        #expect(await socket.sentTypes == ["session.update"])
        #expect(await socket.isClosed)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAnOpenTakeClosesTheSocketWithoutCommitting() async {
        let socket = ScriptedSocket(replies: ["session.update": [Self.opened]])
        let engine = Self.engine(socket)
        let (audio, microphone) = AsyncStream<[Float]>.makeStream()
        let take = Task { await recognitionError(of: engine.transcribe(.stream(audio, sampleRate: 24_000))) }

        microphone.yield(tone(2_400))
        await socket.waitUntilSent("input_audio_buffer.append")
        take.cancel()
        _ = await take.value
        while await socket.isClosed == false { await Task.yield() }

        #expect(await socket.sentTypes.contains("input_audio_buffer.commit") == false)
    }

    @Test func anEmptyKeyNeverOpensAConnection() async {
        let log = RequestLog()
        let engine = RustRealtimeSTTEngine(
            apiKey: "", model: "gpt-transcribe", language: nil,
            socket: {
                log.record($0)
                return ScriptedSocket(replies: [:]).socket
            })

        let error = await recognitionError(of: engine.transcribe(.samples(tone(2_400), sampleRate: 24_000)))

        #expect((error as? EngineFailure)?.code == "missing-api-key")
        #expect(log.authorization.isEmpty)
    }
}

private final class DiagnosticLines: Sendable {
    private let lines = Mutex<[String]>([])

    var all: [String] { lines.withLock { $0 } }

    func append(_ line: String) {
        lines.withLock { $0.append(line) }
    }
}

private final class RequestLog: Sendable {
    private let headers = Mutex<[String?]>([])

    var authorization: [String?] { headers.withLock { $0 } }

    func record(_ request: URLRequest) {
        headers.withLock { $0.append(request.value(forHTTPHeaderField: "Authorization")) }
    }
}
