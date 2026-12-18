import Foundation

/// The engine's turn logic: a pure `(phase, input) -> (phase, [Effect])` reducer.
///
/// Nothing here performs IO, sleeps, or reads a wall clock. ``EngineSession`` executes the returned
/// effects and feeds their completions back as ordinary ``Input`` values, so a turn is reducible to
/// a script — and the same script through two fresh machines produces identical transcripts.
///
/// Time enters from two places and this type only ever sees one of them. ``clock`` counts audio
/// samples, which is all the take gate and the level throttle need. Wall time is the session's
/// business: terminal events leave here carrying an **empty** ``TurnTiming``, and the session fills
/// the stage milliseconds from its own monotonic clock before the event reaches subscribers. A
/// sample clock freezes the instant capture stops, so a machine that stamped its own timings would
/// report zero for every post-capture stage.
public struct TurnMachine: Sendable, Equatable {

    // MARK: - State

    /// Where the turn is. `capturing` means the mic is open; `transcribing` means it is closed and
    /// an STT engine is working.
    public enum Phase: Sendable, Equatable {
        case idle
        case capturing(Turn)
        case transcribing(Turn)
    }

    /// The live turn's accumulated facts — everything the gate and the turn guards need, and
    /// nothing else. Audio samples never enter the machine, only their statistics.
    public struct Turn: Sendable, Equatable {
        public var id: TurnID
        public var origin: TurnOrigin
        /// ``TurnMachine/clock`` position when the turn started.
        public var startedAtSample: Int64
        /// Samples accumulated since the turn started — the take's duration, in sample units.
        public var samples: Int64
        /// Loudest sample seen this turn, linear amplitude. Compared against the policy's dBFS floor.
        public var peak: Float
        /// Whether this turn's STT engine consumes audio live. Decides `beginStreamingSTT` +
        /// `finalizeStreamingSTT` versus a single `beginBatchSTT` at the end.
        public var sttStreaming: Bool
        /// Whether STT runs for this turn at all. `false` means capture-only: the turn still
        /// records, but finishes with an empty transcript and no STT effect.
        public var transcribe: Bool

        public init(
            id: TurnID,
            origin: TurnOrigin,
            startedAtSample: Int64,
            samples: Int64,
            peak: Float,
            sttStreaming: Bool,
            transcribe: Bool
        ) {
            self.id = id
            self.origin = origin
            self.startedAtSample = startedAtSample
            self.samples = samples
            self.peak = peak
            self.sttStreaming = sttStreaming
            self.transcribe = transcribe
        }
    }

    /// Everything that can move the machine: consumer commands, capture statistics,
    /// and the completions of the effects the machine itself asked for. Async results arrive here
    /// as ordinary inputs — there is no callback path around the reducer.
    public enum Input: Sendable, Equatable {
        case startTurn(origin: TurnOrigin, transcribe: Bool, sttStreaming: Bool)
        case stopTurn
        case cancelTurn(reason: CancelReason)
        /// The microphone refused to open, or the capture graph died mid-turn.
        case captureFailed(EngineFailure)
        case audio(ChunkStats)
        case sttPartial(turn: TurnID, STTResult)
        case sttFinished(turn: TurnID, STTResult)
        case sttFailed(turn: TurnID, EngineFailure)
        case watchdogFired(Watchdog)
    }

    /// The two bounded waits. Each is scheduled on entry to the phase that needs it and cancelled
    /// on exit, which is how the leaked-timer class of bug is eliminated rather than policed.
    public enum Watchdog: String, Sendable, Equatable { case maxTake, sttTimeout }

    /// What the machine asks the session to do. Ordering within a returned array is significant:
    /// the session performs them in sequence.
    public enum Effect: Sendable, Equatable {
        case startCapture
        case stopCapture
        case beginBatchSTT(turn: TurnID)
        case beginStreamingSTT(turn: TurnID)
        case finalizeStreamingSTT(turn: TurnID)
        case cancelSTT(turn: TurnID)
        case emit(EngineEvent)
        case startWatchdog(Watchdog, seconds: Double)
        case cancelWatchdog(Watchdog)
    }

