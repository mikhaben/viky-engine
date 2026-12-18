import AVFoundation
import Foundation
import VikyEngineCore

/// Streamed output backed by a private `AVAudioEngine`.
///
/// The engine object is created eagerly, but no node is touched until the first utterance begins.
/// In particular this wrapper never accesses `inputNode`; output-only consumers must not light the
/// microphone indicator merely by constructing a speaker. Once an utterance ends the engine stops
/// and the graph is discarded, and the next utterance builds it again.
public final class AppleAudioOutput: AudioOutput, @unchecked Sendable {
    private let core: PlaybackCore

    public func levelEvents() -> AsyncStream<AudioLevelSample> { core.levelEvents() }

    public init() {
        // AVAudioEngine allocation itself does not instantiate an input unit or open a graph.
        self.core = PlaybackCore(engine: AVAudioEngine(), standalone: true)
    }

    public func devices() async throws(EngineFailure) -> [AudioDevice] {
        try core.devices()
    }

    public func setPreferredDevice(_ selection: AudioDeviceSelection) async {
        await core.setPreferredDevice(selection)
    }

    public func beginUtterance(sampleRate: Double) async throws(EngineFailure) {
        try await core.beginUtterance(sampleRate: sampleRate)
    }

    public func beginObservedUtterance(sampleRate: Double) async throws(EngineFailure) -> FirstRenderObservation {
        let observation = FirstRenderObservation()
        try core.beginUtteranceNow(sampleRate: sampleRate, observation: observation)
        return observation
    }

    public func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        try await core.enqueue(samples, sampleRate: sampleRate)
    }

    public func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        try await core.finishUtterance()
    }

    @discardableResult
    public func flush() async -> Double {
        await core.flush()
    }

    public func stop() async {
        await core.stop()
    }
}
