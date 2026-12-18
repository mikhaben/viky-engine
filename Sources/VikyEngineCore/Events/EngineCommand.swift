import Foundation

/// Everything a consumer can ask the engine to do.
///
/// `pushAudio` is deliberately absent: feeding raw PCM is an in-process escape hatch on
/// `EngineSession`, not a wire command, because a remote consumer that wants to send audio should
/// be sending it over the audio path rather than smuggling it through the control channel.
/// How a `speak` request relates to whatever is already playing.
public enum SpeakMode: String, Codable, Sendable {
    /// Cancel any active run regardless of request id, then begin this utterance. Also clears the
    /// queue.
    case interrupt
    /// Append to the FIFO; plays after the runs already queued.
    case enqueue
}

public enum EngineCommand: Sendable, Equatable {
    case configure(SessionPolicy)
    /// `transcribe` is additive: absent on the wire → `true`. When `false`, the turn still captures
    /// but skips STT entirely — it completes with an empty transcript and no STT effect, and needs
    /// no `stt` module (useful for capture-only or pure-playback sessions).
    case startTurn(origin: TurnOrigin, transcribe: Bool = true)
    case stopTurn
    case cancelTurn(reason: CancelReason)
    case speak(text: String, voice: String?, request: TTSRequestID, mode: SpeakMode = .interrupt)
    case cancelSpeech(request: TTSRequestID)
    case setInputDevice(AudioDeviceSelection)
}
