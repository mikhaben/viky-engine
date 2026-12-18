import VikyEngineAppleAudio
import VikyEngineCore

typealias RenderObservation = @Sendable () async -> Bool
typealias OpenUtterance = @Sendable (_ sampleRate: Double) async throws(EngineFailure) -> RenderObservation?

func observedOpening(of output: any AudioOutput) -> OpenUtterance {
    { (sampleRate: Double) async throws(EngineFailure) -> RenderObservation? in
        guard let observable = output as? AppleAudioOutput else {
            try await output.beginUtterance(sampleRate: sampleRate)
            return nil
        }
        let observation = try await observable.beginObservedUtterance(sampleRate: sampleRate)
        return { await observation.firstFrame() != nil }
    }
}
