import Foundation
import VikyEngineCore
import VikyRust

let models = URL(filePath: "/nonexistent/viky-models")
let engines: [RustLocalSTTEngine] = [
    RustLocalSTTEngine(model: .parakeet(modelsDirectory: models), streaming: true),
    RustLocalSTTEngine(model: .whisperKit(modelFolder: models, tokenizerFolder: nil)),
    RustLocalSTTEngine(model: .cohere(modelDirectory: models)),
    RustLocalSTTEngine(model: .cohereNano(modelDirectory: models)),
]
for engine in engines {
    let isInstalled = await engine.isAvailable()
    precondition(!isInstalled, "\(engine.id.rawValue) reported an absent model as installed")
}
let voices: [SpeechAdapter] = [
    .engine(NullTTS()),
    .native(.kokoro(modelsDirectory: models)),
    .cloud(CloudSpeech(provider: .openAI, apiKey: "")),
]
_ = try RustSession(modules: EngineModules(tts: NullTTS(), audioOutput: NullAudioOutput()))
_ = try RustSpeechSession(output: NullAudioOutput())
_ = RustCloudSTTEngine(route: .xai, apiKey: "")
_ = RustRealtimeSTTEngine(apiKey: "")
print("engines=\(engines.map(\.id.rawValue)) adapters=\(voices.count)")
