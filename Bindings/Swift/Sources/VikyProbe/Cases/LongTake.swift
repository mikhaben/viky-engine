import Darwin
import VikyEngineCore
import VikyRust

private let sampleRate = 16_000
private let takeSeconds = 7_200
private let longSamples = sampleRate * takeSeconds
private let callbackSamples = 4_096
private let inputQueueSamples = 56_000
private let inputSharedSamples = inputQueueSamples * 4
private let callbacksPerBurst = inputQueueSamples / callbackSamples
private let shortSamples = inputQueueSamples + callbackSamples
private let jobLimit = (longSamples + inputQueueSamples) * 2
private let sessionLimit = jobLimit * 2

@Sendable func runLongTake() async throws {
    let start = ContinuousClock.now
    print(
        "scenario=long-take rate_hz=\(sampleRate) channels=1 format=float32 seconds=\(takeSeconds) "
            + "samples=\(longSamples) callback_samples=\(callbackSamples) tail_samples=2048,2048 "
            + "burst_callbacks=\(callbacksPerBurst) burst_samples=\(callbacksPerBurst * callbackSamples) "
            + "short_samples=\(shortSamples) job_limit_samples=\(jobLimit) shared_limit_samples=\(sessionLimit)")
    try await checkLeasedInput()

    for streaming in [false, true] {
        let budget = SampleBudget(limit: sessionLimit)
        let phase = streaming ? "waiting-stream" : "batch"
        let peak = try await checkTakePair(streaming: streaming, budget: budget)
        try await waitForUsage(0, "session release", used: { budget.used })
        print(
            "scenario=long-take phase=\(phase) peak_charged_samples=\(peak) released_samples=\(budget.used) "
                + "probe_process_peak_rss_bytes=\(try peakRSS()) elapsed=\(start.duration(to: .now))")
    }
}

private func checkLeasedInput() async throws {
    let budget = try AudioSampleBudget(limitSamples: inputSharedSamples)
    let arbiter = try InputArbiter()
    let microphones = ["long-take-a", "long-take-b"].map { SyntheticMicrophone(deviceUID: $0) }
    let inputs = try microphones.map {
        try LeasedAudioInput(
            arbiter: arbiter, source: $0.makeSource(), capacitySamples: inputQueueSamples, within: budget)
    }
    do {
        let first = try await inputs[0].start()
        let second = try await inputs[1].start()
        let opened = budget.usedSamples
        try expect(opened == 2 * inputQueueSamples, "two native queues held \(opened) samples")
        for microphone in microphones {
            for _ in 0..<callbacksPerBurst { microphone.send(callbackSamples) }
        }
        let burst = opened + 2 * callbacksPerBurst * callbackSamples
        try await waitForUsage(burst, "leased input burst", used: { budget.usedSamples })
        let tail = inputQueueSamples % callbackSamples
        for microphone in microphones { microphone.send(tail) }
        try await waitForUsage(inputSharedSamples, "two full leased input handoffs", used: { budget.usedSamples })
        let peak = budget.usedSamples

        for input in inputs { await input.stop() }
        for audio in [first, second] {
            let actual = await ranges(in: audio)
            let expected = (0...callbacksPerBurst).map { callback in
                Int64(callback * callbackSamples)..<Int64(min((callback + 1) * callbackSamples, inputQueueSamples))
            }
            try expect(actual == expected, "a leased input did not deliver all \(inputQueueSamples) samples in order")
        }
        for input in inputs {
            try expect(input.captureOutcome == CaptureOutcome(), "a leased input reported \(input.captureOutcome)")
        }
        try expect(budget.usedSamples == 0, "leased inputs kept \(budget.usedSamples) samples after drain")
        print(
            "scenario=long-take phase=leased-input queue_samples=\(inputQueueSamples) "
                + "open_reserved_samples=\(opened) burst_charged_samples=\(burst) peak_charged_samples=\(peak) "
                + "released_samples=\(budget.usedSamples)")
    } catch {
        for input in inputs { await input.cancel() }
        throw error
    }
}

