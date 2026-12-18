import Testing
import VikyEngineApple

struct UmbrellaImportTests {
    @Test func oneImportExposesEveryAppleProduct() {
        _ = STTHintStore()
        _ = AVSpeechTTSEngine()
        #expect(APIKeyVerdict.valid == .valid)
    }
}
