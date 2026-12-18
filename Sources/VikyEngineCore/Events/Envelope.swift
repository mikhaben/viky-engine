import Foundation

/// The wire `type` of every event this build knows.
///
/// Kept as a closed enum so the encoder switch is exhaustive: adding an ``EngineEvent`` case
/// without giving it a wire name becomes a compile error rather than a silently unserializable
/// event. Decoding a string that is not in here is not an error — see ``EventFrame``.
///
/// Internal rather than private so the round-trip tests can assert that every wire type has a
/// fixture; a new case then fails the suite instead of shipping untested.
enum EventType: String, CaseIterable {
    case sessionState = "session.state"
    case audioLevel = "audio.level"
    case inputDevice = "input.device"
    case turnStarted = "turn.started"
    case sttPartial = "stt.partial"
    case turnCompleted = "turn.completed"
    case turnFailed = "turn.failed"
    case turnCancelled = "turn.cancelled"
    case turnProgress = "turn.progress"
    case speechStarted = "speech.started"
    case speechEnded = "speech.ended"
    case capabilityMissing = "capability.missing"
    case engineError = "engine.error"
}

/// The wire `type` of every command this build knows. Internal for the same reason as ``EventType``.
enum CommandType: String, CaseIterable {
    case configure = "session.configure"
    case startTurn = "turn.start"
    case stopTurn = "turn.stop"
    case cancelTurn = "turn.cancel"
    case speak = "speak"
    case cancelSpeech = "speak.cancel"
    case setInputDevice = "audio.setInputDevice"
}

/// Keys for both frames. One flat container: the envelope fields and the event's own payload share
/// a single JSON object, so `{"v":1,"type":"turn.started","seq":3,"at":123,"turn":1,"origin":"human"}`
/// is the whole frame — no nested `"payload"` indirection for a consumer to unwrap.
private enum FrameKey: String, CodingKey {
    case v, type, seq, at
    case state, rms, peak
    case turn, origin, text, language, transcript, timing, failure, reason
    case request, voice
    case module, command
    case policy, device
    case mode, source, playedSeconds
    case verdict, transcribe, stage, elapsedSeconds
    case event, lostDevice
}

/// An ``EngineEvent`` in the versioned envelope — the engine's serialization boundary.
///
/// Typed in-process, identical JSON on the future socket facade, which is why the round-trip is
/// golden-tested here rather than left to the transport.
public struct EventFrame: Codable, Sendable, Equatable {
    /// Schema version. Always `1` on frames this build produces; preserved as decoded on frames it
    /// reads, so a consumer can tell a v2 sender apart instead of having the fact erased.
    public var v: Int
    /// Monotonic per session, from the first event.
    public var seq: UInt64
    /// Milliseconds since the session's monotonic epoch.
    public var at: Double
    public var event: EngineEvent

    public init(seq: UInt64, at: Double, event: EngineEvent) {
        self.v = 1
        self.seq = seq
        self.at = at
        self.event = event
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: FrameKey.self)
        let type = try c.decode(String.self, forKey: .type)

        // A `type` this build does not know is forward compatibility, not corruption: a newer
        // engine's event, or a consumer's own `x-` extension. It decodes; it never throws.
        let event: EngineEvent
        switch EventType(rawValue: type) {
        case .sessionState:
            event = .sessionState(try c.decode(SessionState.self, forKey: .state))
        case .audioLevel:
            event = .audioLevel(
                rms: try c.decode(Float.self, forKey: .rms),
                peak: try c.decode(Float.self, forKey: .peak),
                source: try c.decodeIfPresent(AudioLevelSource.self, forKey: .source) ?? .capture
            )
        case .turnStarted:
            event = .turnStarted(
                turn: try c.decode(TurnID.self, forKey: .turn),
                origin: try c.decode(TurnOrigin.self, forKey: .origin)
            )
        case .sttPartial:
            event = .sttPartial(
                turn: try c.decode(TurnID.self, forKey: .turn),
                text: try c.decode(String.self, forKey: .text),
                state: try c.decode(STTResultState.self, forKey: .state),
                language: try c.decodeIfPresent(String.self, forKey: .language)
            )
        case .turnCompleted:
            event = .turnCompleted(
                turn: try c.decode(TurnID.self, forKey: .turn),
                transcript: try c.decode(STTResult.self, forKey: .transcript),
                timing: try c.decode(TurnTiming.self, forKey: .timing)
            )
        case .turnFailed:
            event = .turnFailed(
                turn: try c.decode(TurnID.self, forKey: .turn),
                failure: try c.decode(EngineFailure.self, forKey: .failure),
                timing: try c.decode(TurnTiming.self, forKey: .timing)
            )
        case .turnCancelled:
            event = .turnCancelled(
                turn: try c.decode(TurnID.self, forKey: .turn),
                reason: try c.decode(CancelReason.self, forKey: .reason),
                verdict: try c.decodeIfPresent(PolicyVerdict.self, forKey: .verdict)
            )
        case .turnProgress:
            event = .turnProgress(
                turn: try c.decode(TurnID.self, forKey: .turn),
                stage: try c.decode(Stage.self, forKey: .stage),
                elapsedSeconds: try c.decode(Double.self, forKey: .elapsedSeconds)
            )
        case .inputDevice:
            switch try c.decode(String.self, forKey: .event) {
            case "deviceLost":
                event = .inputDeviceEvent(.deviceLost(try c.decode(AudioDevice.self, forKey: .lostDevice)))
            case "devicesChanged":
                event = .inputDeviceEvent(.devicesChanged)
            case let other:
                event = .unknown(type: "\(type).\(other)")
            }
        case .speechStarted:
            event = .speechStarted(
                request: try c.decode(TTSRequestID.self, forKey: .request),
                voice: try c.decodeIfPresent(String.self, forKey: .voice)
            )
        case .speechEnded:
            event = .speechEnded(
                request: try c.decode(TTSRequestID.self, forKey: .request),
                reason: try c.decode(SpeechEndReason.self, forKey: .reason),
                playedSeconds: try c.decodeIfPresent(Double.self, forKey: .playedSeconds) ?? 0,
                timing: try c.decodeIfPresent(TurnTiming.self, forKey: .timing) ?? TurnTiming()
            )
        case .capabilityMissing:
            event = .capabilityMissing(
                module: try c.decode(ModuleKind.self, forKey: .module),
                command: try c.decode(String.self, forKey: .command)
            )
        case .engineError:
            event = .engineError(failure: try c.decode(EngineFailure.self, forKey: .failure))
        case nil:
            event = .unknown(type: type)
        }

