import Foundation
import VikyEngineCore
import VikyRust

private let chunks = 1_000

@Sendable func runPerfSpeech() async throws {
    try await PerfRow("speech", "streamed-chunks", per: "chunk", units: Double(chunks)).measure {
        _ = try await speak(chunks: chunks)
    }
    try await PerfRow("speech", "short-utterance", per: "utterance", units: 200).measure {
        for _ in 0..<200 { _ = try await speak(chunks: 1) }
    }
    var waits: [Double] = []
    for _ in 0..<50 {
        let session = try RustSpeechSession(output: NullAudioOutput())
        let ticket = try await session.speak(
            TTSRequest(id: "perf", text: "perf"), using: .engine(ChunkVoice(chunks: 1, isHeld: true)))
        try await ticket.opened()
        let cancelled = ContinuousClock.now
        await session.cancel("perf")
        _ = await ticket.ended()
        waits.append((ContinuousClock.now - cancelled) / .microseconds(1))
        await session.shutdown()
    }
    let sorted = waits.sorted()
    PerfRow("speech", "cancel-to-ended", per: "utterance", units: 1).report([
        ("wall_us", "\(rounded(sorted[25]))[\(rounded(sorted[0]))...\(rounded(sorted[49]))]"), ("runs", "50"),
    ])
}

private func speak(chunks: Int) async throws -> Double {
    let session = try RustSpeechSession(output: NullAudioOutput())
    let ticket = try await session.speak(
        TTSRequest(id: "perf", text: "perf"), using: .engine(ChunkVoice(chunks: chunks, isHeld: false)))
    let outcome = await ticket.ended()
    try expect(outcome.reason == .finished, "the utterance ended \(outcome.reason)")
    await session.shutdown()
    return outcome.playedSeconds
}

private struct ChunkVoice: TTSEngine {
    let chunks: Int
    let isHeld: Bool
    let id = ModuleID(rawValue: "perf-voice")
    let capabilities = TTSCapabilities(voices: [], streamingAudioOut: true, outputSampleRate: 24_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func cancel(_ id: TTSRequestID) async {}

    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, any Error> {
        AsyncThrowingStream { output in
            let samples = [Float](repeating: 0.25, count: 2_400)
            for _ in 0..<chunks { output.yield(TTSChunk(samples: samples, sampleRate: 24_000)) }
            if !isHeld { output.finish() }
        }
    }
}
