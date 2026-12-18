import VikyEngineAppleSTT

_ = CohereModelCache.self
_ = CohereSTTEngine.self
_ = ElevenLabsSTTEngine.self
_ = OpenAICompatibleSTTEngine.self
_ = OpenAIRealtimeSTTEngine.self
_ = ParakeetModelCache.self
_ = ParakeetSTTEngine.self
_ = STTHints.self
_ = STTHintStore.self
_ = STTLanguageSupport.self
_ = STTWireDescriptor.self
_ = WhisperKitModelCache.self
_ = WhisperKitSTTEngine.self
_ = XAISTTEngine.self

let hints = STTHintStore(STTHints(language: "en", terms: ["Viky"]))
_ = hints.hints
