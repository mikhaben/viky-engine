import Darwin
import Foundation
import Synchronization
import VikyEngineCore
import VikyRust

private enum CompareBackend: String, CaseIterable, Hashable, Sendable {
    case swift = "EngineSession"
    case rust = "RustSession"

    func open(stt: (any STTEngine)?) throws -> any ProbeSession {
        var policy = SessionPolicy()
        policy.retainTakeAudio = true
        policy.levelEventInterval = 0
        policy.maxTakeSeconds = 0
        policy.sttTimeoutSeconds = 0
        let modules = EngineModules(audio: NullAudioInput(), stt: stt)
        switch self {
        case .swift: return try EngineSession(modules: modules, policy: policy)
        case .rust: return try RustSession(modules: modules, policy: policy)
        }
    }
}

private enum CompareCase: String, CaseIterable, Sendable {
    case captureOnly = "capture_only"
    case final
    case cancelAfterRelease = "cancel_after_release"

    var transcribes: Bool { self != .captureOnly }

    var expectedTrace: [String] {
        let capture = ["started", "capturing"]
        guard transcribes else { return capture + ["completed"] }
        return capture + ["preview", "locked", "preview", "transcribing", self == .final ? "completed" : "cancelled"]
    }
}

private let compareChunkSize = 4_000
private let compareTrials = 8

@Sendable func runCompare() async throws {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    print(
        "scenario=compare os=macos \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) "
            + "route=synthetic_input fixture_recognizer=scripted language=en sample_rate_hz=16000 "
            + "session=fresh cache=uncontrolled timing_boundary=session_event_subscriber")
    print(
        "hardware_onset=unavailable approved_model_error_rate=unavailable first_rendered_sound=unavailable "
            + "hardware_cancellation_latency=unavailable production_delivery_latency=unavailable "
            + "agreement_algorithm=unavailable per_backend_peak_rss_bytes=unavailable")

    var allMatched = true
    for chunks in [2, 4] {
        let samples = (0..<(chunks * compareChunkSize)).map { 0.25 + Float($0) / 65_536 }
        for scenario in CompareCase.allCases {
            var timings: [CompareBackend: [CompareTiming]] = [:]
            for trial in 0..<compareTrials {
                let backends: [CompareBackend] = trial.isMultiple(of: 2) ? [.swift, .rust] : [.rust, .swift]
                for backend in backends {
                    let label = "backend=\(backend.rawValue) case=\(scenario.rawValue) samples=\(samples.count)"
                    do {
                        let observation = try await withCompareDeadline {
                            try await compareTurn(backend, scenario: scenario, samples: samples)
                        }
                        let timing = observation.report(
                            label: "\(label) trial=\(trial + 1)", scenario: scenario,
                            expected: samples)
                        if let timing {
                            timings[backend, default: []].append(timing)
                        } else {
                            allMatched = false
                        }
                    } catch let failure as ProbeFailure {
                        print("\(label) trial=\(trial + 1) fixture_error=\(failure.description)")
                        allMatched = false
                    } catch {
                        print("\(label) trial=\(trial + 1) fixture_error=session operation failed")
                        allMatched = false
                    }
                }
            }
            for backend in CompareBackend.allCases {
                let observations = timings[backend, default: []]
                print(
                    "backend=\(backend.rawValue) case=\(scenario.rawValue) samples=\(samples.count) "
                        + "matched_trials=\(observations.count)/\(compareTrials)")
                let releaseMetric = scenario == .captureOnly ? "release_to_completed_ns" : "release_to_final_ns"
                compareDistribution(releaseMetric, observations.compactMap(\.releaseToCompleted))
                compareDistribution("final_to_injected_delivery_ns", observations.compactMap(\.finalToDelivery))
                compareDistribution("cancel_to_terminal_ns", observations.compactMap(\.cancelToTerminal))
            }
        }
    }

    var usage = rusage()
    if getrusage(RUSAGE_SELF, &usage) == 0, usage.ru_maxrss > 0 {
        print("probe_process_peak_rss_bytes=\(usage.ru_maxrss)")
    } else {
        print("probe_process_peak_rss_bytes=unavailable")
    }
    try expect(allMatched, "synthetic comparison diverged from fixture expectations")
}