private func checkTakePair(streaming: Bool, budget: SampleBudget) async throws -> Int {
    var long = try await LongTake(streaming: streaming, count: longSamples, offset: 0, within: budget)
    var short = try await LongTake(streaming: streaming, count: shortSamples, offset: longSamples, within: budget)
    let copies = streaming ? 2 : 1
    do {
        try expect(budget.used == 0, "two new sessions reserved \(budget.used) samples before input")
        try await long.begin()
        try await long.admit(0..<longSamples, copies: copies, within: budget)
        await long.session.send(.stopTurn)
        if !streaming { try await long.complete() }

        try await short.begin()
        try await short.admit(0..<inputQueueSamples, copies: copies, within: budget)
        try await short.admit(inputQueueSamples..<shortSamples, copies: copies, within: budget)
        let peak = budget.used
        let expected = copies * (longSamples + shortSamples)
        try expect(peak == expected, "two jobs held \(peak) samples, expected \(expected), limit \(budget.limit)")
        await short.session.send(.stopTurn)
        if streaming { try await long.complete() }
        let heldWithLongRetained = longSamples + copies * shortSamples
        try await waitForUsage(heldWithLongRetained, "long retained while short STT waits", used: { budget.used })
        let retainedCount = await long.session.takeAudio(for: 1)?.count
        try expect(retainedCount == longSamples, "the short take displaced long retention")
        try await short.complete()
        try await waitForUsage(longSamples + shortSamples, "both retained after STT", used: { budget.used })
        try await long.close()
        try await short.close()
        print(
            "scenario=long-take copies=\(copies) extra_short_callback_samples=\(callbackSamples) "
                + "held_with_long_retained_samples=\(heldWithLongRetained) "
                + "retained_verified_samples=\(longSamples + shortSamples) "
                + "stt_verified_samples=\(longSamples + shortSamples) terminal_count=2")
        return peak
    } catch {
        await long.session.shutdown()
        await short.session.shutdown()
        throw error
    }
}

private struct LongTake {
    let session: RustSession
    private let stt: LongTakeSTT
    private let count: Int
    private let offset: Int
    private var events: AsyncStream<EngineEvent>.Iterator

    init(streaming: Bool, count: Int, offset: Int, within budget: SampleBudget) async throws {
        self.count = count
        self.offset = offset
        stt = LongTakeSTT(streaming: streaming, count: count, offset: offset)
        var policy = SessionPolicy()
        policy.retainTakeAudio = true
        policy.maxTakeSeconds = Double(takeSeconds)
        policy.sttTimeoutSeconds = 0
        session = try RustSession(
            modules: EngineModules(audio: NullAudioInput(), stt: stt), policy: policy,
            budget: SessionBudget(samples: budget.within(limit: jobLimit)))
        events = await session.events().makeAsyncIterator()
    }

    mutating func begin() async throws {
        await session.send(.startTurn(origin: .human, transcribe: true))
        while let event = await events.next() {
            if event == .turnStarted(turn: 1, origin: .human) { return }
            try checkNonterminal(event)
        }
        throw ProbeFailure(description: "event stream closed before turn start")
    }

    func admit(_ span: Range<Int>, copies: Int, within budget: SampleBudget) async throws {
        let startingUsage = budget.used
        var next = span.lowerBound
        while next < span.upperBound {
            for _ in 0..<callbacksPerBurst where next < span.upperBound {
                let remaining = span.upperBound - next
                let frames =
                    count == longSamples && remaining == callbackSamples
                    ? callbackSamples / 2 : min(callbackSamples, remaining)
                await session.pushAudio((offset + next..<offset + next + frames).map(fixtureSample))
                next += frames
            }
            let admitted = startingUsage + (next - span.lowerBound) * copies
            try await waitForUsage(admitted, "take of \(count) at frame \(next)", used: { budget.used })
        }
    }

