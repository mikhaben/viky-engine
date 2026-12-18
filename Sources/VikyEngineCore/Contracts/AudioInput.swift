import Foundation

/// The capture source. The engine owns the audio pipeline; this is the seam a platform plugs into.
///
/// `AnyObject` because every real implementation wraps a long-lived hardware graph whose identity
/// matters — the session holds one and drives it across turns.
public protocol AudioInput: AnyObject, Sendable {
    /// Inputs available right now. Enumeration failures are recoverable: an empty or unreadable
    /// device list is a bad moment, not a dead session.
    func devices() async throws(EngineFailure) -> [AudioDevice]

    /// Hardware changes the input observes — a device unplugged, or the set of devices shifting.
    ///
    /// **Contract.** The stream is single-subscriber: a second caller supersedes the first, and the
    /// first's stream finishes. It finishes when the input is stopped, and a `start()` never returns
    /// a stream that is already dying. The default implementation yields an already-finished empty
    /// stream for inputs with no device observation.
    func deviceEvents() -> AsyncStream<AudioDeviceEvent>

    /// Returns the UID of the device the currently open graph actually bound, or `nil` before a
    /// graph is accepted. This is the engine's resolved value, not a second hardware lookup.
    func boundDeviceUID() async -> String?

    /// Records the consumer's preference. Resolution (exact UID → model match → system default) is
    /// the implementation's business, and a selection made while capture is running takes effect
    /// without the outward stream changing identity.
    func setPreferredDevice(_ selection: AudioDeviceSelection) async

    /// Opens the input and returns the chunk stream: 16 kHz mono Float32, always.
    ///
    /// Throwing here is the mic-denied path, and it is why the machine has a `captureFailed` input:
    /// a capture that cannot start must terminate the turn, never leave it waiting on a stream that
    /// will not produce.
    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk>

    /// Closes the input and finishes the stream. Idempotent.
    func stop() async

    /// Escape hatch: accept externally produced 16 kHz mono samples into the live stream.
    /// Returns false when this input owns real hardware and cannot accept pushes.
    ///
    /// The return value is the whole point. An input that silently discarded pushed audio would
    /// look identical, from the caller's side, to one that captured nothing — so the refusal is
    /// reported and the session turns it into `engine.error(code: "push-rejected")`.
    func push(_ samples: [Float]) async -> Bool
}

extension AudioInput {
    /// Inputs without a graph have no bound device.
    public func boundDeviceUID() async -> String? { nil }

    /// The default device-event stream: already finished and empty. Inputs with no hardware
    /// observation (and the test doubles that stand in for them) need observe nothing.
    public func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        AsyncStream { $0.finish() }
    }
}
