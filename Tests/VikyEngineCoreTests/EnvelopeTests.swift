import Foundation
import Testing

@testable import VikyEngineCore

/// The engine's serialization boundary is its real API: typed in-process today, identical JSON on
/// the socket facade later. These tests pin that boundary — round-trip for every case in the
/// vocabulary, forward tolerance for types this build has never heard of, and one byte-exact golden
/// so a silent key rename cannot slip through a round-trip that agrees with itself.
@Suite struct EnvelopeTests {

    /// `.sortedKeys` everywhere: without it, JSON object key order is unspecified and no golden
    /// string could be pinned.
    private static func goldenEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    // MARK: - Fixtures

    private static let failure = EngineFailure(
        module: .stt,
        kind: .recoverable,
        code: "http-401",
        message: "provider rejected the API key",
        underlying: "URLError(.userAuthenticationRequired)"
    )

    private static func timing() -> TurnTiming {
        var timing = TurnTiming()
        timing.millis = [.capture: 2000, .stt: 350]
        return timing
    }

    private static func playbackTiming() -> TurnTiming {
        var timing = TurnTiming()
        timing.millis = [.playback: 42]
        return timing
    }

    /// Every ``EngineEvent`` case that has a wire representation. `.unknown` is deliberately absent
    /// — it is asserted separately to *throw* on encode.
    static let eventFixtures: [EventFrame] = [
        EventFrame(seq: 1, at: 0, event: .sessionState(.idle)),
        EventFrame(seq: 2, at: 12, event: .sessionState(.capturing)),
        EventFrame(seq: 3, at: 24, event: .audioLevel(rms: 0.25, peak: 0.5, source: .capture)),
        EventFrame(seq: 4, at: 36, event: .turnStarted(turn: 1, origin: .human)),
        EventFrame(seq: 5, at: 48, event: .turnStarted(turn: 2, origin: .api)),
        // Both optional-language shapes: absent and present.
        EventFrame(seq: 6, at: 60, event: .sttPartial(turn: 1, text: "hel", state: .preview, language: nil)),
        EventFrame(seq: 7, at: 72, event: .sttPartial(turn: 1, text: "hello", state: .locked, language: "en")),
        EventFrame(
            seq: 8,
            at: 84,
            event: .turnCompleted(
                turn: 1,
                transcript: STTResult(text: "hello world", state: .final, language: "en"),
                timing: timing()
            )
        ),
        // The fully populated transcript shape — optional confidence and word timings present.
        EventFrame(
            seq: 9,
            at: 96,
            event: .turnCompleted(
                turn: 2,
                transcript: STTResult(
                    text: "hello world",
                    state: .final,
                    language: "en",
                    confidence: 0.75,
                    words: [
                        WordTiming(word: "hello", start: 0, end: 0.5),
                        WordTiming(word: "world", start: 0.5, end: 1),
                    ]
                ),
                timing: timing()
            )
        ),
        EventFrame(seq: 10, at: 108, event: .turnFailed(turn: 1, failure: failure, timing: timing())),
        EventFrame(seq: 11, at: 120, event: .turnCancelled(turn: 1, reason: .policy, verdict: nil)),
        EventFrame(seq: 12, at: 132, event: .turnCancelled(turn: 2, reason: .superseded, verdict: nil)),
        EventFrame(seq: 13, at: 144, event: .speechStarted(request: "r-1", voice: nil)),
        EventFrame(
            seq: 14, at: 156, event: .speechStarted(request: "r-2", voice: "com.apple.voice.compact.en-US.Samantha")),
        // All three SpeechEndReason cases, including the labeled `failure` payload.
        EventFrame(
            seq: 15, at: 168,
            event: .speechEnded(request: "r-1", reason: .finished, playedSeconds: 0, timing: TurnTiming())),
        EventFrame(
            seq: 16, at: 180,
            event: .speechEnded(request: "r-2", reason: .cancelled, playedSeconds: 0, timing: TurnTiming())),
        EventFrame(
            seq: 17, at: 192,
            event: .speechEnded(
                request: "r-3", reason: .failed(failure: failure), playedSeconds: 0, timing: TurnTiming())),
        EventFrame(seq: 18, at: 204, event: .capabilityMissing(module: .tts, command: "speak")),
        EventFrame(seq: 19, at: 216, event: .engineError(failure: failure)),
        // The verdict payload when a take is dropped by policy — the measured duration and the gate
        // floor travel on the wire alongside the reason.
        EventFrame(
            seq: 20,
            at: 228,
            event: .turnCancelled(turn: 1, reason: .policy, verdict: .tooShort(seconds: 0.05, minimum: 0.2))
        ),
        // Stall progress while transcribing.
        EventFrame(seq: 21, at: 240, event: .turnProgress(turn: 1, stage: .stt, elapsedSeconds: 1.5)),
        // Capture-device changes: a named loss versus an unspecified shift in the set.
        EventFrame(
            seq: 22, at: 252, event: .inputDeviceEvent(.deviceLost(AudioDevice(id: "bt-uid", name: "AirPods Pro")))),
        EventFrame(seq: 23, at: 264, event: .inputDeviceEvent(.devicesChanged)),
    ]

