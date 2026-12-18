import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleCloudSTT
@testable import VikyEngineAppleSTTSupport

/// The long-take path: where a take is cut, how its parts run, and what a failed part leaves
/// behind. Everything runs at a 1 kHz sample rate so a many-minute take stays a small array, and
/// the transcription call is a closure — nothing here reaches the network.
struct STTSegmentationTests {

    // MARK: - Splitter

    @Test func aTakeWithinTheLimitIsOnePart() {
        let rate = 1_000.0
        #expect(
            STTSegmentation.plan(samples: noise(seconds: 600, rate: rate), sampleRate: rate, segmentSeconds: 600)
                == [0..<600_000])
        #expect(
            STTSegmentation.plan(samples: noise(seconds: 5, rate: rate), sampleRate: rate, segmentSeconds: 600)
                == [0..<5_000])
    }

    @Test func theCutLandsInThePauseBeforeTheLimit() throws {
        let rate = 1_000.0
        var samples = noise(seconds: 700, rate: rate)
        let gap = 585_000..<585_400
        for index in gap { samples[index] = 0 }

        let ranges = STTSegmentation.plan(samples: samples, sampleRate: rate, segmentSeconds: 600)
        #expect(ranges.count == 2)
        let cut = try #require(ranges.first?.upperBound)
        #expect(gap.contains(cut))
        #expect(ranges.last == cut..<700_000)
    }

    @Test func aTakeWithNoPauseStillCoversEverySampleWithinTheLimit() {
        let rate = 1_000.0
        let samples = noise(seconds: 1_900, rate: rate)
        let ranges = STTSegmentation.plan(samples: samples, sampleRate: rate, segmentSeconds: 600)

        #expect(ranges.count == 4)
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == samples.count)
        for (left, right) in zip(ranges, ranges.dropFirst()) {
            #expect(left.upperBound == right.lowerBound)
        }
        #expect(ranges.allSatisfy { $0.isEmpty == false && $0.count <= 600_000 })
    }

    @Test(arguments: [0, Double.nan, Double.infinity, 0.5, -600])
    func anInadmissibleLimitDoesNotSplit(segmentSeconds: Double) {
        let samples = noise(seconds: 10, rate: 1_000)
        #expect(
            STTSegmentation.plan(samples: samples, sampleRate: 1_000, segmentSeconds: segmentSeconds)
                == [0..<10_000])
    }

    @Test func anInadmissibleRateDoesNotSplit() {
        let samples = noise(seconds: 10, rate: 1_000)
        for rate in [0, -1, Double.nan, Double.infinity] {
            #expect(STTSegmentation.plan(samples: samples, sampleRate: rate, segmentSeconds: 1) == [0..<10_000])
        }
    }

    @Test func anEmptyTakeIsOneEmptyPart() {
        #expect(STTSegmentation.plan(samples: [], sampleRate: 16_000, segmentSeconds: 600) == [0..<0])
    }

    /// The admitted domain (`segmentSeconds >= 1`) keeps a part longer than the 300 ms quiet
    /// stretch, so the short case is a search window shorter than it: at 1 Hz a 1 s part is one
    /// sample, its window is empty, and every cut falls at the limit.
    @Test func aSearchWindowShorterThanTheQuietStretchCutsAtTheLimit() {
        let samples = [Float](repeating: 0.5, count: 4)
        #expect(
            STTSegmentation.plan(samples: samples, sampleRate: 1, segmentSeconds: 1)
                == [0..<1, 1..<2, 2..<3, 3..<4])
    }

    /// Scoring rounds down to degenerate sizes at very low rates (at 2 Hz the quiet stretch and
    /// the hop are both 1 sample); the cuts must still be valid.
    @Test func degenerateScoringSizesStillCutValidParts() {
        let samples = [Float](repeating: 0.5, count: 7)
        let ranges = STTSegmentation.plan(samples: samples, sampleRate: 2, segmentSeconds: 1)
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == 7)
        for (left, right) in zip(ranges, ranges.dropFirst()) {
            #expect(left.upperBound == right.lowerBound)
        }
        #expect(ranges.allSatisfy { $0.isEmpty == false && $0.count <= 2 })
    }

    // MARK: - Gap marker

    @Test func theGapMarkerNamesThePartsSpan() {
        #expect(STTSegmentation.gapMarker(start: 602, end: 1_205) == "[untranscribed 10:02–20:05]")
        #expect(STTSegmentation.gapMarker(start: 3_600, end: 4_205) == "[untranscribed 1:00:00–1:10:05]")
        #expect(STTSegmentation.gapMarker(start: 0, end: 9.3) == "[untranscribed 0:00–0:09]")
    }

    @Test func onlyTheExactMarkerGrammarMatches() {
        #expect(STTSegmentation.isGapMarker("[untranscribed 10:02–20:05]"))
        #expect(STTSegmentation.isGapMarker("[untranscribed 1:00:00–1:10:05]"))
        #expect(STTSegmentation.isGapMarker("[untranscribed 59:00–1:09:00]"))
        #expect(STTSegmentation.isGapMarker("[untranscribed soon]") == false)
        #expect(STTSegmentation.isGapMarker("[music]") == false)
        #expect(STTSegmentation.isGapMarker("[untranscribed 10:02-20:05]") == false)  // hyphen
        #expect(STTSegmentation.isGapMarker("[untranscribed 10:62–20:05]") == false)
        #expect(STTSegmentation.isGapMarker("[untranscribed 60:00–61:00]") == false)
        #expect(STTSegmentation.isGapMarker("[untranscribed 10:02–20:05] ") == false)
        #expect(STTSegmentation.isGapMarker("[untranscribed 10:02–20:05–30:00]") == false)
    }

    // MARK: - Runner: joining

    @Test func partsJoinInTakeOrderWhateverOrderTheyFinishIn() async throws {
        let finished = Log()
        let result = try await run(blocks([0.1, 0.2, 0.3])) { part in
            let index = partIndex(part)
            if index == 0 { try await Task.sleep(for: .milliseconds(200)) }
            await finished.append(index)
            return STTResult(text: " p\(index) ", state: .final, language: index == 1 ? "uk" : nil)
        }
        // Part 0 finished last, so the order below cannot be the completion order.
        let completionOrder = await finished.values
        #expect(completionOrder.last == 0)
        #expect(result.text == "p0 p1 p2")
        #expect(result.language == "uk")
        #expect(result.segments?.map(\.index) == [0, 1, 2])
        #expect(result.segments?.map(\.text) == ["p0", "p1", "p2"])
    }

    /// Every call is held until the test opens the gate, so no part can complete while the
    /// first ones are in flight: a bounded runner starts exactly four and then waits, a sequential
    /// one never gets past the first, and an unbounded one starts all six.
    @Test func atMostFourPartsAreInFlight() async throws {
        let gate = HoldingGate()
        let take = Task {
            try await run(blocks([0.1, 0.2, 0.3, 0.4, 0.5, 0.6])) { part in
                await gate.arrive()
                await gate.finish()
                return STTResult(text: "p\(partIndex(part))", state: .final)
            }
        }

        // Up to 10 s for the first four to start together; a sequential runner never gets there.
        var polls = 0
        while await gate.started < STTSegmentedRun.maxConcurrentSegments, polls < 200 {
            try await Task.sleep(for: .milliseconds(50))
            polls += 1
        }
        // A runner that ignored the bound would have started the fifth by now; nothing has
        // completed, so a bounded one cannot have.
        try await Task.sleep(for: .milliseconds(300))
        let startedWhileHeld = await gate.started
        await gate.open()
        let result = try await take.value

        #expect(startedWhileHeld == STTSegmentedRun.maxConcurrentSegments)
        let completedAtStart = await gate.completedAtStart
        #expect(completedAtStart.count == 6)
        #expect(completedAtStart.dropFirst(4).allSatisfy { $0 >= 1 })
        #expect(result.text == "p0 p1 p2 p3 p4 p5")
    }

    // MARK: - Runner: retries

    @Test func aTransientFailureIsRetriedAfterTheBackoff() async throws {
        let calls = Log()
        let sleeps = Waits()
        let result = try await run(blocks([0.1, 0.2]), sleeps: sleeps) { part in
            let index = partIndex(part)
            await calls.append(index)
            if index == 1, await calls.count(of: 1) == 1 { throw http(503, retryable: true) }
            return STTResult(text: "p\(index)", state: .final)
        }
        #expect(result.text == "p0 p1")
        #expect(await calls.count(of: 1) == 2)
        let waits = await sleeps.values
        #expect(waits.count == 1)
        #expect(waits.allSatisfy { (5.0...6.0).contains($0) })
    }

    @Test func aRetryAfterLongerThanTheBackoffIsHonored() async throws {
        let calls = Log()
        let sleeps = Waits()
        _ = try await run(blocks([0.1, 0.2]), sleeps: sleeps) { part in
            let index = partIndex(part)
            await calls.append(index)
            if index == 1, await calls.count(of: 1) == 1 { throw http(429, retryable: true, retryAfter: 20) }
            return STTResult(text: "p\(index)", state: .final)
        }
        let waits = await sleeps.values
        #expect(waits.count == 1)
        #expect(waits.allSatisfy { (20.0...21.0).contains($0) })
    }

    @Test func aRetryAfterBeyondTheBoundLeavesAGapInsteadOfWaiting() async throws {
        let calls = Log()
        let sleeps = Waits()
        let result = try await run(blocks([0.1, 0.2, 0.3]), sleeps: sleeps) { part in
            let index = partIndex(part)
            await calls.append(index)
            if index == 1 { throw http(429, retryable: true, retryAfter: 120) }
            return STTResult(text: "p\(index)", state: .final)
        }
        #expect(await calls.count(of: 1) == 1)
        #expect(await sleeps.values.isEmpty)
        #expect(result.segments?[1].failure?.code == "http-429")
        #expect(result.text.contains(STTSegmentation.gapMarkerPrefix))
    }

    @Test func aQuotaFailureEndsTheTakeAndCancelsTheOtherParts() async throws {
        let calls = Log()
        let cancelled = Log()
        do {
            _ = try await run(blocks([0.1, 0.2, 0.3])) { part in
                let index = partIndex(part)
                await calls.append(index)
                if index == 0 { throw http(429, retryable: false) }
                do {
                    try await Task.sleep(for: .seconds(3_600))
                } catch {
                    await cancelled.append(index)
                    throw error
                }
                return STTResult(text: "p\(index)", state: .final)
            }
            Issue.record("a quota failure did not end the take")
        } catch let failure as EngineFailure {
            #expect(failure.code == "http-429")
            #expect(failure.message.hasPrefix("Part 1 of 3 (0:00–0:09): "))
        }
        #expect(await calls.count(of: 0) == 1)
        #expect(await cancelled.values.sorted() == [1, 2])
    }

    @Test func aDeadlineMissIsNotRetriedOnTopOfTheHTTPLayersOwnRetry() async throws {
        let calls = Log()
        let sleeps = Waits()
        let result = try await run(blocks([0.1, 0.2, 0.3]), sleeps: sleeps) { part in
            let index = partIndex(part)
            await calls.append(index)
            if index == 1 {
                throw EngineFailure(module: .stt, kind: .recoverable, code: "stt-timeout", message: "late")
            }
            return STTResult(text: "p\(index)", state: .final)
        }
        #expect(await calls.count(of: 1) == 1)
        #expect(await sleeps.values.isEmpty)
        #expect(result.segments?[1].failure?.code == "stt-timeout")
    }

    @Test func aNetworkFailureIsRetried() async throws {
        let calls = Log()
        let sleeps = Waits()
        let result = try await run(blocks([0.1, 0.2]), sleeps: sleeps) { part in
            let index = partIndex(part)
            await calls.append(index)
            if index == 1, await calls.count(of: 1) == 1 {
                throw EngineFailure(module: .stt, kind: .recoverable, code: "network", message: "dropped")
            }
            return STTResult(text: "p\(index)", state: .final)
        }
        #expect(result.text == "p0 p1")
        #expect(await calls.count(of: 1) == 2)
        #expect(await sleeps.values.count == 1)
    }

    @Test func aRejectedKeyEndsTheTakeNamingThePart() async throws {
        do {
            _ = try await run(blocks([0.1, 0.2, 0.3])) { part in
                let index = partIndex(part)
                if index == 1 { throw http(401, retryable: false) }
                return STTResult(text: "p\(index)", state: .final)
            }
            Issue.record("a rejected key did not end the take")
        } catch let failure as EngineFailure {
            #expect(failure.code == "http-401")
            #expect(failure.kind == .recoverable)
            #expect(failure.message == "Part 2 of 3 (0:09–0:18): HTTP 401")
        }
    }

    @Test func retriesStopAfterTheLastAttempt() async throws {
        let calls = Log()
        let sleeps = Waits()
        let result = try await run(blocks([0.1, 0.2, 0.3]), sleeps: sleeps) { part in
            let index = partIndex(part)
            await calls.append(index)
            if index == 1 { throw http(503, retryable: true) }
            return STTResult(text: "p\(index)", state: .final)
        }
        #expect(await calls.count(of: 1) == STTSegmentedRun.maxAttempts)
        let waits = await sleeps.values
        try #require(waits.count == 2)
        #expect((5.0...6.0).contains(waits[0]))
        #expect((15.0...16.0).contains(waits[1]))
        #expect(result.segments?[1].failure?.code == "http-503")
    }

    @Test func theRetryDecisionFollowsTheClassification() {
        func wait(_ error: any Error, attempt: Int = 1) -> Duration? {
            STTSegmentedRun.retryDecision(for: error, attempt: attempt, jitter: 0.25)
        }
        #expect(wait(http(503, retryable: true)) == .seconds(5.25))
        #expect(wait(http(503, retryable: true), attempt: 2) == .seconds(15.25))
        #expect(wait(http(503, retryable: true), attempt: 3) == nil)
        #expect(wait(http(429, retryable: true, retryAfter: 60)) == .seconds(60.25))
        #expect(wait(http(429, retryable: true, retryAfter: 60.5)) == nil)
        #expect(wait(http(400, retryable: false)) == nil)
        #expect(wait(EngineFailure(module: .stt, kind: .recoverable, code: "network", message: "m")) == .seconds(5.25))
        #expect(wait(EngineFailure(module: .stt, kind: .recoverable, code: "stt-timeout", message: "m")) == nil)
        #expect(wait(URLError(.timedOut)) == nil)
    }

    // MARK: - Runner: gaps and the loss ceiling

    @Test func aPartThatKeepsFailingLeavesAGapAndTheTakeSucceeds() async throws {
        let result = try await run(blocks([0.1, 0.2, 0.3])) { part in
            let index = partIndex(part)
            if index == 1 { throw http(400, retryable: false) }
            return STTResult(text: "part \(index) text", state: .final)
        }
        let segments = try #require(result.segments)
        #expect(segments.count == 3)
        #expect(segments.map(\.text) == ["part 0 text", "", "part 2 text"])
        #expect(segments[0].failure == nil)
        #expect(segments[1].failure?.code == "http-400")
        #expect(segments[2].failure == nil)
        let marker = STTSegmentation.gapMarker(start: segments[1].start, end: segments[1].end)
        #expect(marker == "[untranscribed 0:09–0:18]")
        #expect(result.text == "part 0 text \(marker) part 2 text")
    }

    @Test func halfThePartsFailingStillSucceeds() async throws {
        let result = try await run(blocks([0.1, 0.2, 0.3, 0.4])) { part in
            let index = partIndex(part)
            if index == 1 || index == 3 { throw http(400, retryable: false) }
            return STTResult(text: "p\(index)", state: .final)
        }
        #expect(result.segments?.filter { $0.failure != nil }.count == 2)
    }

    @Test func moreThanHalfThePartsFailingFailsTheTake() async throws {
        do {
            _ = try await run(blocks([0.1, 0.2, 0.3])) { part in
                let index = partIndex(part)
                if index >= 1 { throw http(400, retryable: false) }
                return STTResult(text: "p\(index)", state: .final)
            }
            Issue.record("a take with 2 of 3 parts failed succeeded")
        } catch let failure as EngineFailure {
            #expect(failure.code == "http-400")
            #expect(failure.message == "2 of 3 parts failed — part 2 (0:09–0:18): HTTP 400")
        }
    }

    @Test func aSilentPartIsSkippedWithoutARequest() async throws {
        let calls = Log()
        let result = try await run(blocks([0.1, 0.001, 0.3])) { part in
            let index = partIndex(part)
            await calls.append(index)
            return STTResult(text: "p\(index)", state: .final)
        }
        #expect(await calls.values.sorted() == [0, 2])
        #expect(result.segments?.map(\.skippedSilent) == [false, true, false])
        #expect(result.segments?.map(\.text) == ["p0", "", "p2"])
        #expect(result.text == "p0 p2")
    }

    // MARK: - Runner: single-part takes and cancellation

    /// M8: a take that fits one request is sent exactly as before — one call, no retry, no parts.
    @Test func aOnePartTakeIsNotRetried() async throws {
        let calls = Log()
        let sleeps = Waits()
        do {
            _ = try await run(noise(seconds: 5, rate: 1_000), sleeps: sleeps) { _ in
                await calls.append(0)
                throw http(503, retryable: true)
            }
            Issue.record("a failed one-part take succeeded")
        } catch let failure as EngineFailure {
            #expect(failure.code == "http-503")
            #expect(failure.message == "HTTP 503")
        }
        #expect(await calls.values == [0])
        #expect(await sleeps.values.isEmpty)
    }

    @Test func aOnePartTakeReturnsTheResultUntouched() async throws {
        let result = try await run(noise(seconds: 5, rate: 1_000)) { _ in
            STTResult(text: " whole ", state: .final, language: "en")
        }
        #expect(result == STTResult(text: " whole ", state: .final, language: "en"))
    }

    @Test func cancellingDuringABackoffMakesNoFurtherRequest() async throws {
        let calls = Log()
        let (sleeping, sleepingSignal) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await STTSegmentedRun.run(
                samples: blocks([0.1, 0.2, 0.3]), sampleRate: 1_000, segmentSeconds: 10,
                sleep: { _ in
                    sleepingSignal.yield()
                    try await Task.sleep(for: .seconds(3_600))
                },
                transcribe: { part in
                    let index = partIndex(part)
                    await calls.append(index)
                    if index == 1 { throw http(503, retryable: true) }
                    return STTResult(text: "p\(index)", state: .final)
                })
        }
        var iterator = sleeping.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()

        let outcome = await task.result
        #expect(throws: CancellationError.self) { try outcome.get() }
        #expect(await calls.count(of: 1) == 1)
    }
}