    public private(set) var phase: Phase = .idle

    /// Audio position only. Advances solely while a turn is capturing, so an idle machine's clock
    /// is frozen and a replayed script lands on identical sample positions every run.
    public private(set) var clock = SampleClock()

    /// Session-scoped counter, not a UUID: replay compares transcripts, which random ids would make
    /// impossible.
    private var nextTurnID: UInt64 = 1

    /// Clock position of the last emitted `audio.level`, or `nil` before this turn's first chunk —
    /// which is what makes the meter light up on the first chunk instead of one interval late.
    private var lastLevelSample: Int64?

    private var earlyOutcome: EarlyOutcome?

    private struct EarlyOutcome: Sendable, Equatable {
        var turn: TurnID
        var result: Result<STTResult, EngineFailure>
    }

    public init() {}

    private var liveTurn: Turn? {
        switch phase {
        case .idle: nil
        case .capturing(let turn), .transcribing(let turn): turn
        }
    }

    func fatalFailureEndingLiveTurn(_ input: Input) -> EngineFailure? {
        guard let live = liveTurn else { return nil }
        switch input {
        case .captureFailed(let failure) where failure.kind == .fatal: return failure
        case .sttFailed(live.id, let failure) where failure.kind == .fatal: return failure
        default: return nil
        }
    }

    // MARK: - Reduction

    /// Reduces one input against the current phase and returns the effects the session must run.
    ///
    /// Pairs not named in the transition table return no effects and leave the phase untouched: a
    /// stray completion from a turn that no longer exists is normal, not an error.
    public mutating func handle(_ input: Input, policy: SessionPolicy) -> [Effect] {
        switch phase {
        case .idle:
            return handleIdle(input, policy: policy)
        case .capturing(let turn):
            return handleCapturing(input, turn: turn, policy: policy)
        case .transcribing(let turn):
            return handleTranscribing(input, turn: turn, policy: policy)
        }
    }

    private mutating func handleIdle(_ input: Input, policy: SessionPolicy) -> [Effect] {
        switch input {
        case .startTurn(let origin, let transcribe, let sttStreaming):
            return start(origin: origin, transcribe: transcribe, sttStreaming: sttStreaming, policy: policy)

        case .stopTurn, .cancelTurn, .captureFailed, .audio,
            .sttPartial, .sttFinished, .sttFailed, .watchdogFired:
            return []
        }
    }

    private mutating func handleCapturing(_ input: Input, turn: Turn, policy: SessionPolicy) -> [Effect] {
        switch input {
        case .startTurn(let origin, let transcribe, let sttStreaming):
            // Swap, don't drain: the running turn is cancelled outright and the new one starts in
            // the same reduction, so the old turn's late results reduce to nothing by turn guard.
            var effects = cancel(turn, reason: .superseded, capturing: true)
            effects += start(origin: origin, transcribe: transcribe, sttStreaming: sttStreaming, policy: policy)
            return effects

        case .stopTurn:
            return finishCapture(turn, policy: policy)

        case .cancelTurn(let reason):
            return cancel(turn, reason: reason, capturing: true)

        case .captureFailed(let failure):
            return failLiveTurn(failure)

        case .audio(let stats):
            return accumulate(stats, turn: turn, policy: policy)

        case .sttPartial(let id, let result):
            guard id == turn.id else { return [] }
            return [.emit(.sttPartial(turn: id, text: result.text, state: result.state, language: result.language))]

        case .watchdogFired(let watchdog):
            switch watchdog {
            case .maxTake:
                return finishCapture(turn, policy: policy)
            case .sttTimeout:
                return []
            }

        case .sttFinished(let id, let result):
            // Park it; `finishCapture` decides. A non-streaming turn cannot produce one (no engine
            // is running yet), and a capture-only turn has no transcript to deliver.
            guard id == turn.id, turn.sttStreaming, turn.transcribe else { return [] }
            earlyOutcome = EarlyOutcome(turn: id, result: .success(result))
            return []

        case .sttFailed(let id, let failure):
            guard id == turn.id, turn.sttStreaming, turn.transcribe else { return [] }
            guard failure.kind == .fatal else {
                earlyOutcome = EarlyOutcome(turn: id, result: .failure(failure))
                return []
            }
            phase = .idle
            earlyOutcome = nil
            return [
                .stopCapture,
                .cancelWatchdog(.maxTake),
                .emit(.turnFailed(turn: id, failure: failure, timing: Self.unstampedTiming)),
                .emit(.sessionState(.idle)),
            ]
        }
    }

