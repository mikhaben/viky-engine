import Foundation

/// A speech-to-text module.
///
/// One protocol serves both engine shapes. A batch engine ignores the `.stream` case and yields a
/// single `.final` result; a streaming engine consumes the live stream and yields `.preview` /
/// `.locked` results before its `.final` one. Which flow the session drives is decided by
/// ``capabilities`` — the session reads `streaming` at `turn.start` and never guesses from the
/// audio it happens to have.
public protocol STTEngine: Sendable {
    /// Names this instance (`"whisperkit"`, `"null-stt"`). ``ModuleKind/stt`` names the capability.
    var id: ModuleID { get }

    var capabilities: STTCapabilities { get }

    /// Whether the engine could run right now — model files present, endpoint configured. Cheap and
    /// side-effect-free; it must not download anything.
    func isAvailable() async -> Bool

    /// Warm-up (model load, session handshake). Idempotent: the consumer may call it more than
    /// once, and an adapter that loads a model here is expected to dedupe in-flight loads itself.
    func prepare() async throws(EngineFailure)

    /// Transcribes one take. Terminates the stream after the final result, or throws.
    ///
    /// Synchronous on purpose: the session needs the stream handle immediately so it can cancel it,
    /// and any awaiting belongs inside the task the adapter spawns. Cancelling the returned stream's
    /// task must abort the work.
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error>
}