// MARK: - Fixtures

/// A square wave at ±0.5: the same energy everywhere, so only an inserted pause is quiet.
private func noise(seconds: Double, rate: Double) -> [Float] {
    (0..<Int(seconds * rate)).map { $0.isMultiple(of: 2) ? 0.5 : -0.5 }
}

/// A take whose parts can be told apart: for each amplitude, 9 s of a ±amplitude square wave and
/// then 0.5 s of silence. At 1 kHz with 10 s parts every cut lands in one of those pauses, so
/// part `k` holds block `k` and its peak is `amplitudes[k]`.
private func blocks(_ amplitudes: [Float]) -> [Float] {
    amplitudes.flatMap { amplitude in
        (0..<9_000).map { $0.isMultiple(of: 2) ? amplitude : -amplitude } + [Float](repeating: 0, count: 500)
    }
}

/// Which ``blocks(_:)`` block a part holds, read off its peak.
private func partIndex(_ part: [Float]) -> Int {
    Int(((part.max() ?? 0) * 10).rounded()) - 1
}

private func run(
    _ samples: [Float], sleeps: Waits = Waits(),
    transcribe: @escaping @Sendable ([Float]) async throws -> STTResult
) async throws -> STTResult {
    try await STTSegmentedRun.run(
        samples: samples, sampleRate: 1_000, segmentSeconds: 10,
        sleep: { duration in await sleeps.append(duration) },
        transcribe: transcribe)
}