    private mutating func handleTranscribing(_ input: Input, turn: Turn, policy: SessionPolicy) -> [Effect] {
        switch input {
        case .startTurn(let origin, let transcribe, let sttStreaming):
            // Same swap-don't-drain as in capturing: starting a new take while the previous one is
            // still transcribing supersedes it — the in-flight STT is cancelled and its late result
            // reduces to nothing by turn guard. (Matches Viky Voice's shipped hotkey behavior.)
            var effects = cancel(turn, reason: .superseded, capturing: false)
            effects += start(origin: origin, transcribe: transcribe, sttStreaming: sttStreaming, policy: policy)
            return effects

        case .cancelTurn(let reason):
            return cancel(turn, reason: reason, capturing: false)

        case .sttPartial(let id, let result):
            guard id == turn.id else { return [] }
            return [.emit(.sttPartial(turn: id, text: result.text, state: result.state, language: result.language))]

        case .sttFinished(let id, let result):
            guard id == turn.id else { return [] }
            phase = .idle
            return [
                .cancelWatchdog(.sttTimeout),
                .emit(.turnCompleted(turn: id, transcript: result, timing: Self.unstampedTiming)),
                .emit(.sessionState(.idle)),
            ]

        case .sttFailed(let id, let failure):
            guard id == turn.id else { return [] }
            phase = .idle
            return [
                .cancelWatchdog(.sttTimeout),
                .emit(.turnFailed(turn: id, failure: failure, timing: Self.unstampedTiming)),
                .emit(.sessionState(.idle)),
            ]

        case .watchdogFired(let watchdog):
            switch watchdog {
            case .sttTimeout:
                phase = .idle
                return [
                    .cancelSTT(turn: turn.id),
                    .emit(
                        .turnFailed(
                            turn: turn.id,
                            failure: Self.sttTimeoutFailure(
                                policy: policy, audioSeconds: Double(turn.samples) / Self.sampleRate),
                            timing: Self.unstampedTiming
                        )
                    ),
                    .emit(.sessionState(.idle)),
                ]
            case .maxTake:
                return []
            }

        case .stopTurn, .captureFailed, .audio:
            return []
        }
    }

    // MARK: - Transitions

    mutating func failLiveTurn(_ failure: EngineFailure) -> [Effect] {
        let turn: Turn
        var effects: [Effect]
        switch phase {
        case .idle:
            return []
        case .capturing(let live):
            turn = live
            effects = [.stopCapture, .cancelWatchdog(.maxTake)]
            if live.sttStreaming { effects.append(.cancelSTT(turn: live.id)) }
        case .transcribing(let live):
            turn = live
            effects = [.cancelSTT(turn: live.id), .cancelWatchdog(.sttTimeout)]
        }
        phase = .idle
        earlyOutcome = nil
        effects.append(.emit(.turnFailed(turn: turn.id, failure: failure, timing: Self.unstampedTiming)))
        effects.append(.emit(.sessionState(.idle)))
        return effects
    }

