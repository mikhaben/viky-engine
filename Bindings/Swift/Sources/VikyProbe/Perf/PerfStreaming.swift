import Foundation
import Synchronization
import VikyEngineAppleSTTSupport
import VikyEngineCore
import VikyRust

private let rate = 16_000
private let chunkSamples = 1_600
private let wordsPerSecond = 2.5
private let encoderWindowSamples = 240_000
private let encoderChunkSamples = 239_360
private let encoderStrideSamples = 207_360

enum SpeechShape: String, CaseIterable {
    case sentences
    case unpunctuated
    case silence
}

func encoderPasses(for samples: Int) -> Int {
    guard samples > encoderWindowSamples else { return 1 }
    let remaining = samples - encoderChunkSamples
    return 1 + (remaining + encoderStrideSamples - 1) / encoderStrideSamples
}

@Sendable func runPerfStreaming() async throws {
    for shape in SpeechShape.allCases {
        for seconds in [5, 15, 30, 60, 120] {
            let load = try await decodeLoad(of: shape, seconds: seconds)
            PerfRow("streaming", "\(shape.rawValue)-\(seconds)s", per: "take", units: 1).report([
                ("decodes", "\(load.decodes)"), ("encoder_passes", "\(load.passes)"),
                ("batch_passes", "\(encoderPasses(for: (seconds + 1) * rate))"),
                ("decoded_seconds_per_audio_second", rounded(load.decodedSeconds / Double(seconds))),
                ("decodes_after_stop", "\(load.afterStop)"),
            ])
        }
    }
    try await measureStop()
}

private struct DecodeLoad {
    var decodes = 0
    var passes = 0
    var decodedSeconds = 0.0
    var afterStop = 0
}

private final class ScriptedSpeech: Sendable {
    let shape: SpeechShape
    let decodeTime: Duration
    private let state = Mutex((load: DecodeLoad(), stopped: false))

    init(shape: SpeechShape, decodeTime: Duration = .zero) {
        self.shape = shape
        self.decodeTime = decodeTime
    }

    var load: DecodeLoad { state.withLock { $0.load } }

    func stop() { state.withLock { $0.stopped = true } }

    func recognizer() -> NativeRecognizer {
        NativeRecognizer(family: .parakeet, languages: .any) { samples, _, _, _ in
            let passes = encoderPasses(for: samples.count)
            self.state.withLock { state in
                state.load.decodes += 1
                state.load.passes += passes
                state.load.decodedSeconds += Double(samples.count) / Double(rate)
                if state.stopped { state.load.afterStop += 1 }
            }
            if self.decodeTime > .zero { try await Task.sleep(for: self.decodeTime * passes) }
            return self.words(in: samples)
        }
    }

    private func words(in samples: [Float]) -> NativeDecodeResult {
        guard shape != .silence else { return NativeDecodeResult(text: "", confidence: 0) }
        let spacing = Double(rate) / wordsPerSecond
        let spoken = max(0, samples.count - rate)
        guard let first = samples.first, spoken > 0 else { return NativeDecodeResult(text: "", confidence: 0) }
        let origin = Int((Double(first) * Double(1 << 22)).rounded())
        let from = Int((Double(origin) / spacing).rounded(.up))
        let to = Int(Double(origin + spoken) / spacing)
        let words = (from..<max(from, to)).map { index in
            let start = (Double(index) * spacing - Double(origin)) / Double(rate)
            let ends = shape == .sentences && index % 8 == 7
            return NativeWord(
                text: "word\(index)\(ends ? "." : "")", startSeconds: start, endSeconds: start + 0.3,
                confidence: 0.95)
        }
        return NativeDecodeResult(text: words.map(\.text).joined(separator: " "), confidence: 0.95, words: words)
    }
}

private func positionedChunk(at start: Int) -> [Float] {
    (start..<start + chunkSamples).map { Float(Double($0) / Double(1 << 22)) }
}

private func decodeLoad(of shape: SpeechShape, seconds: Int) async throws -> DecodeLoad {
    let speech = ScriptedSpeech(shape: shape)
    let engine = RustLocalSTTEngine(recognizer: speech.recognizer(), streaming: true)
    let total = seconds * rate
    let position = Mutex(0)
    let audio = AsyncStream<[Float]>(unfolding: {
        let start = position.withLock { next in
            defer { next += chunkSamples }
            return next
        }
        guard start < total else {
            speech.stop()
            return nil
        }
        return shape == .silence ? [Float](repeating: 0, count: chunkSamples) : positionedChunk(at: start)
    })
    for try await _ in engine.transcribe(.stream(audio, sampleRate: Double(rate))) {}
    return speech.load
}

private func measureStop() async throws {
    let decodeTime = Duration.milliseconds(80)
    let takeChunks = 95
    var waits: [Double] = []
    var decodes: [Int] = []
    for offset in 0..<8 {
        let speech = ScriptedSpeech(shape: .sentences, decodeTime: decodeTime)
        let engine = RustLocalSTTEngine(recognizer: speech.recognizer(), streaming: true)
        let (audio, input) = AsyncStream<[Float]>.makeStream()
        let result = Task {
            for try await _ in engine.transcribe(.stream(audio, sampleRate: Double(rate))) {}
        }
        for index in 0..<takeChunks + offset {
            input.yield(positionedChunk(at: index * chunkSamples))
            try await Task.sleep(for: .milliseconds(index < takeChunks - 20 ? 12 : 100))
        }
        speech.stop()
        input.finish()
        let stopped = ContinuousClock.now
        try await result.value
        waits.append((ContinuousClock.now - stopped) / .milliseconds(1))
        decodes.append(speech.load.afterStop)
    }
    let sorted = waits.sorted()
    PerfRow("streaming", "stop-to-final", per: "take", units: 1).report([
        ("decode_ms_per_pass", "80"), ("wall_ms", "\(sorted.map(rounded).joined(separator: ","))"),
        ("decodes_started_after_stop", "\(decodes.map(String.init).joined(separator: ","))"),
    ])
}