    static let commandFixtures: [CommandFrame] = [
        CommandFrame(command: .configure(SessionPolicy())),
        CommandFrame(command: .startTurn(origin: .human)),
        CommandFrame(command: .startTurn(origin: .api)),
        CommandFrame(command: .startTurn(origin: .api, transcribe: false)),
        CommandFrame(command: .stopTurn),
        CommandFrame(command: .cancelTurn(reason: .user)),
        CommandFrame(command: .speak(text: "hello", voice: nil, request: "r-1")),
        CommandFrame(command: .speak(text: "hello", voice: "Samantha", request: "r-2")),
        CommandFrame(command: .cancelSpeech(request: "r-1")),
        CommandFrame(command: .setInputDevice(.systemDefault)),
        CommandFrame(command: .setInputDevice(.device(uid: "BuiltInMicrophoneDevice", modelID: nil))),
        CommandFrame(command: .setInputDevice(.device(uid: "bt-uid", modelID: "AirPods Pro"))),
    ]

    // MARK: - Round-trip

    @Test(arguments: eventFixtures)
    func eventFrameRoundTrips(_ frame: EventFrame) throws {
        let data = try Self.goldenEncoder().encode(frame)
        #expect(try JSONDecoder().decode(EventFrame.self, from: data) == frame)
    }

    @Test(arguments: commandFixtures)
    func commandFrameRoundTrips(_ frame: CommandFrame) throws {
        let data = try Self.goldenEncoder().encode(frame)
        #expect(try JSONDecoder().decode(CommandFrame.self, from: data) == frame)
    }

    /// Reads the `type` each fixture actually serializes to.
    private static func wireTypes<T: Encodable>(of frames: [T]) throws -> Set<String> {
        let encoder = goldenEncoder()
        return Set(
            try frames.map { frame in
                let object = try JSONSerialization.jsonObject(with: encoder.encode(frame))
                return (object as? [String: Any])?["type"] as? String ?? ""
            }
        )
    }

