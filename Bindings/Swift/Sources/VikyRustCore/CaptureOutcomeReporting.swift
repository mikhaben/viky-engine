import VikyEngineCore

protocol CaptureOutcomeReporting: AudioInput {
    var captureFailure: EngineFailure? { get }
}
