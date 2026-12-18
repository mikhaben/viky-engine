import VikyEngineAppleSystemTTS
import VikyEngineCore
import VikyRustCore

let speech = try RustSpeechSession(output: NullAudioOutput())
let ticket = try await speech.speak(
    TTSRequest(id: TTSRequestID(rawValue: "consumer"), text: "ready"), using: .engine(NullTTS()))
let outcome = await ticket.ended()
await speech.shutdown()
precondition(outcome.reason == .finished, "speech ended with \(outcome.reason)")
let system: SpeechAdapter = .engine(AVSpeechTTSEngine())
print("speech=\(outcome.reason) system=\(system)")
