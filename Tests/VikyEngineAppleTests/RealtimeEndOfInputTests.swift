import Foundation
import Testing

@testable import VikyEngineAppleCloudSTT
@testable import VikyEngineAppleSupport
@testable import VikyEngineCore

struct RealtimeEndOfInputTests {
    private static let opened = RealtimeFrame.text(#"{"type":"session.updated"}"#)
    private static let confirmed = ScriptedRealtimeTransport.turnDetectionOff
    private static let stillOn = RealtimeFrame.text(
        #"{"type":"session.updated","session":{"audio":{"input":{"turn_detection":{"type":"server_vad"}}}}}"#)
    private static let emptyCommit = ScriptedRealtimeTransport.emptyCommit

    private static func started(_ item: String) -> RealtimeFrame {
        .text(#"{"type":"input_audio_buffer.speech_started","item_id":"\#(item)"}"#)
    }

    private static func stopped(_ item: String) -> RealtimeFrame {
        .text(#"{"type":"input_audio_buffer.speech_stopped","item_id":"\#(item)"}"#)
    }

    private static func committed(_ item: String) -> RealtimeFrame {
        .text(#"{"type":"input_audio_buffer.committed","item_id":"\#(item)"}"#)
    }

    private static func committed(_ item: String, after previous: String) -> RealtimeFrame {
        .text(#"{"type":"input_audio_buffer.committed","item_id":"\#(item)","previous_item_id":"\#(previous)"}"#)
    }

    private static func delta(_ item: String, _ delta: String) -> RealtimeFrame {
        .text(
            #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"\#(item)","delta":"\#(delta)"}"#)
    }

    private static func completed(_ item: String, _ transcript: String) -> RealtimeFrame {
        .text(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(item)","transcript":"\#(transcript)"}"#
        )
    }

    private static func transcription(
        over transport: ScriptedRealtimeTransport, model: String = "gpt-transcribe"
    ) -> AsyncThrowingStream<STTResult, Error> {
        OpenAIRealtimeSTTEngine(
            apiKey: "key", model: model, language: nil, transportFactory: { _ in transport }
        ).transcribe(.samples([0.1], sampleRate: 24_000))
    }

    private static func outcome(
        of transport: ScriptedRealtimeTransport, model: String = "gpt-transcribe"
    ) async -> (results: [STTResult], failure: EngineFailure?) {
        var results: [STTResult] = []
        do {
            for try await result in transcription(over: transport, model: model) { results.append(result) }
            return (results, nil)
        } catch {
            return (results, error as? EngineFailure)
        }
    }

    private static func sentCommits(_ transport: ScriptedRealtimeTransport) async -> Int {
        await transport.sentFrames().count(where: { frame in
            guard case .text(let text) = frame else { return false }
            return text.contains(#""type":"input_audio_buffer.commit""#)
        })
    }

    private static let endingsWithAnUnmarkedAutomaticCommit: [[RealtimeFrame]] = [
        [committed("a"), confirmed, completed("a", "hello")],
        [committed("a"), completed("a", "hello"), confirmed],
        [completed("a", "hello"), confirmed, committed("a")],
    ]

    private static let commitsShownToBeAutomatic: [([RealtimeFrame], String)] = [
        ([committed("a"), committed("b"), completed("a", "hello"), completed("b", "world")], "hello world"),
        (
            [
                committed("a"), stopped("a"), completed("a", "hello"),
                committed("b"), completed("b", "world"),
            ], "hello world"
        ),
        ([committed("a"), emptyCommit, completed("a", "hello")], "hello"),
    ]

    private static let singleCommitReplies: [[RealtimeFrame]] = [
        [committed("a"), completed("a", "hello")],
        [completed("a", "hello"), committed("a")],
    ]

    private static let repliesThatDoNotConfirm: [RealtimeFrame] = [
        opened, stillOn, emptyCommit, .text(#"{"type":"error","error":{"code":"invalid_value"}}"#),
    ]

    @Test(.timeLimit(.minutes(1)), arguments: endingsWithAnUnmarkedAutomaticCommit)
    func anAutomaticCommitWithoutItsStopMarkerNeverFinishesTheTake(ending: [RealtimeFrame]) async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.started("a")], onTurnDetectionOff: ending,
            onCommit: [Self.committed("b"), Self.completed("b", "world")])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(
            results.filter { $0.state != .preview } == [
                STTResult(text: "hello", state: .locked),
                STTResult(text: "hello world", state: .locked),
                STTResult(text: "hello world", state: .final),
            ])
        #expect(failure == nil)
        #expect(await Self.sentCommits(transport) == 1)
    }

    private static func outcomeOfReleasingMidSpeech(
        onCommit replies: [RealtimeFrame]
    ) async -> (results: [STTResult], failure: EngineFailure?) {
        await outcome(
            of: ScriptedRealtimeTransport(
                frames: [opened, started("a")], onTurnDetectionOff: [confirmed],
                onCommit: replies + [.text(#"{"type":"error","error":{"code":"read_past_the_ending"}}"#)]))
    }

    @Test(.timeLimit(.minutes(1)), arguments: singleCommitReplies)
    func aCommitOfOpenSpeechFailsBecauseEitherSideMayHaveMadeIt(replies: [RealtimeFrame]) async {
        let (results, failure) = await Self.outcomeOfReleasingMidSpeech(onCommit: replies)

        #expect(results.filter { $0.state != .preview } == [STTResult(text: "hello", state: .locked)])
        #expect(failure?.code == "stt-realtime-failed")
        #expect(failure?.kind == .recoverable)
        #expect(failure?.message == "OpenAI realtime STT did not show which side committed the last speech")
    }

    @Test(.timeLimit(.minutes(1)), arguments: commitsShownToBeAutomatic)
    func aCommitOfOpenSpeechIsKeptOnceALaterEventShowsTheProviderMadeIt(
        replies: [RealtimeFrame], text: String
    ) async {
        let (results, failure) = await Self.outcomeOfReleasingMidSpeech(onCommit: replies)

        #expect(results.last == STTResult(text: text, state: .final))
        #expect(failure == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aCommitUnderANewItemFinishesOnlyIfOpenSpeechIsShownToBePartOfIt() async {
        let first = RealtimeFrame.text(
            #"{"type":"input_audio_buffer.committed","item_id":"b","previous_item_id":null}"#)
        let shown = await Self.outcomeOfReleasingMidSpeech(onCommit: [first, Self.completed("b", "hello")])
        #expect(shown.results.last == STTResult(text: "hello", state: .final))
        #expect(shown.failure == nil)

        let unshown = await Self.outcomeOfReleasingMidSpeech(
            onCommit: [Self.committed("b"), Self.completed("b", "hello")])
        #expect(unshown.results == [STTResult(text: "hello", state: .preview)])
        #expect(unshown.failure?.message == "OpenAI realtime STT never committed speech it had heard")
        #expect(unshown.failure?.kind == .recoverable)
    }

    @Test(.timeLimit(.minutes(1)), arguments: singleCommitReplies)
    func aSingleCommitFinishesWithItsOwnItemWhicheverOrderItIsReportedIn(replies: [RealtimeFrame]) async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.delta("a", "hel")], onCommit: replies)

        let (results, failure) = await Self.outcome(of: transport, model: "gpt-live-transcribe")

        #expect(results.first == STTResult(text: "hel", state: .preview))
        #expect(
            results.filter { $0.state != .preview } == [
                STTResult(text: "hello", state: .locked),
                STTResult(text: "hello", state: .final),
            ])
        #expect(failure == nil)
        #expect(await Self.sentCommits(transport) == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSingleCommitReplacesAPreviewReportedUnderAnotherItem() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.delta("a", "hel")],
            onCommit: [Self.committed("b"), Self.completed("b", "hello")])

        let (results, failure) = await Self.outcome(of: transport, model: "gpt-live-transcribe")

        #expect(results.map(\.text) == ["hel", "hello", "hello"])
        #expect(results.map(\.state) == [.preview, .locked, .final])
        #expect(failure == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func anEmptySingleCommitFinishesSilenceButFailsSpeechAlreadyPreviewed() async {
        let silent = ScriptedRealtimeTransport(frames: [Self.opened], onCommit: [Self.emptyCommit])
        let silence = await Self.outcome(of: silent, model: "gpt-live-transcribe")
        #expect(silence.results == [STTResult(text: "", state: .final)])
        #expect(silence.failure == nil)

        let previewed = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.delta("a", "hel")], onCommit: [Self.emptyCommit])
        let (results, failure) = await Self.outcome(of: previewed, model: "gpt-live-transcribe")
        #expect(results == [STTResult(text: "hel", state: .preview)])
        #expect(failure?.code == "stt-realtime-failed")
        #expect(failure?.kind == .recoverable)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSingleCommitNeverAcknowledgedFailsInsteadOfFinishing() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened], onCommit: [Self.completed("a", "hello")])

        let (results, failure) = await Self.outcome(of: transport, model: "gpt-live-transcribe")

        #expect(results == [STTResult(text: "hello", state: .preview)])
        #expect(failure?.code == "stt-realtime-failed")
        #expect(failure?.kind == .recoverable)
    }

    private static let lateReportsOfAPredecessor: [[RealtimeFrame]] = [
        [completed("b", "world"), committed("b", after: "a"), completed("a", "hello")],
        [completed("b", "world"), delta("a", "hel"), committed("b", after: "a"), completed("a", "hello")],
        [completed("b", "world"), completed("a", "hello"), committed("b", after: "a")],
    ]

    @Test(
        .timeLimit(.minutes(1)), arguments: ["gpt-transcribe", "gpt-live-transcribe"], lateReportsOfAPredecessor)
    func aPredecessorReportedLateNeverReversesTheTake(model: String, frames: [RealtimeFrame]) async {
        for framesBeforeEnd in 0...frames.count {
            let transport = ScriptedRealtimeTransport(
                frames: [Self.opened] + frames.prefix(framesBeforeEnd),
                onTurnDetectionOff: model == "gpt-transcribe" ? [Self.confirmed] : [],
                onCommit: Array(frames.dropFirst(framesBeforeEnd)) + [Self.emptyCommit])

            let (results, failure) = await Self.outcome(of: transport, model: model)

            #expect(
                results.filter { $0.state != .preview } == [
                    STTResult(text: "hello world", state: .locked),
                    STTResult(text: "hello world", state: .final),
                ])
            #expect(failure == nil)
            #expect(await Self.sentCommits(transport) == 1)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aChainMovesTogetherBehindAPredecessorThatWasAlreadyKnown() async {
        let transport = ScriptedRealtimeTransport(
            frames: [
                Self.opened, Self.delta("b", "wor"), Self.completed("c", "again"), Self.completed("a", "hello"),
                Self.committed("c", after: "b"), Self.committed("b", after: "a"), Self.completed("b", "world"),
            ],
            onTurnDetectionOff: [Self.confirmed], onCommit: [Self.emptyCommit])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(
            results.filter { $0.state != .preview } == [
                STTResult(text: "hello world again", state: .locked),
                STTResult(text: "hello world again", state: .final),
            ])
        #expect(failure == nil)
    }

    private static func committedFirst(_ item: String) -> RealtimeFrame {
        .text(#"{"type":"input_audio_buffer.committed","item_id":"\#(item)","previous_item_id":null}"#)
    }

    private static let chainsReportedBackwards: [[RealtimeFrame]] = [
        [
            completed("b", "world"), committed("b", after: "a"),
            completed("x", "say"), completed("a", "hello"), committed("a", after: "x"),
        ],
        [
            completed("b", "world"), committed("b", after: "a"),
            completed("a", "hello"), completed("x", "say"), committed("a", after: "x"),
        ],
        [
            completed("b", "world"), delta("a", "hel"), committed("b", after: "a"),
            completed("x", "say"), completed("a", "hello"), committed("a", after: "x"),
        ],
        [
            completed("b", "world"), delta("a", "hel"), committed("b", after: "a"),
            completed("a", "hello"), completed("x", "say"), committed("a", after: "x"),
        ],
    ]

    @Test(
        .timeLimit(.minutes(1)), arguments: chainsReportedBackwards, [[], [committedFirst("x")]])
    func aPredecessorWithoutItsOwnCommitNeverLocksAheadOfSpeechBeforeIt(
        chain: [RealtimeFrame], firstCommit: [RealtimeFrame]
    ) async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened] + chain + firstCommit,
            onTurnDetectionOff: [Self.confirmed], onCommit: [Self.emptyCommit])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(
            results.filter { $0.state != .preview } == [
                STTResult(text: "say hello world", state: .locked),
                STTResult(text: "say hello world", state: .final),
            ])
        #expect(failure == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["gpt-transcribe", "gpt-live-transcribe"])
    func anEndedTakeWaitsForTheCommitThatOrdersSpeechItHasAlreadyHeard(model: String) async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened],
            onTurnDetectionOff: model == "gpt-transcribe" ? [Self.confirmed] : [],
            onCommit: Self.chainsReportedBackwards[0])

        let (results, failure) = await Self.outcome(of: transport, model: model)

        #expect(
            results.filter { $0.state != .preview } == [
                STTResult(text: "say hello world", state: .locked),
                STTResult(text: "say hello world", state: .final),
            ])
        #expect(failure == nil)
    }

    private static let conflictingOrders: [[RealtimeFrame]] = [
        [committed("a"), completed("a", "hello"), committed("a", after: "z")],
        [committed("a"), completed("a", "hello"), committedFirst("b")],
        [committed("b", after: "a"), committed("a", after: "b")],
        [committed("a", after: "a")],
        [committed("b", after: "a"), committed("c", after: "a")],
        [committed("b", after: "a"), committed("b", after: "c")],
        [committedFirst("a"), committedFirst("b")],
    ]

    @Test(.timeLimit(.minutes(1)), arguments: conflictingOrders)
    func conflictingOrdersFailTheTakeInsteadOfRewritingIt(frames: [RealtimeFrame]) async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened] + frames, onTurnDetectionOff: [Self.confirmed], onCommit: [Self.emptyCommit])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(results.allSatisfy { $0 == STTResult(text: "hello", state: .locked) })
        #expect(failure?.message == "OpenAI realtime STT reported conflicting speech orders")
        #expect(failure?.kind == .recoverable)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTranscriptWhoseCommitNeverArrivesFailsInsteadOfFinishing() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.completed("a", "hello")],
            onTurnDetectionOff: [Self.confirmed], onCommit: [Self.emptyCommit])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(results == [STTResult(text: "hello", state: .preview)])
        #expect(failure?.message == "OpenAI realtime STT never committed speech it had heard")
        #expect(failure?.kind == .recoverable)
    }

    @Test(.timeLimit(.minutes(1)))
    func commitsWithoutConfirmationLeaveARecoverableFailureInsteadOfAFinal() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.started("a")],
            onTurnDetectionOff: [
                Self.committed("a"), Self.completed("a", "hello"),
                Self.committed("b"), Self.completed("b", "world"),
            ])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(results.map(\.state) == [.locked, .locked])
        #expect(failure?.code == "stt-realtime-failed")
        #expect(failure?.kind == .recoverable)
        #expect(await Self.sentCommits(transport) == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aMarkedAutomaticCommitReportedLateDoesNotStandInForTheFinalOne() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.started("a")], onTurnDetectionOff: [Self.confirmed],
            onCommit: [
                Self.stopped("a"), Self.committed("a"), Self.committed("b"),
                Self.completed("b", "world"), Self.completed("a", "hello"),
            ])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(
            results == [
                STTResult(text: "world", state: .preview),
                STTResult(text: "hello world", state: .locked),
                STTResult(text: "hello world", state: .final),
            ])
        #expect(failure == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func theFinalCommitWaitsForTheItemItNamesAsItsPredecessor() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened], onTurnDetectionOff: [Self.confirmed],
            onCommit: [
                Self.committed("b", after: "a"), Self.completed("b", "world"), Self.completed("a", "hello"),
            ])

        let (results, _) = await Self.outcome(of: transport)

        #expect(results.last == STTResult(text: "hello world", state: .final))
        #expect(results.filter { $0.state == .final }.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func repeatedEventsNeitherFinishTheTakeNorRepeatItsText() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.committed("a"), Self.completed("a", "hello")],
            onTurnDetectionOff: [Self.confirmed, Self.confirmed],
            onCommit: [
                Self.committed("a"), Self.delta("a", "hello"), Self.completed("a", "hello"),
                Self.committed("b"), Self.committed("b"), Self.completed("b", "world"),
            ])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(
            results == [
                STTResult(text: "hello", state: .locked),
                STTResult(text: "hello world", state: .locked),
                STTResult(text: "hello world", state: .final),
            ])
        #expect(failure == nil)
        #expect(await Self.sentCommits(transport) == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aTakeThatHeardNoSpeechFinishesEmpty() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened], onTurnDetectionOff: [Self.confirmed], onCommit: [Self.emptyCommit])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(results == [STTResult(text: "", state: .final)])
        #expect(failure == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func anEmptyCommitFailsTheTakeWhenAnnouncedSpeechWasNeverCommitted() async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.started("a")], onTurnDetectionOff: [Self.confirmed],
            onCommit: [Self.emptyCommit])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(results.isEmpty)
        #expect(failure?.code == "stt-realtime-failed")
        #expect(failure?.kind == .recoverable)
    }

    @Test(.timeLimit(.minutes(1)), arguments: repliesThatDoNotConfirm)
    func anEndingTheProviderDoesNotConfirmFailsWithoutCommitting(reply: RealtimeFrame) async {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.started("a")], onTurnDetectionOff: [reply],
            onCommit: [Self.committed("a"), Self.completed("a", "hello")])

        let (results, failure) = await Self.outcome(of: transport)

        #expect(results.isEmpty)
        #expect(failure?.code == "stt-realtime-failed")
        #expect(failure?.kind == .recoverable)
        #expect(await Self.sentCommits(transport) == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func leavingBeforeTurnDetectionIsOffClosesTheTransportWithoutCommitting() async throws {
        let transport = ScriptedRealtimeTransport(
            frames: [Self.opened, Self.started("a")],
            onTurnDetectionOff: [Self.committed("a"), Self.completed("a", "hello")],
            onCommit: [Self.emptyCommit])

        for try await result in Self.transcription(over: transport) where result.state == .locked { break }
        await transport.waitUntilClosed()

        #expect(await Self.sentCommits(transport) == 0)
    }
}
