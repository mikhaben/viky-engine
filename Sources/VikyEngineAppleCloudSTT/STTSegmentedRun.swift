import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineCore

/// Transcribes a take that is longer than one request should carry: cut into parts at pauses
/// (``STTSegmentation``), up to ``maxConcurrentSegments`` parts in flight, each retried on a
/// transient failure, and the texts joined in take order.
///
/// A take that fits in one part goes up as one request exactly as it always has — no retry (M8's
/// "no 429/5xx retry inside a turn" still governs single requests) and no ``STTResult/segments``.
///
/// A part that still fails after its retries leaves a gap marker in its place rather than sinking
/// the take, unless more than half the parts failed: a transcript that is mostly holes is not a
/// transcript (openwhispr's ceiling exists because "15/19 chunks lost once shipped a 16-minute
/// transcript of a 73-minute file as a normal note"). A rejected key or an exhausted quota ends
/// the take at once — every other part would fail the same way.
///
/// Public so a consumer can size its own watchdogs from these constants; running a take is the
/// adapters' business.
public enum STTSegmentedRun {

    /// Parts in flight at once per take.
    ///
    /// A 50-minute take is 5 parts at 600 s, so 4 in flight finish in 2 rounds instead of 5; a
    /// 2-hour take (12 parts) needs 3 rounds and stays under Groq's free-tier 20 requests per
    /// minute. ElevenLabs itself splits server-side at `min(4, …)` and openwhispr ships 5
    /// (`CLOUD_CHUNK_GLOBAL_CONCURRENCY`); a 429 from a plan with less concurrency is retried.
    public static let maxConcurrentSegments = 4

    /// Requests per part, the first included — openwhispr's shipped policy for exactly this job
    /// (`cloudChunkPolicy.js`: 3 attempts).
    public static let maxAttempts = 3

    /// The longest `Retry-After` the runner waits, in seconds; a part asked to wait longer fails
    /// instead. Groq's cookbook waits 60 s on a rate limit, and a consumer's watchdog has to cover
    /// two of these waits per part, so the bound is what keeps that watchdog finite.
    public static let maxRetryAfterSeconds: Double = 60

    /// Waits before attempts 2 and 3 when no longer `Retry-After` applies, in seconds; up to 1 s
    /// of jitter is added so parallel parts do not retry in lockstep. openwhispr's
    /// `5 s × 3^(n−1)`.
    public static let backoffSeconds: [Double] = [5, 15]

    /// A part whose peak stays below this is skipped rather than sent: the engine's own silence
    /// gate (``SessionPolicy/silenceFloorDBFS``, −45 dBFS), below which Whisper-class models
    /// hallucinate text into silence.
    package static let silencePeak = Float(pow(10, Double(SessionPolicy().silenceFloorDBFS) / 20))

    /// What became of one part.
    private enum Outcome: Sendable {
        case transcribed(STTResult)
        case failed(EngineFailure)
        case silent
    }

