import VikyEngineCore

package protocol ProgressiveUploadEncoder: Sendable {
    func append(_ samples: [Float])
    func cancel()
}

package protocol ProgressiveUploadEncoding: STTEngine {
    func beginProgressiveEncoding(sampleRate: Double) -> (any ProgressiveUploadEncoder)?
    func transcribe(
        _ audio: STTAudioSource, progressiveEncoder: (any ProgressiveUploadEncoder)?
    ) -> AsyncThrowingStream<STTResult, Error>
}