private func compareDistribution(_ metric: String, _ values: [Int64]) {
    let sorted = values.sorted()
    guard let first = sorted.first, let last = sorted.last else {
        print("\(metric)=unavailable n=0")
        return
    }
    let lower = sorted[(sorted.count - 1) / 2]
    let upper = sorted[sorted.count / 2]
    print("\(metric) n=\(sorted.count) min=\(first) median=\(lower + (upper - lower) / 2) max=\(last)")
}

private struct CompareTiming: Sendable {
    let releaseToCompleted: Int64?
    let finalToDelivery: Int64?
    let cancelToTerminal: Int64?
}

private struct CompareObservation: Sendable {
    let events: [CompareEvent]
    let terminalsBeforeShutdown: Int
    let retained: [Float]?
    let recognized: [Float]?
    let deliveries: [CompareDelivery]
    let released: ContinuousClock.Instant
    let cancelled: ContinuousClock.Instant?

    func report(label: String, scenario: CompareCase, expected: [Float]) -> CompareTiming? {
        let trace = events.compactMap(\.label)
        let terminals = events.filter(\.isTerminal)
        let missing = max(0, 1 - terminalsBeforeShutdown)
        let extra = max(0, terminals.count - 1)
        let partials = events.compactMap(\.partial)
        let expectedPartials = scenario.transcribes ? CompareSTT.partials : []
        let completed = terminals.compactMap(\.completed)
        let transcriptMatches =
            switch scenario {
            case .captureOnly: completed == [STTResult(text: "", state: .final)]
            case .final: completed == [CompareSTT.final]
            case .cancelAfterRelease: completed.isEmpty
            }
        let wrongLocks = countWrongLocks(partials, completed: completed)
        let expectedDeliveries = scenario == .final ? [CompareSTT.final] : []
        let deliveryMatches =
            deliveries.map(\.transcript) == expectedDeliveries
            && deliveries.allSatisfy { $0.turn == 1 }
        let ownershipMatches = events.allSatisfy(\.belongsToFixture)
        let retainedMatches = reportSamples("retained", actual: retained, expected: expected, label: label)
        let recognitionMatches =
            !scenario.transcribes
            || reportSamples("stt_input", actual: recognized, expected: expected, label: label)
        print(
            "\(label) event_order=\(trace.joined(separator: ",")) wrong_locks=\(wrongLocks) "
                + "missing_terminals=\(missing) extra_terminals=\(extra) final_matches=\(transcriptMatches) "
                + "injected_deliveries=\(deliveries.count) correct_ownership=\(ownershipMatches)")
        guard trace == scenario.expectedTrace, let terminal = terminals.first, terminals.count == 1, missing == 0,
            partials == expectedPartials, wrongLocks == 0, transcriptMatches, deliveryMatches,
            retainedMatches, recognitionMatches,
            ownershipMatches
        else { return nil }
        let releaseToCompleted = completed.isEmpty ? nil : compareNanoseconds(from: released, to: terminal.at)
        let finalToDelivery = terminal.deliveredAt.map { compareNanoseconds(from: terminal.at, to: $0) }
        let cancelToTerminal = cancelled.map { compareNanoseconds(from: $0, to: terminal.at) }
        guard [releaseToCompleted, finalToDelivery, cancelToTerminal].compactMap({ $0 }).allSatisfy({ $0 >= 0 }) else {
            print("\(label) fixture_error=observation preceded its command")
            return nil
        }
        return CompareTiming(
            releaseToCompleted: releaseToCompleted, finalToDelivery: finalToDelivery, cancelToTerminal: cancelToTerminal
        )
    }
}

private func countWrongLocks(_ partials: [STTResult], completed: [STTResult]) -> Int {
    var prefix: String?
    var wrong = 0
    for result in partials + completed {
        let breaksPrefix = prefix.map { result.text != $0 && !result.text.hasPrefix($0 + " ") } ?? false
        if breaksPrefix || (result.state == .locked && (result != CompareSTT.partials[1] || prefix != nil)) {
            wrong += 1
        }
        if result.state == .locked { prefix = result.text }
    }
    return wrong
}

private func reportSamples(_ source: String, actual: [Float]?, expected: [Float], label: String) -> Bool {
    let samples = actual ?? []
    let clipped = samples.first(where: { $0 != 0 }).flatMap { expected.firstIndex(of: $0) }
    let mismatched = zip(expected, samples).lazy.filter { $0.0 != $0.1 }.count
    let missing = max(0, expected.count - samples.count)
    let extra = max(0, samples.count - expected.count)
    print(
        "\(label) sample_source=\(source) observed=\(samples.count) missing=\(missing) extra=\(extra) "
            + "position_mismatches=\(mismatched) clipped_onset_samples=\(clipped.map(String.init) ?? "unavailable")")
    return actual != nil && mismatched == 0 && missing == 0 && extra == 0
}

