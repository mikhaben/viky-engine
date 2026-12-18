import VikyEngineAppleSTT
import VikyEngineCore
import VikyRustRecognition

extension RustLocalSTTEngine {
    public init(
        model: NativeRecognition.Model, hints: STTHintStore = STTHintStore(), streaming: Bool = false,
        warmup: Bool = true, speechDetector: RecognitionSpeechDetector? = nil
    ) {
        self.init(
            recognizer: NativeRecognition(model: model).recognizer, hints: hints, streaming: streaming,
            warmup: warmup, speechDetector: speechDetector)
    }

    public init(
        model: NativeRecognition.Model, hints: STTHintStore = STTHintStore(), streaming: Bool = false,
        speechDetector: RecognitionSpeechDetector? = nil, decode: @escaping RecognitionDecode
    ) {
        let native = NativeRecognition(model: model).recognizer
        self.init(
            recognizer: NativeRecognizer(family: native.family, languages: native.languages, decode: decode),
            hints: hints, streaming: streaming, warmup: false, speechDetector: speechDetector)
    }
}
