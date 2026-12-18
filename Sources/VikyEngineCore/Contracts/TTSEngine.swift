import Foundation

/// A text-to-speech module.
///
/// The engine's job ends at audio chunks; routing them to a device belongs to whatever owns the
/// output graph (which, once AEC lands, is the engine itself).
public protocol TTSEngine: Sendable {
    var id: ModuleID { get }

    var capabilities: TTSCapabilities { get }

    func isAvailable() async -> Bool

    /// Warm-up; idempotent, same contract as ``STTEngine/prepare()``.
    func prepare() async throws(EngineFailure)

    /// Synthesizes one request. Terminates the stream after the last chunk, or throws.
    ///
    /// Synchronous for the same reason as ``STTEngine/transcribe(_:)``: the caller needs the handle
    /// before the work starts.
    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error>

    /// Stops an in-flight request and terminates its stream. First-class rather than left to task
    /// cancellation because a synthesizer usually holds resources of its own, and idempotent because
    /// a cancel racing a natural finish is normal, not an error.
    func cancel(_ id: TTSRequestID) async
}