    mutating func complete() async throws {
        stt.allowReading()
        while let event = await events.next() {
            if case .turnCompleted(let turn, let result, _) = event {
                try expect(turn == 1 && result == LongTakeSTT.final, "scripted STT did not complete turn 1")
                guard let retained = await session.takeAudio(for: turn) else {
                    throw ProbeFailure(description: "turn 1 finished without retained audio")
                }
                try expect(retained.count == count, "retention got \(retained.count) samples, expected \(count)")
                try checkPositions(retained, offset: offset, source: "retained audio")
                return
            }
            try checkNonterminal(event)
        }
        throw ProbeFailure(description: "event stream closed before successful completion")
    }

    mutating func close() async throws {
        await session.shutdown()
        while let event = await events.next() { try checkNonterminal(event) }
    }

    private func checkNonterminal(_ event: EngineEvent) throws {
        switch event {
        case .turnFailed(_, let failure, _), .engineError(let failure):
            throw ProbeFailure(description: "take of \(count) failed with \(failure.code): \(failure.message)")
        case .turnCompleted, .turnCancelled, .capabilityMissing:
            throw ProbeFailure(description: "unexpected \(describe(event) ?? "event") for take of \(count) samples")
        default: break
        }
    }
}

private final class LongTakeSTT: STTEngine {
    static let final = STTResult(text: "synthetic take verified", state: .final)
    let id = ModuleID(rawValue: "long-take-fixture")
    let capabilities: STTCapabilities
    private let gate = AsyncStream<Void>.makeStream()
    private let count: Int
    private let offset: Int

    init(streaming: Bool, count: Int, offset: Int) {
        capabilities = STTCapabilities(streaming: streaming, wantsSampleRate: Double(sampleRate))
        self.count = count
        self.offset = offset
    }

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func allowReading() { gate.continuation.finish() }

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let (results, output) = AsyncThrowingStream<STTResult, Error>.makeStream()
        let task = Task {
            do {
                var reader = gate.stream.makeAsyncIterator()
                _ = await reader.next()
                try Task.checkCancellation()
                let received = try await verify(audio)
                try expect(received == count, "STT got \(received) samples, expected \(count)")
                output.yield(Self.final)
                output.finish()
            } catch let failure as ProbeFailure {
                output.finish(
                    throwing: EngineFailure(
                        module: .stt, kind: .recoverable, code: "long-take-fixture", message: failure.description))
            } catch {
                output.finish(throwing: error)
            }
        }
        output.onTermination = { _ in task.cancel() }
        return results
    }

    private func verify(_ audio: STTAudioSource) async throws -> Int {
        switch audio {
        case .samples(let samples, let rate) where !capabilities.streaming && rate == Double(sampleRate):
            try expect(samples.count == count, "batch STT got \(samples.count) samples, expected \(count)")
            try checkPositions(samples, offset: offset, source: "batch STT")
            return samples.count
        case .stream(let chunks, let rate) where capabilities.streaming && rate == Double(sampleRate):
            var received = 0
            for await chunk in chunks {
                try Task.checkCancellation()
                try expect(received + chunk.count <= count, "streaming STT exceeded \(count) samples")
                try checkPositions(chunk, offset: offset + received, source: "streaming STT")
                received += chunk.count
            }
            return received
        default:
            throw ProbeFailure(description: "STT got an unexpected audio source or sample rate")
        }
    }
}

private func fixtureSample(_ index: Int) -> Float {
    Float(bitPattern: 0x3800_0000 + UInt32(index))
}

private func checkPositions(_ samples: [Float], offset: Int, source: String) throws {
    for (index, sample) in samples.enumerated() {
        if sample.bitPattern != fixtureSample(offset + index).bitPattern {
            throw ProbeFailure(description: "\(source) differs at sample \(index) of fixture offset \(offset)")
        }
    }
}

private func waitForUsage(_ expected: Int, _ stage: String, used: () -> Int) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    var actual = used()
    while actual != expected && ContinuousClock.now < deadline {
        try Task.checkCancellation()
        await Task.yield()
        actual = used()
    }
    try expect(actual == expected, "\(stage) charged \(actual) samples, expected \(expected)")
}

private func peakRSS() throws -> Int {
    var usage = rusage()
    try expect(getrusage(RUSAGE_SELF, &usage) == 0, "getrusage could not measure probe peak RSS")
    return usage.ru_maxrss
}