    private mutating func start(
        origin: TurnOrigin, transcribe: Bool, sttStreaming: Bool, policy: SessionPolicy
    ) -> [Effect] {
        let turn = Turn(
            id: TurnID(rawValue: nextTurnID),
            origin: origin,
            startedAtSample: clock.samples,
            samples: 0,
            peak: 0,
            sttStreaming: sttStreaming,
            transcribe: transcribe
        )
        nextTurnID += 1
        phase = .capturing(turn)
        lastLevelSample = nil
        earlyOutcome = nil

        var effects: [Effect] = [.startCapture]
        // `maxTakeSeconds == 0` means no cap: skip the watchdog so a long take is not cut at zero.
        if policy.maxTakeSeconds > 0 {
            effects.append(.startWatchdog(.maxTake, seconds: policy.maxTakeSeconds))
        }
        effects.append(.emit(.turnStarted(turn: turn.id, origin: origin)))
        effects.append(.emit(.sessionState(.capturing)))
        if sttStreaming { effects.append(.beginStreamingSTT(turn: turn.id)) }
        return effects
    }

    /// Capture is over: either the take clears the gate and STT begins, or the take is dropped.
    ///
    /// Shared by `stopTurn` and by the two watchdogs that mean "stop now" — the gate applies to all
    /// three, so a max-length take of silence is still discarded rather than transcribed.
    private mutating func finishCapture(_ turn: Turn, policy: SessionPolicy) -> [Effect] {
        var effects: [Effect] = [.stopCapture, .cancelWatchdog(.maxTake)]

        let duration = Double(turn.samples) / Self.sampleRate
        let floor = Self.dbfsToLinear(policy.silenceFloorDBFS)
        let tooShort = duration < policy.minTakeSeconds
        let tooQuiet = turn.peak < floor
        guard !(tooShort || tooQuiet) else {
            phase = .idle
            earlyOutcome = nil
            if turn.sttStreaming { effects.append(.cancelSTT(turn: turn.id)) }
            // `.tooShort` wins when both gates fail, so a take that is both still reports duration.
            let verdict: PolicyVerdict =
                tooShort
                ? .tooShort(seconds: duration, minimum: policy.minTakeSeconds)
                : .tooQuiet(peakDBFS: Self.linearToDBFS(turn.peak), floorDBFS: Double(policy.silenceFloorDBFS))
            effects.append(.emit(.turnCancelled(turn: turn.id, reason: .policy, verdict: verdict)))
            effects.append(.emit(.sessionState(.idle)))
            return effects
        }

        // Capture-only turn: gate passed but no STT was requested. End with an empty transcript and
        // no STT effect — and no `stt` module is required to have reached this point.
        if !turn.transcribe {
            phase = .idle
            effects.append(
                .emit(
                    .turnCompleted(
                        turn: turn.id,
                        transcript: STTResult(text: "", state: .final, language: nil),
                        timing: Self.unstampedTiming
                    )
                )
            )
            effects.append(.emit(.sessionState(.idle)))
            return effects
        }

        if let early = earlyOutcome, early.turn == turn.id {
            earlyOutcome = nil
            phase = .idle
            effects.append(.cancelSTT(turn: turn.id))
            switch early.result {
            case .success(let transcript):
                effects.append(
                    .emit(.turnCompleted(turn: turn.id, transcript: transcript, timing: Self.unstampedTiming)))
            case .failure(let failure):
                effects.append(.emit(.turnFailed(turn: turn.id, failure: failure, timing: Self.unstampedTiming)))
            }
            effects.append(.emit(.sessionState(.idle)))
            return effects
        }

        phase = .transcribing(turn)
        // `sttTimeoutSeconds == 0` means no cap: skip the watchdog. Otherwise it scales with the
        // take's length when the policy sets a span.
        if policy.sttTimeoutSeconds > 0 {
            effects.append(
                .startWatchdog(.sttTimeout, seconds: policy.sttTimeoutSeconds(forAudioSeconds: duration)))
        }
        effects.append(.emit(.sessionState(.transcribing)))
        effects.append(turn.sttStreaming ? .finalizeStreamingSTT(turn: turn.id) : .beginBatchSTT(turn: turn.id))
        return effects
    }

