import Foundation
import Synchronization
import VikyEngineAppleSTTSupport
import VikyEngineCore
import VikyRust

private let rate = 16_000
private let callbackSamples = 1_600
private let callbacks = 3_000
private let queueSamples = 56_000

@Sendable func runPerfDictation() async throws {
    let callback = PerfRow("dictation", "leased-input", per: "callback", units: Double(callbacks))
    try await callback.measure { try await drainLeasedInput() }
    for streaming in [false, true] {
        let step = streaming ? "full-route-streaming" : "full-route-batch"
        try await PerfRow("dictation", step, per: "callback", units: Double(callbacks)).measure {
            _ = try await dictate(callbacks: callbacks, streaming: streaming)
        }
    }
    let turn = PerfRow("dictation", "empty-turn", per: "turn", units: 200)
    try await turn.measure { for _ in 0..<200 { _ = try await dictate(callbacks: 5, streaming: false) } }

    let events = try await dictate(callbacks: callbacks, streaming: false)
    PerfRow("dictation", "events", per: "second", units: 1).report([
        ("level_events", rounded(Double(events) / (Double(callbacks * callbackSamples) / Double(rate))))
    ])
    for minutes in [1, 10, 60] { try await measureTakeCopies(minutes: minutes) }
    try await countWarmups()
}

private func countWarmups() async throws {
    let warmups = Mutex(0)
    let starts = 10
    let engine = RustLocalSTTEngine(
        recognizer: NativeRecognizer(
            family: .parakeet, languages: .any,
            prepare: { warmup in if warmup { warmups.withLock { $0 += 1 } } },
            decode: { _, _, _, _ in NativeDecodeResult(text: "done", confidence: 1) }))
    for _ in 0..<starts { try await engine.prepare() }
    PerfRow("dictation", "warmup-decodes", per: "record-start", units: Double(starts)).report([
        ("warmups", rounded(Double(warmups.withLock { $0 }) / Double(starts)))
    ])
}

private func drainLeasedInput() async throws {
    let microphone = SyntheticMicrophone(deviceUID: "perf")
    let input = try LeasedAudioInput(
        arbiter: InputArbiter(), source: microphone.makeSource(), capacitySamples: queueSamples)
    var audio = try await input.start().makeAsyncIterator()
    for _ in 0..<callbacks {
        microphone.send(callbackSamples)
        let chunk = await audio.next()
        try expect(chunk?.samples.count == callbackSamples, "the leased input lost a callback")
    }
    await input.stop()
}

private func dictate(callbacks: Int, streaming: Bool) async throws -> Int {
    let microphone = SyntheticMicrophone(deviceUID: "perf")
    let input = try LeasedAudioInput(
        arbiter: InputArbiter(), source: microphone.makeSource(), capacitySamples: queueSamples)
    var policy = SessionPolicy()
    policy.levelEventInterval = 0
    policy.retainTakeAudio = true
    policy.maxTakeSeconds = 0
    policy.sttTimeoutSeconds = 0
    let session = try RustSession(
        modules: EngineModules(audio: input, stt: SwallowingSTT(streaming: streaming)), policy: policy,
        budget: SessionBudget(samples: SampleBudget(limit: .max / 4)))
    var events = await session.events().makeAsyncIterator()
    await session.send(.startTurn(origin: .human))
    var levels = 0
    for _ in 0..<callbacks {
        microphone.send(callbackSamples)
        waiting: while let event = await events.next() {
            if case .audioLevel = event {
                levels += 1
                break waiting
            }
        }
    }
    await session.send(.stopTurn)
    while let event = await events.next() {
        if case .turnCompleted(let turn, _, _) = event {
            let kept = await session.takeAudio(for: turn)?.count
            try expect(kept == callbacks * callbackSamples, "the take kept \(kept ?? 0) samples")
            break
        }
        if case .turnFailed(_, let failure, _) = event { throw failure }
    }
    await session.shutdown()
    return levels
}

private func measureTakeCopies(minutes: Int) async throws {
    let samples = [Float](repeating: 0.25, count: minutes * 60 * rate)
    let engine = RustLocalSTTEngine(
        recognizer: NativeRecognizer(family: .parakeet, languages: .any) { _, _, _, _ in
            NativeDecodeResult(text: "one two three", confidence: 0.9)
        })
    let tally = try await AllocationTally.during {
        for try await _ in engine.transcribe(.samples(samples, sampleRate: Double(rate))) {}
    }
    let takeBytes = samples.count * MemoryLayout<Float>.stride
    PerfRow("dictation", "batch-take-\(minutes)min", per: "take", units: 1).report([
        ("take_bytes", "\(takeBytes)"), ("allocated_bytes", "\(tally.bytes)"),
        ("take_copies", rounded(Double(tally.bytes) / Double(takeBytes))),
    ])
}

struct SwallowingSTT: STTEngine {
    let id = ModuleID(rawValue: "perf-swallow")
    let capabilities: STTCapabilities

    init(streaming: Bool) {
        capabilities = STTCapabilities(streaming: streaming, wantsSampleRate: Double(rate))
    }

    func isAvailable() async -> Bool { true }

    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, any Error> {
        AsyncThrowingStream { output in
            let task = Task {
                if case .stream(let chunks, _) = audio { for await _ in chunks {} }
                output.yield(STTResult(text: "done", state: .final))
                output.finish()
            }
            output.onTermination = { _ in task.cancel() }
        }
    }
}