private func compareNanoseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int64 {
    let duration = start.duration(to: end).components
    return duration.seconds * 1_000_000_000 + duration.attoseconds / 1_000_000_000
}

private struct CompareEvent: Sendable {
    let event: EngineEvent
    let at: ContinuousClock.Instant
    let deliveredAt: ContinuousClock.Instant?

    var label: String? {
        switch event {
        case .turnStarted: "started"
        case .sessionState(.capturing): "capturing"
        case .sessionState(.transcribing): "transcribing"
        case .sttPartial(_, _, let state, _): state.rawValue
        case .turnCompleted: "completed"
        case .turnCancelled: "cancelled"
        case .turnFailed: "failed"
        case .audioLevel(_, _, .capture), .sessionState(.idle): nil
        default: "unexpected"
        }
    }

    var belongsToFixture: Bool {
        switch event {
        case .turnStarted(let turn, let origin): turn == 1 && origin == .human
        case .turnCancelled(let turn, let reason, let verdict): turn == 1 && reason == .user && verdict == nil
        case .sttPartial(let turn, _, _, _), .turnCompleted(let turn, _, _), .turnFailed(let turn, _, _): turn == 1
        default: true
        }
    }

    var isTerminal: Bool {
        switch event {
        case .turnCompleted, .turnFailed, .turnCancelled: true
        default: false
        }
    }

    var partial: STTResult? {
        guard case .sttPartial(_, let text, let state, let language) = event else { return nil }
        return STTResult(text: text, state: state, language: language)
    }

    var completed: STTResult? {
        guard case .turnCompleted(_, let transcript, _) = event else { return nil }
        return transcript
    }
}

private struct CompareDelivery: Sendable {
    let turn: TurnID
    let transcript: STTResult
}

private final class CompareDeliverySink: Sendable {
    private let deliveries = Mutex<[CompareDelivery]>([])

    func deliver(_ turn: TurnID, _ transcript: STTResult) {
        deliveries.withLock { $0.append(CompareDelivery(turn: turn, transcript: transcript)) }
    }

    func snapshot() -> [CompareDelivery] { deliveries.withLock { $0 } }
}

private func observeCompareEvents(
    _ events: AsyncStream<EngineEvent>, into relay: AsyncStream<CompareEvent>.Continuation,
    deliver: (@Sendable (TurnID, STTResult) -> Void)?
) async {
    defer { relay.finish() }
    let clock = ContinuousClock()
    for await event in events {
        let at = clock.now
        let deliveredAt: ContinuousClock.Instant?
        if case .turnCompleted(let turn, let result, _) = event, let deliver {
            deliver(turn, result)
            deliveredAt = clock.now
        } else {
            deliveredAt = nil
        }
        relay.yield(CompareEvent(event: event, at: at, deliveredAt: deliveredAt))
    }
}

private struct CompareEventReader {
    var iterator: AsyncStream<CompareEvent>.Iterator
    var events: [CompareEvent] = []

    mutating func wait(
        for label: String, allowingTerminal: Bool = false, where matches: (EngineEvent) -> Bool
    ) async throws {
        while let observed = await iterator.next() {
            events.append(observed)
            if matches(observed.event) { return }
            if (!allowingTerminal && observed.isTerminal) || observed.event == .sessionState(.idle) {
                throw ProbeFailure(description: "turn ended before \(label)")
            }
        }
        throw ProbeFailure(description: "event stream closed or deadline reached before \(label)")
    }

    mutating func drain() async {
        while let observed = await iterator.next() { events.append(observed) }
    }
}