        self.init(
            seq: try c.decode(UInt64.self, forKey: .seq),
            at: try c.decode(Double.self, forKey: .at),
            event: event
        )
        self.v = try c.decode(Int.self, forKey: .v)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: FrameKey.self)
        try c.encode(v, forKey: .v)
        try c.encode(seq, forKey: .seq)
        try c.encode(at, forKey: .at)

        switch event {
        case .sessionState(let state):
            try c.encode(EventType.sessionState.rawValue, forKey: .type)
            try c.encode(state, forKey: .state)
        case .audioLevel(let rms, let peak, let source):
            try c.encode(EventType.audioLevel.rawValue, forKey: .type)
            try c.encode(rms, forKey: .rms)
            try c.encode(peak, forKey: .peak)
            try c.encode(source, forKey: .source)
        case .turnStarted(let turn, let origin):
            try c.encode(EventType.turnStarted.rawValue, forKey: .type)
            try c.encode(turn, forKey: .turn)
            try c.encode(origin, forKey: .origin)
        case .sttPartial(let turn, let text, let state, let language):
            try c.encode(EventType.sttPartial.rawValue, forKey: .type)
            try c.encode(turn, forKey: .turn)
            try c.encode(text, forKey: .text)
            try c.encode(state, forKey: .state)
            try c.encodeIfPresent(language, forKey: .language)
        case .turnCompleted(let turn, let transcript, let timing):
            try c.encode(EventType.turnCompleted.rawValue, forKey: .type)
            try c.encode(turn, forKey: .turn)
            try c.encode(transcript, forKey: .transcript)
            try c.encode(timing, forKey: .timing)
        case .turnFailed(let turn, let failure, let timing):
            try c.encode(EventType.turnFailed.rawValue, forKey: .type)
            try c.encode(turn, forKey: .turn)
            try c.encode(failure, forKey: .failure)
            try c.encode(timing, forKey: .timing)
        case .turnCancelled(let turn, let reason, let verdict):
            try c.encode(EventType.turnCancelled.rawValue, forKey: .type)
            try c.encode(turn, forKey: .turn)
            try c.encode(reason, forKey: .reason)
            try c.encodeIfPresent(verdict, forKey: .verdict)
        case .turnProgress(let turn, let stage, let elapsedSeconds):
            try c.encode(EventType.turnProgress.rawValue, forKey: .type)
            try c.encode(turn, forKey: .turn)
            try c.encode(stage, forKey: .stage)
            try c.encode(elapsedSeconds, forKey: .elapsedSeconds)
        case .inputDeviceEvent(let deviceEvent):
            try c.encode(EventType.inputDevice.rawValue, forKey: .type)
            switch deviceEvent {
            case .deviceLost(let device):
                try c.encode("deviceLost", forKey: .event)
                try c.encode(device, forKey: .lostDevice)
            case .devicesChanged:
                try c.encode("devicesChanged", forKey: .event)
            case .unknown(let type):
                throw EncodingError.invalidValue(
                    type,
                    EncodingError.Context(
                        codingPath: c.codingPath,
                        debugDescription: "unknown input.device subtype has no retained wire payload"))
            }
        case .speechStarted(let request, let voice):
            try c.encode(EventType.speechStarted.rawValue, forKey: .type)
            try c.encode(request, forKey: .request)
            try c.encodeIfPresent(voice, forKey: .voice)
        case .speechEnded(let request, let reason, let playedSeconds, let timing):
            try c.encode(EventType.speechEnded.rawValue, forKey: .type)
            try c.encode(request, forKey: .request)
            try c.encode(reason, forKey: .reason)
            try c.encode(playedSeconds, forKey: .playedSeconds)
            try c.encode(timing, forKey: .timing)
        case .capabilityMissing(let module, let command):
            try c.encode(EventType.capabilityMissing.rawValue, forKey: .type)
            try c.encode(module, forKey: .module)
            try c.encode(command, forKey: .command)
        case .engineError(let failure):
            try c.encode(EventType.engineError.rawValue, forKey: .type)
            try c.encode(failure, forKey: .failure)
        case .unknown(let type):
            // `.unknown` exists only because decoding is forward-tolerant; it carries a name and no
            // payload. Re-encoding it would fabricate a frame whose body this build already dropped,
            // so it is refused. Relaying foreign frames verbatim is the socket facade's job.
            throw EncodingError.invalidValue(
                event,
                EncodingError.Context(
                    codingPath: c.codingPath,
                    debugDescription: """
                        EngineEvent.unknown(type: "\(type)") has no wire representation. It is \
                        produced only by decoding a type this build does not know, and its payload \
                        was not retained. Encode the original frame instead.
                        """
                )
            )
        }
    }
}