    /// `cancelSTT` goes out unconditionally here, including for a batch turn that never started
    /// one: the session's cancel is idempotent, and a cancel path that reasons about what is
    /// running is a cancel path that eventually gets it wrong.
    private mutating func cancel(_ turn: Turn, reason: CancelReason, capturing: Bool) -> [Effect] {
        phase = .idle
        earlyOutcome = nil
        var effects: [Effect] = []
        if capturing { effects.append(.stopCapture) }
        effects.append(.cancelSTT(turn: turn.id))
        if capturing {
            effects.append(.cancelWatchdog(.maxTake))
        } else {
            effects.append(.cancelWatchdog(.sttTimeout))
        }
        effects.append(.emit(.turnCancelled(turn: turn.id, reason: reason, verdict: nil)))
        effects.append(.emit(.sessionState(.idle)))
        return effects
    }

    /// Folds a chunk's statistics into the turn and meters the level.
    ///
    /// The emitted level is the chunk's own reading, not the accumulated peak: a meter shows what
    /// is happening now, while the accumulated peak exists for the silence gate. Throttling is
    /// measured on the sample clock, so the meter's cadence replays identically.
    private mutating func accumulate(_ stats: ChunkStats, turn: Turn, policy: SessionPolicy) -> [Effect] {
        clock.advance(by: stats.sampleCount)

        var turn = turn
        turn.samples += Int64(stats.sampleCount)
        turn.peak = max(turn.peak, stats.peak)
        phase = .capturing(turn)

        if let last = lastLevelSample,
            Double(clock.samples - last) / Self.sampleRate < policy.levelEventInterval
        {
            return []
        }
        lastLevelSample = clock.samples
        return [.emit(.audioLevel(rms: stats.rms, peak: stats.peak, source: .capture))]
    }

    // MARK: - Helpers

    /// The engine's one audio interchange rate: 16 kHz mono Float32, same as ``SampleClock``.
    private static let sampleRate = SampleClock.sampleRate

    /// Terminal events leave the machine unstamped. Stage milliseconds come from the session's
    /// monotonic clock, which is the only clock that keeps running once capture stops.
    private static let unstampedTiming = TurnTiming()

    /// dBFS → linear amplitude. Computed in `Double` so the platform's `Float` `pow` overload is
    /// not required — Core also compiles on Linux.
    static func dbfsToLinear(_ dbfs: Float) -> Float { Float(pow(10, Double(dbfs) / 20)) }

    /// Linear peak → dBFS, clamped at `1e-7` (≈ -140 dBFS) so a perfectly silent take reports a
    /// finite, comparable number rather than `-infinity`. Foundation-pure.
    static func linearToDBFS(_ peak: Float) -> Double {
        let clamped = max(Double(peak), 1e-7)
        return 20 * log10(clamped)
    }

    /// Names the limit, the value that hit it, and the ask — a bounded wait that fires silently is
    /// indistinguishable from a hang. A scaled watchdog also names the base and span it grew from,
    /// since the effective number alone appears nowhere in the policy.
    private static func sttTimeoutFailure(policy: SessionPolicy, audioSeconds: Double) -> EngineFailure {
        let base = policy.sttTimeoutSeconds
        let span = policy.sttTimeoutAudioSpanSeconds
        let limit =
            span > 0
            ? "\(policy.sttTimeoutSeconds(forAudioSeconds: audioSeconds))s "
                + "(sttTimeoutSeconds=\(base) per \(span) s of audio)"
            : "sttTimeoutSeconds=\(base)s"
        return EngineFailure(
            module: .stt,
            kind: .recoverable,
            code: "stt-timeout",
            message: "STT exceeded \(limit); raise SessionPolicy.sttTimeoutSeconds or use a faster model"
        )
    }
}