private func compareTurn(_ backend: CompareBackend, scenario: CompareCase, samples: [Float]) async throws
    -> CompareObservation
{
    let stt = scenario.transcribes ? CompareSTT(holdFinal: scenario == .cancelAfterRelease) : nil
    let session = try backend.open(stt: stt)
    let clock = ContinuousClock()
    let events = await session.events()
    let (observed, relay) = AsyncStream<CompareEvent>.makeStream()
    let delivery = CompareDeliverySink()
    let sink: @Sendable (TurnID, STTResult) -> Void = { turn, transcript in delivery.deliver(turn, transcript) }
    let inject = scenario.transcribes ? sink : nil
    async let observer: Void = observeCompareEvents(events, into: relay, deliver: inject)

    do {
        var reader = CompareEventReader(iterator: observed.makeAsyncIterator())
        await session.send(.startTurn(origin: .human, transcribe: scenario.transcribes))
        try await reader.wait(for: "capture start") { $0 == .sessionState(.capturing) }
        for offset in stride(from: 0, to: samples.count, by: compareChunkSize) {
            await session.pushAudio(Array(samples[offset..<(offset + compareChunkSize)]))
            try await reader.wait(for: "capture level") {
                if case .audioLevel(_, _, .capture) = $0 { return true }
                return false
            }
        }
        if scenario.transcribes {
            let remainingPartials = max(0, CompareSTT.partials.count - reader.events.compactMap(\.partial).count)
            for _ in 0..<remainingPartials {
                try await reader.wait(for: "fixture partial") {
                    if case .sttPartial = $0 { return true }
                    return false
                }
            }
        }
        let released = clock.now
        await session.send(.stopTurn)
        if scenario.transcribes {
            try await reader.wait(for: "transcribing state") { $0 == .sessionState(.transcribing) }
        }
        let recognized = await stt?.receivedSamples()
        let cancelled: ContinuousClock.Instant?
        if scenario == .cancelAfterRelease {
            cancelled = clock.now
            await session.send(.cancelTurn(reason: .user))
        } else {
            cancelled = nil
        }
        try await reader.wait(for: "idle after stop or cancel", allowingTerminal: true) { $0 == .sessionState(.idle) }
        let terminalsBeforeShutdown = reader.events.filter(\.isTerminal).count
        let retained = await session.takeAudio(for: 1)
        if scenario == .cancelAfterRelease { stt?.finishFinal() }
        await session.shutdown()
        await reader.drain()
        await observer
        return CompareObservation(
            events: reader.events, terminalsBeforeShutdown: terminalsBeforeShutdown,
            retained: retained, recognized: recognized, deliveries: delivery.snapshot(),
            released: released, cancelled: cancelled)
    } catch {
        await session.shutdown()
        throw error
    }
}

private func withCompareDeadline(
    _ operation: @escaping @Sendable () async throws -> CompareObservation
) async throws -> CompareObservation {
    try await withThrowingTaskGroup(of: CompareObservation.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(10))
            throw ProbeFailure(description: "trial exceeded the 10s fixture deadline")
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else {
            throw ProbeFailure(description: "trial produced no observation")
        }
        return result
    }
}

private final class CompareSTT: STTEngine {
    static let partials = [
        STTResult(text: "alpha maybe", state: .preview, language: "en"),
        STTResult(text: "alpha", state: .locked, language: "en"),
        STTResult(text: "alpha beta", state: .preview, language: "en"),
    ]
    static let final = STTResult(text: "alpha beta gamma", state: .final, language: "en")
    let id = ModuleID(rawValue: "compare-fixture")
    let capabilities = STTCapabilities(streaming: true, languages: ["en"], wantsSampleRate: 16_000)
    private let holdFinal: Bool
    private let samples = AsyncStream<[Float]>.makeStream()
    private let results = AsyncThrowingStream<STTResult, Error>.makeStream()

    init(holdFinal: Bool) { self.holdFinal = holdFinal }

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func receivedSamples() async -> [Float]? {
        var reader = samples.stream.makeAsyncIterator()
        return await reader.next()
    }

    func finishFinal() {
        results.continuation.yield(Self.final)
        results.continuation.finish()
    }

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        guard case .stream(let input, let rate) = audio, rate == capabilities.wantsSampleRate else {
            samples.continuation.finish()
            results.continuation.finish(throwing: ProbeFailure(description: "fixture expected streaming 16 kHz PCM"))
            return results.stream
        }
        let task = Task {
            var received: [Float] = []
            for await chunk in input where !chunk.isEmpty {
                let wasEmpty = received.isEmpty
                received.append(contentsOf: chunk)
                if wasEmpty {
                    for partial in Self.partials { results.continuation.yield(partial) }
                }
            }
            samples.continuation.yield(received)
            samples.continuation.finish()
            if !holdFinal, !Task.isCancelled { finishFinal() }
        }
        results.continuation.onTermination = { _ in task.cancel() }
        return results.stream
    }
}