    /// Transcribes `samples` through `transcribe`, in parts when the take is longer than
    /// `segmentSeconds`. `sleep` and `jitter` are the retry waits' seams.
    ///
    /// Throws `CancellationError` when the calling task is cancelled — during a request or a
    /// backoff wait alike — and never turns it into a gap.
    package static func run(
        samples: [Float], sampleRate: Double, segmentSeconds: Double,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
        transcribe: @escaping @Sendable (_ samples: [Float]) async throws -> STTResult
    ) async throws -> STTResult {
        let ranges = STTSegmentation.plan(samples: samples, sampleRate: sampleRate, segmentSeconds: segmentSeconds)
        guard ranges.count > 1 else { return try await transcribe(samples) }

        let count = ranges.count
        func span(_ index: Int) -> (start: Double, end: Double) {
            (Double(ranges[index].lowerBound) / sampleRate, Double(ranges[index].upperBound) / sampleRate)
        }

        var outcomes = [Outcome](repeating: .silent, count: count)
        var pending = ranges.indices.filter { index in
            samples[ranges[index]].reduce(Float(0)) { max($0, abs($1)) } >= silencePeak
        }[...]

        try await withThrowingTaskGroup(of: (Int, Outcome).self) { group in
            var inFlight = 0
            while true {
                while inFlight < maxConcurrentSegments, let index = pending.popFirst() {
                    let range = ranges[index]
                    group.addTask {
                        // The part's own copy, made once and reused across its retries.
                        let part = Array(samples[range])
                        return (index, try await attempts(part, sleep: sleep, jitter: jitter, transcribe: transcribe))
                    }
                    inFlight += 1
                }
                guard let next = try await group.next() else { break }
                inFlight -= 1
                let (index, outcome) = next
                if case .failed(let failure) = outcome, endsTheTake(failure) {
                    group.cancelAll()
                    var take = failure
                    let (start, end) = span(index)
                    take.message =
                        "Part \(index + 1) of \(count) (\(STTSegmentation.timeRange(start: start, end: end))): "
                        + failure.message
                    throw take
                }
                outcomes[index] = outcome
            }
        }

        var texts: [String] = []
        var segments: [STTSegment] = []
        var failed: [(index: Int, failure: EngineFailure)] = []
        var language: String?
        for (index, outcome) in outcomes.enumerated() {
            let (start, end) = span(index)
            switch outcome {
            case .transcribed(let result):
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                texts.append(text)
                language = language ?? result.language
                segments.append(STTSegment(index: index, start: start, end: end, text: text))
            case .failed(let failure):
                texts.append(STTSegmentation.gapMarker(start: start, end: end))
                failed.append((index, failure))
                segments.append(STTSegment(index: index, start: start, end: end, failure: failure))
            case .silent:
                segments.append(STTSegment(index: index, start: start, end: end, skippedSilent: true))
            }
        }

        if failed.count > count / 2, let first = failed.first {
            var take = first.failure
            let (start, end) = span(first.index)
            take.message =
                "\(failed.count) of \(count) parts failed — part \(first.index + 1) "
                + "(\(STTSegmentation.timeRange(start: start, end: end))): \(first.failure.message)"
            throw take
        }

        return STTResult(
            text: texts.filter { $0.isEmpty == false }.joined(separator: " "), state: .final,
            language: language, segments: segments)
    }

    /// One part, with its retries. A failure the retry policy gives up on is returned, not thrown:
    /// the caller decides whether it is a gap or the end of the take.
    private static func attempts(
        _ part: [Float],
        sleep: @Sendable (Duration) async throws -> Void,
        jitter: @Sendable () -> Double,
        transcribe: @Sendable ([Float]) async throws -> STTResult
    ) async throws -> Outcome {
        var attempt = 1
        while true {
            do {
                return .transcribed(try await transcribe(part))
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                guard let wait = retryDecision(for: error, attempt: attempt, jitter: jitter()) else {
                    return .failed(
                        error as? EngineFailure
                            ?? EngineFailure(
                                module: .stt, kind: .recoverable, code: "stt-part-failed",
                                message: error.localizedDescription, underlying: String(describing: error)))
                }
                try await sleep(wait)
                try Task.checkCancellation()
                attempt += 1
            }
        }
    }

    /// How long to wait before retrying a part that failed with `error` on `attempt` (1-based), or
    /// `nil` to stop.
    ///
    /// Retried: a failure the HTTP layer classified `retryable` (408, 429, 498, 5xx, minus quota
    /// 429s), waiting `max(Retry-After, backoff) + jitter` — `Retry-After` is a minimum (OpenAI's
    /// rate-limit guide) — unless `Retry-After` exceeds ``maxRetryAfterSeconds``; and a `network`
    /// transport failure, waiting the backoff. Not retried: everything classified non-retryable,
    /// and `stt-timeout` — the HTTP layer already spent two full deadlines on it, so a third would
    /// multiply the worst case past any watchdog sized for it.
    package static func retryDecision(for error: any Error, attempt: Int, jitter: Double) -> Duration? {
        guard attempt >= 1, attempt < maxAttempts, let failure = error as? EngineFailure else { return nil }
        let backoff = backoffSeconds[attempt - 1]
        switch failure.retryable {
        case true?:
            let retryAfter = failure.retryAfterSeconds ?? 0
            guard retryAfter <= maxRetryAfterSeconds else { return nil }
            return .seconds(max(retryAfter, backoff) + jitter)
        case false?:
            return nil
        case nil:
            return failure.code == "network" ? .seconds(backoff + jitter) : nil
        }
    }

    /// A rejected key (401/403) or an exhausted quota (a 429 the HTTP layer marked non-retryable):
    /// every other part would fail the same way.
    private static func endsTheTake(_ failure: EngineFailure) -> Bool {
        switch failure.httpStatus {
        case 401, 403: true
        case 429: failure.retryable == false
        default: false
        }
    }
}
