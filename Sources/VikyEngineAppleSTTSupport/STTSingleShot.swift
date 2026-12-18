import Foundation
import VikyEngineCore

package enum STTSingleShot {
    /// Reports a provider's required sample rate with the same wording across batch adapters.
    /// `lead` is the provider-specific clause before the numeric rate; `format` preserves the one
    /// provider that names raw PCM rather than generic audio.
    package static func checkSampleRate(
        _ sampleRate: Double,
        required: Double,
        engine: String,
        lead: String,
        format: String = "audio"
    ) throws(EngineFailure) {
        guard sampleRate == required else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "stt-sample-rate-mismatch",
                message: "\(engine) \(lead) \(Int(required)) Hz \(format); this take is at "
                    + "\(Int(sampleRate)) Hz. Resample before transcribing "
                    + "(capabilities.wantsSampleRate says which rate to hand over).")
        }
    }

    /// Builds the one-result stream shared by every batch adapter.
    package static func stream(
        _ run: @escaping @Sendable () async throws -> STTResult
    ) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(try await run())
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    package static func missingKey(provider: String, adapter: String) -> EngineFailure {
        EngineFailure(
            module: .stt, kind: .recoverable, code: "missing-api-key",
            message: "no API key for \(provider); supply one when constructing \(adapter)")
    }

    package static func batchSamples(
        from audio: STTAudioSource,
        engine: String
    ) throws(EngineFailure) -> (samples: [Float], sampleRate: Double) {
        guard case .samples(let samples, let sampleRate) = audio else {
            throw EngineFailure(
                module: .stt,
                kind: .recoverable,
                code: "stt-batch-only",
                message:
                    "\(engine) transcribes a complete take (capabilities.streaming == false); pass STTAudioSource.samples"
            )
        }
        return (samples, sampleRate)
    }
}
