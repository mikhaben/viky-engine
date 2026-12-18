import Foundation

/// Coarse session state, for UI chrome. Fine-grained progress lives in the turn events.
public enum SessionState: String, Codable, Sendable { case idle, capturing, transcribing, speaking, error }

/// Which side of the audio graph an `audioLevel` sample describes.
public enum AudioLevelSource: String, Codable, Sendable { case capture, playback }

/// Everything the engine says. This vocabulary — not the module protocols — is the engine's real
/// API: it is what a future socket facade serializes, and it outlives every module behind it.
///
/// The type is deliberately not `Codable` itself. Serialization lives on ``EventFrame``, which
/// wraps an event in the versioned envelope; an event has no meaning on the wire without one.
public enum EngineEvent: Sendable, Equatable {
    case sessionState(SessionState)

    /// Throttled to ``SessionPolicy/levelEventInterval``. `source` says whether the level is coming
    /// off the microphone (`capture`) or off the playback graph (`playback`). Drives meters and
    /// widgets.
    case audioLevel(rms: Float, peak: Float, source: AudioLevelSource)

    /// A change in the capture hardware the input observed — forwarded from ``AudioInput/deviceEvents()``.
    case inputDeviceEvent(AudioDeviceEvent)

    /// Exactly one per turn.
    case turnStarted(turn: TurnID, origin: TurnOrigin)

    /// Streaming STT only.
    case sttPartial(turn: TurnID, text: String, state: STTResultState, language: String?)

    /// Terminal. Pairs with ``turnStarted(turn:origin:)`` exactly once, as do the two below.
    case turnCompleted(turn: TurnID, transcript: STTResult, timing: TurnTiming)
    case turnFailed(turn: TurnID, failure: EngineFailure, timing: TurnTiming)
    case turnCancelled(turn: TurnID, reason: CancelReason, verdict: PolicyVerdict?)

    /// Wall-clock progress for a single turn stage, emitted only while a stall reporter is armed
    /// (`SessionPolicy.stallReportSeconds > 0`). Excluded from replay comparisons — it is a
    /// liveness signal, not part of a turn's outcome.
    case turnProgress(turn: TurnID, stage: Stage, elapsedSeconds: Double)

    /// At most one per `speak` request, always followed by ``speechEnded(request:reason:)``.
    case speechStarted(request: TTSRequestID, voice: String?)
    /// Exactly one per `speak` request: the request's terminal event. A request cancelled while
    /// queued, or refused by a full queue, ends with no ``speechStarted(request:voice:)`` before it.
    /// `playedSeconds` is the audio actually confirmed at the device (0 = never reached it); a
    /// cancelled or superseded run that had begun playing reports its prefix. `timing` carries the
    /// per-run `tts`/`ttsFirstChunk`/`playback` marks.
    case speechEnded(request: TTSRequestID, reason: SpeechEndReason, playedSeconds: Double, timing: TurnTiming)

    /// Graceful absence: the session was asked to do something no assembled module provides.
    /// Not an error — the command is simply reported as unserviceable and the session lives on.
    case capabilityMissing(module: ModuleKind, command: String)

    /// A recoverable failure with no turn to attach to.
    case engineError(failure: EngineFailure)

    /// Decoder catch-all for a `type` this build does not know, including consumers' `x-` types.
    /// Produced only by decoding; encoding it throws (see ``EventFrame``).
    case unknown(type: String)
}