/// An ``EngineCommand`` in the versioned envelope.
///
/// Commands carry `v` only — `seq` and `at` are event-side, stamped by the engine that emits them.
///
/// Unlike ``EventFrame``, an unrecognized command `type` throws: an event this build cannot read is
/// something it can safely ignore, whereas a command it cannot read is an instruction it would
/// silently fail to carry out.
public struct CommandFrame: Codable, Sendable, Equatable {
    public var v: Int
    public var command: EngineCommand

    public init(command: EngineCommand) {
        self.v = 1
        self.command = command
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: FrameKey.self)
        let type = try c.decode(String.self, forKey: .type)

        guard let known = CommandType(rawValue: type) else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: """
                    Unrecognized command type "\(type)". Known types: \
                    \(CommandType.allCases.map(\.rawValue).sorted().joined(separator: ", ")).
                    """
            )
        }

        let command: EngineCommand
        switch known {
        case .configure:
            command = .configure(try c.decode(SessionPolicy.self, forKey: .policy))
        case .startTurn:
            command = .startTurn(
                origin: try c.decode(TurnOrigin.self, forKey: .origin),
                transcribe: try c.decodeIfPresent(Bool.self, forKey: .transcribe) ?? true
            )
        case .stopTurn:
            command = .stopTurn
        case .cancelTurn:
            command = .cancelTurn(reason: try c.decode(CancelReason.self, forKey: .reason))
        case .speak:
            command = .speak(
                text: try c.decode(String.self, forKey: .text),
                voice: try c.decodeIfPresent(String.self, forKey: .voice),
                request: try c.decode(TTSRequestID.self, forKey: .request),
                mode: try c.decodeIfPresent(SpeakMode.self, forKey: .mode) ?? .interrupt
            )
        case .cancelSpeech:
            command = .cancelSpeech(request: try c.decode(TTSRequestID.self, forKey: .request))
        case .setInputDevice:
            command = .setInputDevice(try c.decode(AudioDeviceSelection.self, forKey: .device))
        }

        self.init(command: command)
        self.v = try c.decode(Int.self, forKey: .v)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: FrameKey.self)
        try c.encode(v, forKey: .v)

        switch command {
        case .configure(let policy):
            try c.encode(CommandType.configure.rawValue, forKey: .type)
            try c.encode(policy, forKey: .policy)
        case .startTurn(let origin, let transcribe):
            try c.encode(CommandType.startTurn.rawValue, forKey: .type)
            try c.encode(origin, forKey: .origin)
            try c.encode(transcribe, forKey: .transcribe)
        case .stopTurn:
            try c.encode(CommandType.stopTurn.rawValue, forKey: .type)
        case .cancelTurn(let reason):
            try c.encode(CommandType.cancelTurn.rawValue, forKey: .type)
            try c.encode(reason, forKey: .reason)
        case .speak(let text, let voice, let request, let mode):
            try c.encode(CommandType.speak.rawValue, forKey: .type)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(voice, forKey: .voice)
            try c.encode(request, forKey: .request)
            try c.encode(mode, forKey: .mode)
        case .cancelSpeech(let request):
            try c.encode(CommandType.cancelSpeech.rawValue, forKey: .type)
            try c.encode(request, forKey: .request)
        case .setInputDevice(let selection):
            try c.encode(CommandType.setInputDevice.rawValue, forKey: .type)
            try c.encode(selection, forKey: .device)
        }
    }
}
