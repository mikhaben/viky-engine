import Foundation

/// The registry a consumer assembles and hands to ``EngineSession``.
///
/// Every slot is optional, and that is the graceful-absence contract in one type: a session with no
/// TTS is a legal session that answers `speak` with `capability.missing` instead of crashing or
/// silently doing nothing. There is no plugin runtime and no message bus behind this — first-party
/// modules compiled into one binary need a protocol and a struct, and nothing more.
public struct EngineModules: Sendable {
    public var audio: (any AudioInput)?
    public var stt: (any STTEngine)?
    public var tts: (any TTSEngine)?
    public var aec: (any AECProcessing)?
    public var audioOutput: (any AudioOutput)?

    public init(
        audio: (any AudioInput)? = nil,
        stt: (any STTEngine)? = nil,
        tts: (any TTSEngine)? = nil,
        aec: (any AECProcessing)? = nil,
        audioOutput: (any AudioOutput)? = nil
    ) {
        self.audio = audio
        self.stt = stt
        self.tts = tts
        self.aec = aec
        self.audioOutput = audioOutput
    }
}
