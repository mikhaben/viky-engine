import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineCore

extension NativeRecognizer {
    public static func whisperKit(modelFolder: URL, tokenizerFolder: URL?) -> NativeRecognizer {
        let decode: Decode = { samples, sampleRate, language, prompt in
            try checkSampleRate(sampleRate, engine: "WhisperKit")
            return try await WhisperKitModelCache.shared.decodeNatively(
                modelFolder: modelFolder, tokenizerFolder: tokenizerFolder, samples: samples,
                language: language, prompt: prompt)
        }
        return NativeRecognizer(
            family: .whisperKit, languages: .any,
            isAvailable: { WhisperKitModelCache.isInstalled(in: modelFolder) },
            prepare: { warmup async throws(EngineFailure) in
                try await WhisperKitModelCache.shared.load(
                    modelFolder: modelFolder, tokenizerFolder: tokenizerFolder)
                guard warmup else { return }
                _ = try await decodeWarmupClip(named: "WhisperKit", in: modelFolder) {
                    try await decode($0, SampleClock.sampleRate, nil, nil)
                }
            },
            decode: decode)
    }
}
