import Foundation
import VikyEngineAppleFluidSTT
import VikyEngineCore
import VikyRustCore
import VikyRustRecognition

struct ConsumerFailure: Error {
    let message: String
}

func expect(_ condition: Bool, _ message: String) throws {
    guard condition else { throw ConsumerFailure(message: message) }
}

let speech = (0..<16_000).map { Float(sin(Double($0) * 0.1)) * 0.5 }
let expectedWords = [
    WordTiming(word: "note", start: 0.125, end: 0.375),
    WordTiming(word: "this", start: 0.5, end: 0.75),
]

let absentModels = URL(filePath: "/nonexistent/viky-parakeet")
let installed = await RustLocalSTTEngine(recognizer: .parakeet(modelsDirectory: absentModels)).isAvailable()
try expect(!installed, "Parakeet reported an installed model at \(absentModels.path)")

let scripted = NativeRecognizer(family: .parakeet, languages: .parakeet) { samples, sampleRate, _, _ in
    try expect(sampleRate == 16_000, "the decoder received \(sampleRate) Hz")
    try expect(Array(samples.prefix(speech.count)) == speech, "the decoder received different audio")
    return NativeDecodeResult(
        text: "note this", language: "en", confidence: 0.9,
        words: expectedWords.map { NativeWord(text: $0.word, startSeconds: $0.start, endSeconds: $0.end) })
}
let recognizer = RustLocalSTTEngine(recognizer: scripted)
let microphone = try LeasedAudioInput(
    arbiter: InputArbiter(), source: SyntheticMicrophone(samples: speech).makeSource(),
    capacitySamples: speech.count)
let session = try RustSession(modules: EngineModules(audio: microphone, stt: recognizer))
let events = await session.events()
await session.send(.startTurn(origin: .human))
await session.send(.stopTurn)

var transcript: STTResult?
for await event in events {
    switch event {
    case .turnCompleted(_, let completed, _): transcript = completed
    case .turnFailed(_, let failure, _): throw failure
    case .sessionState(.idle): await session.shutdown()
    default: continue
    }
}
try expect(transcript?.text == "note this", "the turn completed with \(String(describing: transcript))")
try expect(transcript?.words == expectedWords, "the turn lost word times: \(String(describing: transcript?.words))")
print("transcript=\"note this\" words=\(expectedWords.map { "\($0.word)@\($0.start)-\($0.end)" })")