private func http(_ status: Int, retryable: Bool, retryAfter: Double? = nil) -> EngineFailure {
    EngineFailure(
        module: .stt, kind: .recoverable, code: "http-\(status)", message: "HTTP \(status)",
        retryAfterSeconds: retryAfter, retryable: retryable)
}

private actor Log {
    private(set) var values: [Int] = []
    func append(_ value: Int) { values.append(value) }
    func count(of value: Int) -> Int { values.filter { $0 == value }.count }
}

/// The waits the runner asked for, in seconds; returns at once so a retry test takes no time.
private actor Waits {
    private(set) var values: [Double] = []
    func append(_ duration: Duration) {
        let (seconds, attoseconds) = duration.components
        values.append(Double(seconds) + Double(attoseconds) / 1_000_000_000_000_000_000)
    }
}

/// Holds every call until ``open()``, and records how many calls had completed when each one
/// started.
private actor HoldingGate {
    private(set) var started = 0
    private var completed = 0
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private(set) var completedAtStart: [Int] = []

    func arrive() async {
        started += 1
        completedAtStart.append(completed)
        guard isOpen == false else { return }
        await withCheckedContinuation { held.append($0) }
    }

    func finish() { completed += 1 }

    func open() {
        isOpen = true
        for continuation in held { continuation.resume() }
        held = []
    }
}