    /// The wire names are the contract with every future consumer, so they are pinned against the
    /// spec's vocabulary table rather than merely against themselves — a rename that round-trips
    /// happily with itself still breaks everyone already on the wire.
    @Test func wireTypeNamesMatchTheSpecVocabulary() {
        #expect(
            Set(EventType.allCases.map(\.rawValue)) == [
                "session.state", "audio.level", "turn.started", "stt.partial", "turn.completed",
                "turn.failed", "turn.cancelled", "turn.progress", "input.device", "speech.started", "speech.ended",
                "capability.missing", "engine.error",
            ]
        )
        #expect(
            Set(CommandType.allCases.map(\.rawValue)) == [
                "session.configure", "turn.start", "turn.stop", "turn.cancel", "speak",
                "speak.cancel", "audio.setInputDevice",
            ]
        )
    }

    /// Guards the fixture arrays themselves. The encoder's exhaustive switch forces a new
    /// `EngineEvent` case to acquire a wire name, but nothing forces it to acquire a *test* — this
    /// does, by failing the moment a wire type has no fixture round-tripping it.
    @Test func everyWireTypeHasARoundTripFixture() throws {
        #expect(try Self.wireTypes(of: Self.eventFixtures) == Set(EventType.allCases.map(\.rawValue)))
        #expect(try Self.wireTypes(of: Self.commandFixtures) == Set(CommandType.allCases.map(\.rawValue)))
    }

    // MARK: - Golden

    /// The one byte-exact pin. Covers the flat envelope layout, `TurnID` as a bare integer, omitted
    /// nil transcript fields, and `TurnTiming.millis` as a keyed object rather than an array.
    @Test func turnCompletedMatchesGoldenJSON() throws {
        let frame = EventFrame(
            seq: 4,
            at: 1500,
            event: .turnCompleted(
                turn: 1,
                transcript: STTResult(text: "hello world", state: .final, language: "en"),
                timing: Self.timing()
            )
        )
        let json = String(decoding: try Self.goldenEncoder().encode(frame), as: UTF8.self)
        #expect(
            json == #"""
                {"at":1500,"seq":4,"timing":{"millis":{"capture":2000,"stt":350}},"transcript":{"language":"en","state":"final","text":"hello world"},"turn":1,"type":"turn.completed","v":1}
                """#
        )
    }

    // MARK: - Forward tolerance

    /// A consumer's own `x-` extension type, with a payload this build knows nothing about.
    @Test func decodesConsumerExtensionTypeAsUnknown() throws {
        let json = #"{"v":1,"type":"x-custom","seq":9,"at":1.5,"foo":"bar"}"#
        let frame = try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        #expect(frame.event == .unknown(type: "x-custom"))
        #expect(frame.seq == 9)
        #expect(frame.at == 1.5)
    }

    /// A future engine version's event. Decoding must not throw — an event this build cannot read
    /// is one it can safely ignore.
    @Test func decodesFutureEngineTypeAsUnknown() throws {
        let json = #"{"v":1,"type":"totally.new","seq":1,"at":0}"#
        let frame = try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        #expect(frame.event == .unknown(type: "totally.new"))
    }

    /// The envelope version is preserved as decoded rather than normalized to 1, so a consumer can
    /// tell a v2 sender apart instead of having the fact erased.
    @Test func preservesDecodedEnvelopeVersion() throws {
        let json = #"{"v":2,"type":"turn.stopped-somehow","seq":1,"at":0}"#
        let frame = try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        #expect(frame.v == 2)
    }

    /// `.unknown` carries a name and no payload, so re-encoding it would fabricate a frame whose
    /// body was already dropped. Refused rather than silently emitted.
    @Test func encodingUnknownEventThrows() {
        let frame = EventFrame(seq: 1, at: 0, event: .unknown(type: "x-custom"))
        #expect(throws: EncodingError.self) {
            try Self.goldenEncoder().encode(frame)
        }
    }

    /// Commands get the opposite treatment: an instruction this build cannot read is one it would
    /// silently fail to carry out, so decoding throws instead of shrugging.
    @Test func decodingUnknownCommandTypeThrows() {
        let json = #"{"v":1,"type":"turn.teleport"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CommandFrame.self, from: Data(json.utf8))
        }
    }

    /// A `session.configure` from an older or newer consumer will be missing keys; every absent key
    /// falls back to its default rather than failing the whole command.
    @Test func partialPolicyPayloadFillsDefaults() throws {
        let json = #"{"v":1,"type":"session.configure","policy":{"minTakeSeconds":0.5}}"#
        let frame = try JSONDecoder().decode(CommandFrame.self, from: Data(json.utf8))
        guard case .configure(let policy) = frame.command else {
            Issue.record("expected a configure command, got \(frame.command)")
            return
        }
        let defaults = SessionPolicy()
        #expect(policy.minTakeSeconds == 0.5)
        #expect(policy.silenceFloorDBFS == defaults.silenceFloorDBFS)
        #expect(policy.maxTakeSeconds == defaults.maxTakeSeconds)
        #expect(policy.sttTimeoutSeconds == defaults.sttTimeoutSeconds)
        #expect(policy.levelEventInterval == defaults.levelEventInterval)
        #expect(policy.speechQueueLimit == defaults.speechQueueLimit)
        #expect(policy.sanitizeSpokenText == defaults.sanitizeSpokenText)
        #expect(policy.retainTakeAudio == defaults.retainTakeAudio)
        #expect(policy.stallReportSeconds == defaults.stallReportSeconds)
    }

    // MARK: - Additive compatibility fixtures

    @Test func oldFramesDecodeWithTheNewDefaults() throws {
        let oldAudio = try JSONDecoder().decode(
            EventFrame.self,
            from: Data(#"{"v":1,"type":"audio.level","seq":1,"at":0,"rms":0.25,"peak":0.5}"#.utf8))
        #expect(oldAudio.event == .audioLevel(rms: 0.25, peak: 0.5, source: .capture))

        let oldCancel = try JSONDecoder().decode(
            EventFrame.self,
            from: Data(#"{"v":1,"type":"turn.cancelled","seq":2,"at":0,"turn":1,"reason":"user"}"#.utf8))
        #expect(oldCancel.event == .turnCancelled(turn: 1, reason: .user, verdict: nil))

        let oldSpeech = try JSONDecoder().decode(
            EventFrame.self,
            from: Data(#"{"v":1,"type":"speech.ended","seq":3,"at":0,"request":"r","reason":{"case":"finished"}}"#.utf8)
        )
        #expect(
            oldSpeech.event
                == .speechEnded(
                    request: "r", reason: .finished, playedSeconds: 0, timing: TurnTiming()))

        let oldTurn = try JSONDecoder().decode(
            CommandFrame.self,
            from: Data(#"{"v":1,"type":"turn.start","origin":"human"}"#.utf8))
        #expect(oldTurn.command == .startTurn(origin: .human, transcribe: true))

        let oldSpeak = try JSONDecoder().decode(
            CommandFrame.self,
            from: Data(#"{"v":1,"type":"speak","text":"hello","request":"r"}"#.utf8))
        #expect(
            oldSpeak.command
                == .speak(
                    text: "hello", voice: nil, request: "r", mode: .interrupt))
    }

    @Test func newFrameGoldensPinTheFiveAdditiveShapes() throws {
        let encoder = Self.goldenEncoder()
        let frames: [(Encodable, String)] = [
            (
                EventFrame(seq: 1, at: 0, event: .audioLevel(rms: 0.25, peak: 0.5, source: .playback)),
                #"{"at":0,"peak":0.5,"rms":0.25,"seq":1,"source":"playback","type":"audio.level","v":1}"#
            ),
            (
                EventFrame(
                    seq: 1, at: 0,
                    event: .turnCancelled(
                        turn: 1, reason: .policy, verdict: .tooShort(seconds: 0.05, minimum: 0.2))),
                #"{"at":0,"reason":"policy","seq":1,"turn":1,"type":"turn.cancelled","v":1,"verdict":{"case":"tooShort","minimum":0.2,"seconds":0.05}}"#
            ),
            (
                EventFrame(
                    seq: 1, at: 0,
                    event: .speechEnded(
                        request: "r", reason: .finished, playedSeconds: 1.25,
                        timing: Self.playbackTiming())),
                #"{"at":0,"playedSeconds":1.25,"reason":{"case":"finished"},"request":"r","seq":1,"timing":{"millis":{"playback":42}},"type":"speech.ended","v":1}"#
            ),
            (
                CommandFrame(command: .startTurn(origin: .api, transcribe: false)),
                #"{"origin":"api","transcribe":false,"type":"turn.start","v":1}"#
            ),
            (
                CommandFrame(
                    command: .speak(
                        text: "hello", voice: "Samantha", request: "r", mode: .enqueue)),
                #"{"mode":"enqueue","request":"r","text":"hello","type":"speak","v":1,"voice":"Samantha"}"#
            ),
        ]
        for (frame, expected) in frames {
            #expect(String(decoding: try encoder.encode(frame), as: UTF8.self) == expected)
        }
    }
}
