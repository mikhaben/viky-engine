import Testing
import VikyEngineAppleAudio
import VikyEngineCore
import VikyRust

struct MixedSessionTests {
    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases, SpeechGap.allCases)
    func speakingWithoutAModuleReportsTheMissingCapability(_ backend: Backend, gap: SpeechGap) async throws {
        let session = try backend.makeMixedSession(gap.modules)
        var listener = await MixedListener(session)

        await session.speak("first", as: "r1")
        await session.send(.cancelSpeech(request: "r1"))
        await session.shutdown()

        let events = await listener.read()
        #expect(milestones(events) == ["missing \(gap.module.rawValue) for speak"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func aSharedGraphPlaysOverALiveTakeWithoutDisturbingEither(_ backend: Backend) async throws {
        let graph = DuplexGraph()
        let voice = HeldVoice()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: voice, audioOutput: graph.output))
        var listener = await MixedListener(session)

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.pushAudio(firstHalf)
        var events = await listener.read(through: "level capture")
        await session.speak("first", as: "r1")
        let playing = await listener.read(through: "level playback")
        #expect(playing.last == .audioLevel(rms: 0.25, peak: 0.25, source: .playback))
        events += playing
        #expect(graph.isCapturing && graph.isPlaying)

        await session.send(.setInputDevice(.systemDefault))
        #expect(graph.isPlaying)
        await session.pushAudio(secondHalf)
        events += await listener.read(through: "level capture")
        voice.finish("first")
        events += await listener.read(through: "r1 finished")
        guard case .speechEnded(_, _, let playedSeconds, _)? = events.last else {
            Issue.record("Expected the request to finish, received \(events)")
            return
        }
        #expect(abs(playedSeconds - 0.1) < 0.000_001)

        await session.speak("second", as: "r2")
        events += await listener.read(through: "level playback")
        await session.send(.stopTurn)
        #expect(!graph.isCapturing)
        #expect(graph.isPlaying)
        voice.finish("second")
        events += await listener.read(through: "r2 finished")
        await session.shutdown()
        events += await listener.read()

        #expect(
            milestones(events) == [
                "turn 1 started", "r1 started", "r1 finished", "r2 started", "turn 1 completed", "r2 finished",
            ])
        #expect(states(events) == [.capturing, .speaking, .capturing, .speaking, .idle])
        #expect(await session.takeAudio(for: 1) == firstHalf + secondHalf)
        #expect(graph.selections == [.systemDefault])
        #expect(!graph.isPlaying)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func speechStartsWhileTheMicrophoneIsStillOpening(_ backend: Backend) async throws {
        let opening = AudioGate()
        let graph = DuplexGraph(opening: opening)
        let voice = HeldVoice()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: voice, audioOutput: graph.output))
        var listener = await MixedListener(session)

        let starting = Task { await session.send(.startTurn(origin: .human, transcribe: false)) }
        await graph.openRequested.wait()
        await session.speak("first", as: "r1")
        var events = await listener.read(through: "r1 started")
        await opening.open()
        await starting.value
        await session.shutdown()
        events += await listener.read()

        #expect(milestones(events) == ["r1 started", "turn 1 started", "turn 1 cancelled", "r1 cancelled"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func speechEndingWhileTheMicrophoneIsStillOpeningShowsCapturing(_ backend: Backend) async throws {
        let opening = AudioGate()
        let graph = DuplexGraph(opening: opening)
        let voice = HeldVoice()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: voice, audioOutput: graph.output))
        var listener = await MixedListener(session)

        let starting = Task { await session.send(.startTurn(origin: .human, transcribe: false)) }
        await graph.openRequested.wait()
        await session.speak("first", as: "r1")
        voice.finish("first")
        var events = await listener.read(through: "r1 finished")
        await session.send(.cancelSpeech(request: "r1"))
        await opening.open()
        await starting.value
        await session.shutdown()
        events += await listener.read()

        #expect(
            events.suffix(4) == [
                .sessionState(.capturing),
                .turnStarted(turn: 1, origin: .human),
                .turnCancelled(turn: 1, reason: .user, verdict: nil),
                .sessionState(.idle),
            ])
        #expect(states(events) == [.speaking, .capturing, .idle])
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func fatalSpeechNeverHoldsCommandsBehindAnOpeningMicrophone(_ backend: Backend) async throws {
        let dead = EngineFailure(module: .tts, kind: .fatal, code: "voice-dead", message: "Synthetic fatal failure")
        let opening = AudioGate()
        let graph = DuplexGraph(opening: opening)
        let voice = HeldVoice()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: voice, audioOutput: graph.output))
        var listener = await MixedListener(session)

        let starting = Task { await session.send(.startTurn(origin: .human, transcribe: false)) }
        await graph.openRequested.wait()
        await session.speak("first", as: "r1")
        voice.finish("first", throwing: dead)
        var events = await listener.read(through: "r1 failed voice-dead")
        await session.send(.cancelSpeech(request: "r1"))
        await session.speak("second", as: "r2")
        await opening.open()
        await starting.value
        events += await listener.read()

        #expect(
            milestones(events) == [
                "r1 started", "r1 failed voice-dead", "turn 1 started", "turn 1 failed voice-dead",
                "engine voice-dead", "error",
            ])
        #expect(!graph.isCapturing && !graph.isPlaying)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func interruptingReturnsOnceTheReplacementHasStarted(_ backend: Backend) async throws {
        let graph = DuplexGraph()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: HeldVoice(), audioOutput: graph.output))
        var listener = await MixedListener(session)

        await session.speak("first", as: "r1")
        await session.speak("second", as: "r2", mode: .enqueue)
        await session.speak("third", as: "r3")
        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.shutdown()

        let events = await listener.read()
        #expect(
            milestones(events) == [
                "r1 started", "r2 cancelled", "r1 cancelled", "r3 started", "turn 1 started", "turn 1 cancelled",
                "r3 cancelled",
            ])
        #expect(!graph.isPlaying)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func cancellingSettlesOnlyTheNamedRequestBeforeReturning(_ backend: Backend) async throws {
        let graph = DuplexGraph()
        let voice = HeldVoice()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: voice, audioOutput: graph.output))
        var listener = await MixedListener(session)

        await session.speak("first", as: "r1")
        await session.speak("second", as: "r2", mode: .enqueue)
        await session.speak("third", as: "r3", mode: .enqueue)
        await session.send(.cancelSpeech(request: "unknown"))
        await session.send(.cancelSpeech(request: "r2"))
        await session.send(.cancelSpeech(request: "r1"))
        await session.send(.startTurn(origin: .human, transcribe: false))
        voice.finish("third")
        let events = await listener.read(through: "r3 finished")
        await session.shutdown()

        #expect(
            milestones(events) == [
                "r1 started", "r2 cancelled", "r1 cancelled", "r3 started", "turn 1 started", "r3 finished",
            ])
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func anAcceptedPolicyLimitsTheQueueAndARefusedOneDoesNot(_ backend: Backend) async throws {
        let graph = DuplexGraph()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: HeldVoice(), audioOutput: graph.output))
        var listener = await MixedListener(session)
        var limited = mixedPolicy()
        limited.speechQueueLimit = 1
        var invalid = mixedPolicy()
        invalid.minTakeSeconds = .nan

        await session.send(.configure(limited))
        await session.send(.configure(invalid))
        await session.speak("first", as: "r1")
        await session.speak("second", as: "r2", mode: .enqueue)
        await session.speak("again", as: "r1", mode: .enqueue)
        await session.speak("third", as: "r3", mode: .enqueue)
        await session.shutdown()

        let events = await listener.read()
        #expect(
            milestones(events) == [
                "engine invalid-value", "r1 started", "engine speech-request-duplicate", "engine speech-queue-full",
                "r3 failed speech-queue-full", "r2 cancelled", "r1 cancelled",
            ])
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func aRecoverableFailureMovesOnToTheNextRequest(_ backend: Backend) async throws {
        let refusal = EngineFailure(
            module: .audioOutput, kind: .recoverable, code: "output-refused", message: "Synthetic refusal")
        let busy = EngineFailure(module: .tts, kind: .recoverable, code: "voice-busy", message: "Synthetic failure")
        let graph = DuplexGraph(refusingFirstUtterance: refusal)
        let voice = HeldVoice()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: voice, audioOutput: graph.output))
        var listener = await MixedListener(session)

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.speak("first", as: "r1")
        var events = await listener.read(through: "r1 failed output-refused")
        await session.speak("second", as: "r2")
        await session.speak("third", as: "r3", mode: .enqueue)
        voice.finish("second", throwing: busy)
        voice.finish("third")
        events += await listener.read(through: "r3 finished")
        await session.shutdown()
        events += await listener.read()

        #expect(
            milestones(events) == [
                "turn 1 started", "r1 started", "r1 failed output-refused", "r2 started", "r2 failed voice-busy",
                "r3 started", "r3 finished", "turn 1 cancelled",
            ])
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func fatalSpeechEndsTheLiveTurnAndTheSession(_ backend: Backend) async throws {
        let dead = EngineFailure(module: .tts, kind: .fatal, code: "voice-dead", message: "Synthetic fatal failure")
        let graph = DuplexGraph()
        let voice = HeldVoice()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: voice, audioOutput: graph.output))
        var listener = await MixedListener(session)

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.speak("first", as: "r1")
        await session.speak("second", as: "r2", mode: .enqueue)
        await session.pushAudio(firstHalf)
        var events = await listener.read(through: "level capture")
        voice.finish("first", throwing: dead)
        events += await listener.read()

        #expect(
            milestones(events) == [
                "turn 1 started", "r1 started", "r1 failed voice-dead", "turn 1 failed voice-dead",
                "engine voice-dead", "error", "r2 cancelled",
            ])
        #expect(states(events).last == .error)
        #expect(await session.takeAudio(for: 1) == firstHalf)
        #expect(!graph.isCapturing && !graph.isPlaying)
        await session.speak("third", as: "r3")
        await session.shutdown()
        var closed = await MixedListener(session)
        #expect(await closed.read() == [])
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func shutdownEndsTheTurnThenEveryRequestThenGoesIdle(_ backend: Backend) async throws {
        let graph = DuplexGraph()
        let session = try backend.makeMixedSession(
            EngineModules(audio: graph.input, tts: HeldVoice(), audioOutput: graph.output))
        var listener = await MixedListener(session)

        await session.send(.startTurn(origin: .human, transcribe: false))
        await session.speak("first", as: "r1")
        await session.speak("second", as: "r2", mode: .enqueue)
        await session.shutdown()

        let events = await listener.read()
        #expect(
            milestones(events) == [
                "turn 1 started", "r1 started", "turn 1 cancelled", "r2 cancelled", "r1 cancelled",
            ])
        #expect(states(events) == [.capturing, .speaking, .idle])
        #expect(events.last == .sessionState(.idle))
        #expect(!graph.isCapturing && !graph.isPlaying)
    }

    @Test(.timeLimit(.minutes(1)), arguments: Backend.allCases)
    func theVoiceProcessingPairAssemblesWithoutOpeningItsGraph(_ backend: Backend) async throws {
        let duplex = AppleVoiceProcessingAudio()
        let input = duplex.input
        let output = duplex.output
        #expect(ObjectIdentifier(input) != ObjectIdentifier(output))
        let session = try backend.makeMixedSession(
            EngineModules(audio: input, tts: HeldVoice(), audioOutput: output))
        var listener = await MixedListener(session)

        await session.pushAudio(firstHalf)
        await session.send(.configure(mixedPolicy()))
        await session.send(.cancelSpeech(request: "unknown"))
        await session.shutdown()

        let events = await listener.read()
        #expect(milestones(events) == ["engine push-rejected"])
    }
}

enum SpeechGap: CaseIterable, Sendable {
    case everything, voice, output

    var modules: EngineModules {
        switch self {
        case .everything: EngineModules(audio: NullAudioInput())
        case .voice: EngineModules(audio: NullAudioInput(), audioOutput: NullAudioOutput())
        case .output: EngineModules(audio: NullAudioInput(), tts: NullTTS())
        }
    }

    var module: ModuleKind { self == .output ? .audioOutput : .tts }
}

private let firstHalf = [Float](repeating: 0.5, count: 8_000)
private let secondHalf = [Float](repeating: -0.5, count: 8_000)
