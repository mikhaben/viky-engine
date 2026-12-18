import Foundation

/// The result of one utterance's playback.
public enum UtteranceOutcome: Sendable, Equatable {
    /// Every sample scheduled for this utterance has actually played.
    case rendered(seconds: Double)
    /// `flush()` cut the utterance; `seconds` is the audio confirmed played before the cut.
    case superseded(seconds: Double)
}

/// A streamed mono Float32 audio output.
///
/// Samples are mono Float32 values. The rate passed to ``beginUtterance(sampleRate:)`` is the
/// authority for that utterance; every ``enqueue(_:sampleRate:)`` chunk must declare exactly the
/// same rate. Implementations serialize calls: concurrent enqueue/finish/flush calls are safe, but
/// the ordering of an enqueue racing with finish is unspecified.
public protocol AudioOutput: AnyObject, Sendable {
    /// Output devices available right now.
    func devices() async throws(EngineFailure) -> [AudioDevice]

    /// Records the preferred output device.
    func setPreferredDevice(_ selection: AudioDeviceSelection) async

    /// Opens one utterance at `sampleRate`, which becomes the authority for all its chunks.
    func beginUtterance(sampleRate: Double) async throws(EngineFailure)

    /// Enqueues mono Float32 samples. The declared chunk rate must equal the utterance rate; no
    /// silent resampling or pitch shift is performed.
    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure)

    /// Closes the utterance after its final scheduled sample has actually played. A rendered outcome
    /// reports all samples played; a superseded outcome reports the played prefix after a flush.
    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome

    /// Cuts and closes the open utterance, returning confirmed played seconds. The superseded
    /// outcome is not an error. With no open utterance this is a no-op returning zero.
    @discardableResult func flush() async -> Double

    /// Implies `flush()` and releases the output device. It is idempotent.
    func stop() async

    /// Playback level, throttled by the consumer's policy. One subscriber: a second call supersedes
    /// the first, and the stream finishes on `stop()`. The default is an immediately-finished empty
    /// stream, so an output that does no metering still satisfies the contract.
    func levelEvents() -> AsyncStream<AudioLevelSample>
}

/// A single playback-level measurement, mirroring ``ChunkStats``.
public struct AudioLevelSample: Sendable, Equatable {
    public var rms: Float
    public var peak: Float

    public init(rms: Float, peak: Float) {
        self.rms = rms
        self.peak = peak
    }
}

extension AudioOutput {
    public func levelEvents() -> AsyncStream<AudioLevelSample> {
        AsyncStream(AudioLevelSample.self) { $0.finish() }
    }
}

/// Shared output-rate validation. A rate must be finite and greater than zero.
package enum AudioOutputValidation {
    package static func validateRate(_ rate: Double) throws(EngineFailure) {
        guard rate.isFinite, rate > 0 else {
            throw EngineFailure(
                module: .audioOutput,
                kind: .recoverable,
                code: "audio-output-rate",
                message: "audio output rate must be finite and greater than zero; asked_rate=\(rate)"
            )
        }
    }
}
