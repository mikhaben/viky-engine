import Foundation

/// The engine's only stateful object: it owns the modules, runs the effects ``TurnMachine`` asks
/// for, and feeds every asynchronous completion back in as an ordinary machine input.
///
/// The split is the whole design. Decisions live in the pure machine, where they are replayable;
/// consequences live here, where they are not. Nothing in this file decides *what* a turn does —
/// it starts microphones, spawns tasks, arms timers, and hands the results back to the reducer.
///
/// **Two clocks.** ``TurnMachine``'s ``SampleClock`` counts audio and freezes the moment capture
/// stops, so it can only measure things that happen while the mic is open. Everything else — the
/// stage timings on terminal events — is measured here with a `ContinuousClock`, which keeps
/// running through transcription. A single-clock design reports zero milliseconds for every stage
/// after capture, which is the bug this split exists to prevent.
public actor EngineSession {

    // MARK: - Stored state

    private let modules: EngineModules
    private var policy: SessionPolicy
    private var machine = TurnMachine()
    private let bus = EventBus()
    private let clock = ContinuousClock()

    /// `closing` stops accepting commands while the terminal events are still going out; `closed`
    /// is after the streams have finished. Both shutdown paths — a clean `shutdown()` and a fatal
    /// failure — pass through the same two steps.
    private enum Lifecycle: Equatable { case running, closing, closed }
    private var lifecycle: Lifecycle = .running
    private var lifecycleEpoch: UInt64 = 0

    /// Collapses repeated `session.state` values: the state vocabulary reports *changes*, and a
    /// second `.idle` in a row tells a consumer nothing while making event transcripts depend on
    /// which internal path happened to end last.
    private var lastSessionState: SessionState?

    /// The reduction baton. `isReducing` stays set across a handoff — see ``apply(_:)``.
    private var isReducing = false
    private var waitingToReduce: [CheckedContinuation<Void, Never>] = []

    // Capture. The generation is the audio-path supersede guard: every consumer task carries the
    // generation it was spawned with, and a chunk whose generation has moved on is dropped before
    // it can pollute the next turn.
    private var captureTask: Task<Void, Never>?
    private var captureGeneration: UInt64 = 0
    internal private(set) var takeSamples: [Float] = []
    /// The most recently completed turn's audio, kept (one turn at a time) when
    /// `policy.retainTakeAudio` is set, so a consumer can fetch it via `takeAudio(for:)`. Nil until
    /// a turn completes; cleared when the next turn starts, so a query for a stale id returns nil.
    private var retainedTake: (turn: TurnID, samples: [Float])?
    private var streamingSTTTurn = false
    /// Wall-clock stall reporter for the transcribing stage; armed only when
    /// `policy.stallReportSeconds > 0`.
    private var stallTask: Task<Void, Never>?
    private var stallEpoch: UInt64 = 0

    // STT. One turn's engine at a time; `sttTurn` is what makes finalize and cancel idempotent and
    // impossible to aim at the wrong turn.
    private var sttTask: Task<Void, Never>?
    private var sttInput: AsyncStream<[Float]>.Continuation?
    private var sttTurn: TurnID?

    /// Schedule-on-entry, cancel-on-exit — keyed, so the machine's `cancelWatchdog` reaches exactly
    /// the timer it named and a leaked timer has nowhere to hide.
    private var watchdogs: [TurnMachine.Watchdog: Task<Void, Never>] = [:]

    private var watchdogGenerations: [TurnMachine.Watchdog: UInt64] = [:]

    /// Sleep hook for watchdog tests. Production uses `Task.sleep`; tests inject an event-driven
    /// waiter so expiry interleavings do not depend on wall-clock timing.
    package var watchdogSleep: @Sendable (Double) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }

    /// Replaces the watchdog sleep for deterministic package tests.
    package func setWatchdogSleep(
        _ sleep: @escaping @Sendable (Double) async throws -> Void
    ) {
        watchdogSleep = sleep
    }

    private var speechNow: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }

    package func setSpeechTimingClock(_ now: @escaping @Sendable () -> ContinuousClock.Instant) {
        speechNow = now
    }

    /// One run of one `speak` request. The epoch is what makes a table entry mean *this* run: a
    /// request id re-issued while its predecessor is still winding down puts a second run under the
    /// same key, and the first one's completion must not be able to take it.
    private struct SpeakRun {
        let epoch: UInt64
        let task: Task<Void, Error>
    }

    /// Speech in flight, keyed by request. Membership in this table *is* the right to emit the
    /// request's one `speech.ended`.
    private var speakRuns: [TTSRequestID: SpeakRun] = [:]
    private var nextSpeakEpoch: UInt64 = 0
    /// Serializes interrupt transitions across actor reentrancy. A stale transition must never
    /// reopen output after a newer interrupt or shutdown has taken ownership.
    private var speakTransitionEpoch: UInt64 = 0
    private var cancelledSpeech: Set<TTSRequestID> = []
    /// Requests waiting their turn behind the one currently playing. FIFO; capped by
    /// ``SessionPolicy/speechQueueLimit``.
    private var speakQueue: [TTSRequest] = []
    private var speakLevelTask: Task<Void, Never>?
    /// Bumped by every start and every stop of playback-level forwarding, so a forwarding task that
    /// outlives its own subscription can only clear the handle it actually owns.
    private var speakLevelGeneration: UInt64 = 0
    private var lastPlaybackLevelEmit: ContinuousClock.Instant?

    /// Forwards `modules.audio.deviceEvents()` as `EngineEvent.inputDeviceEvent`. Started once, in
    /// `init`, and cancelled in `teardown`.
    private var deviceEventTask: Task<Void, Never>?

    // Stage timing. A stage that is still open when a terminal event is stamped is closed at that
    // moment, so a turn that dies mid-STT still reports how long STT had been running.
    private var stageStarts: [Stage: ContinuousClock.Instant] = [:]
    private var stageMillis: [Stage: Double] = [:]

    // MARK: - Lifecycle

    public init(modules: EngineModules, policy: SessionPolicy = SessionPolicy()) throws(EngineFailure) {
        if let violation = policy.invalidField() {
            throw EngineFailure(
                module: .session,
                kind: .recoverable,
                code: "invalid-value",
                message: SessionPolicy.rejectionMessage(for: violation))
        }
        self.modules = modules
        self.policy = policy
        let initEpoch = lifecycleEpoch
        Task { [weak self] in await self?.beginDeviceEvents(epoch: initEpoch) }
    }

    /// Forwards `modules.audio.deviceEvents()` as `EngineEvent/inputDeviceEvent`. The init epoch
    /// prevents a task scheduled after teardown from installing a listener into a closed session.
    private func beginDeviceEvents(epoch: UInt64, after previous: Task<Void, Never>? = nil) {
        guard lifecycle == .running, lifecycleEpoch == epoch else { return }
        guard deviceEventTask == nil else { return }
        guard let audio = modules.audio else { return }
        deviceEventTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            for await event in audio.deviceEvents() {
                guard let self else { return }
                guard await self.lifecycle == .running, await self.lifecycleEpoch == epoch else { return }
                await self.emit(.inputDeviceEvent(event))
            }
        }
    }

    /// A new event stream. Each caller gets an independent, unbounded one, so a slow consumer
    /// cannot shorten anyone else's history.
    ///
    /// Subscribe before sending the first command: events are not replayed, and a subscription
    /// opened after a command has been handled has already missed it.
    public func events() -> AsyncStream<EngineEvent> { bus.subscribe() }

    public func send(_ command: EngineCommand) async {
        guard lifecycle == .running else { return }

        switch command {
        case .configure(let policy):
            if let violation = policy.invalidField() {
                emit(
                    .engineError(
                        failure: EngineFailure(
                            module: .session,
                            kind: .recoverable,
                            code: "invalid-value",
                            message: SessionPolicy.rejectionMessage(for: violation)
                        )
                    )
                )
                return
            }
            self.policy = policy
        case .startTurn(let origin, let transcribe):
            await startTurn(origin: origin, transcribe: transcribe)
        case .stopTurn:
            await apply(.stopTurn)
        case .cancelTurn(let reason):
            await apply(.cancelTurn(reason: reason))
        case .speak(let text, let voice, let request, let mode):
            await speak(text: text, voice: voice, request: request, mode: mode)
        case .cancelSpeech(let request):
            await cancelSpeech(request)
        case .setInputDevice(let selection):
            await setInputDevice(selection)
        }
    }

    /// Returns the captured audio of a completed turn, when ``SessionPolicy/retainTakeAudio`` was
    /// set. The most recent terminal turn is served; a `turn` id from any earlier turn returns nil,
    /// as does any turn before retention was enabled or after the next turn has replaced it.
    public func takeAudio(for turn: TurnID) async -> [Float]? {
        retainedTake?.turn == turn ? retainedTake?.samples : nil
    }

    /// Feeds externally produced 16 kHz mono samples into the capture stream.
    ///
    /// In-process only — deliberately not a wire command. A remote consumer with audio to send
    /// should be sending it down an audio path, not smuggling PCM through the control channel.
    public func pushAudio(_ samples: [Float]) async {
        guard lifecycle == .running else { return }
        guard let audio = modules.audio else {
            emit(.capabilityMissing(module: .audioInput, command: "pushAudio"))
            return
        }
        guard await audio.push(samples) else {
            emit(
                .engineError(
                    failure: EngineFailure(
                        module: .audioInput,
                        kind: .recoverable,
                        code: "push-rejected",
                        message: "this AudioInput owns real hardware and does not accept pushed samples"
                    )
                )
            )
            return
        }
    }

    /// The input devices the assembled ``AudioInput`` can see.
    ///
    /// Returns rather than emits: this answers a question the caller asked, so it belongs in the
    /// reply, not in a stream every other subscriber also has to filter.
    public func inputDevices() async -> Result<[AudioDevice], EngineFailure> {
        guard let audio = modules.audio else {
            return .failure(
                EngineFailure(
                    module: .audioInput,
                    kind: .recoverable,
                    code: "no-audio-input",
                    message: "no AudioInput module is assembled; set EngineModules.audio to enumerate devices"
                )
            )
        }
        do {
            return .success(try await audio.devices())
        } catch {
            return .failure(error)
        }
    }

    /// Ends the session: a live turn is cancelled *through the machine* so it still gets its one
    /// terminal event, speech in flight ends as cancelled, tasks are torn down, streams finish.
    /// Idempotent.
    public func shutdown() async {
        guard beginClosing() else { return }
        speakTransitionEpoch &+= 1

        // Driving the cancel through the machine rather than just dropping everything is what
        // preserves the exactly-one-terminal-per-turn guarantee at the worst possible moment.
        let hadTurn = machine.phase != .idle
        if hadTurn { await apply(.cancelTurn(reason: .user)) }

        await drainSpeechForTeardown()

        await teardown()
        emit(.sessionState(.idle))
        lifecycle = .closed
        bus.finishAll()
    }

    // MARK: - Commands

    private func startTurn(origin: TurnOrigin, transcribe: Bool) async {
        // STT is only required when transcribing; capture needs a microphone regardless of intent.
        // The order matters — STT is the capability a caller is most likely to have forgotten, so
        // when a transcribing turn is missing both, STT is reported first (then audio). A
        // `transcribe: false` turn skips the STT check entirely and only needs the microphone.
        let sttStreaming = transcribe ? (modules.stt?.capabilities.streaming ?? false) : false
        if transcribe, modules.stt == nil {
            emit(.capabilityMissing(module: .stt, command: CommandType.startTurn.rawValue))
            return
        }
        guard modules.audio != nil else {
            emit(.capabilityMissing(module: .audioInput, command: CommandType.startTurn.rawValue))
            return
        }
        await apply(.startTurn(origin: origin, transcribe: transcribe, sttStreaming: sttStreaming))
    }

    private func setInputDevice(_ selection: AudioDeviceSelection) async {
        guard let audio = modules.audio else {
            emit(.capabilityMissing(module: .audioInput, command: CommandType.setInputDevice.rawValue))
            return
        }
        await audio.setPreferredDevice(selection)
    }

    private func speak(
        text: String, voice: String?, request: TTSRequestID, mode: SpeakMode = .interrupt
    ) async {
        guard let tts = modules.tts else {
            emit(.capabilityMissing(module: .tts, command: CommandType.speak.rawValue))
            return
        }
        guard modules.audioOutput != nil else {
            emit(.capabilityMissing(module: .audioOutput, command: CommandType.speak.rawValue))
            return
        }

        // A request id already live or already waiting in the queue is a programming error, not a
        // second utterance: refuse it with a named code rather than letting two runs share a key.
        if speakRuns[request] != nil || speakQueue.contains(where: { $0.id == request }) {
            emit(
                .engineError(
                    failure: EngineFailure(
                        module: .tts, kind: .recoverable, code: "speech-request-duplicate",
                        message: "speak request '\(request.rawValue)' is already live or queued"
                    )
                )
            )
            return
        }

        let spokenText = policy.sanitizeSpokenText ? TTSTextSanitizer.sanitize(text) : text
        let requestObj = TTSRequest(id: request, text: spokenText, voice: voice)

        switch mode {
        case .interrupt:
            // Drop everything waiting first, then cancel the active run. Its own completion flushes
            // the open utterance to a close before the new one opens, so a parked finish cannot land
            // inside the successor's utterance. Interrupt clears the queue — the displaced requests
            // each get exactly one terminal, with no `speech.started`.
            speakTransitionEpoch &+= 1
            let transitionEpoch = speakTransitionEpoch
            for queued in speakQueue { terminateQueued(queued.id, reason: .cancelled) }
            speakQueue.removeAll()
            for (id, run) in speakRuns {
                cancelledSpeech.insert(id)
                await modules.tts?.cancel(id)
                run.task.cancel()
                try? await run.task.value
                guard lifecycle == .running, transitionEpoch == speakTransitionEpoch else {
                    terminateQueued(requestObj.id, reason: .cancelled)
                    return
                }
            }
            guard lifecycle == .running, transitionEpoch == speakTransitionEpoch else {
                terminateQueued(requestObj.id, reason: .cancelled)
                return
            }
            beginSpeak(requestObj, engine: tts)
        case .enqueue:
            // Over cap: refuse with a named code and no `speech.started`, so the refused request is
            // never mistaken for one about to play. The failed `speech.ended` gives the refused
            // request its terminal, so a client tracking it by id can let it go.
            if speakQueue.count >= policy.speechQueueLimit {
                let failure = EngineFailure(
                    module: .tts, kind: .recoverable, code: "speech-queue-full",
                    message: "speak queue is full (limit \(policy.speechQueueLimit)); "
                        + "request '\(request.rawValue)' refused"
                )
                emit(.engineError(failure: failure))
                terminateQueued(request, reason: .failed(failure: failure))
                return
            }
            speakQueue.append(requestObj)
            // If nothing is playing, this queued request is immediately the head.
            if speakRuns.isEmpty, let tts = modules.tts {
                beginSpeak(speakQueue.removeFirst(), engine: tts)
            }
        }
    }

    /// Installs the run, emits the pairing `speech.started` (queue head reached == synthesis begins),
    /// starts playback-level forwarding, and runs the synthesis-to-output pipeline.
    private func beginSpeak(_ request: TTSRequest, engine: any TTSEngine) {
        nextSpeakEpoch += 1
        let epoch = nextSpeakEpoch
        cancelledSpeech.remove(request.id)
        speakRuns[request.id] = SpeakRun(
            epoch: epoch,
            task: Task<Void, Error> { [weak self] in
                await self?.runSpeak(request, engine: engine, epoch: epoch)
            }
        )
        emitDerivedSessionState()
        emit(.speechStarted(request: request.id, voice: request.voice))
        beginLevelForwarding()
    }

    /// A queued-but-never-started request ends with a terminal `speech.ended` and no
    /// `speech.started` — it never reached the head.
    private func terminateQueued(_ request: TTSRequestID, reason: SpeechEndReason) {
        emit(.speechEnded(request: request, reason: reason, playedSeconds: 0, timing: TurnTiming()))
    }

    private func cancelSpeech(_ request: TTSRequestID) async {
        if let run = speakRuns[request] {
            cancelledSpeech.insert(request)
            await modules.tts?.cancel(request)
            run.task.cancel()
            // The run flushes itself to completion and emits its own terminal; awaiting that keeps
            // `interrupt`'s ordering guarantee for the cancel path too.
            try? await run.task.value
            return
        }
        if let index = speakQueue.firstIndex(where: { $0.id == request }) {
            speakQueue.remove(at: index)
            terminateQueued(request, reason: .cancelled)
        }
    }

    // MARK: - Reduction

    /// Reductions run one at a time, in the order they arrived.
    ///
    /// ``TurnMachine/handle(_:policy:)`` advances the phase the instant it returns, but the effects
    /// it returned are performed across suspensions — a microphone opening, a capture graph coming
    /// down. An input reduced inside one of those windows reduces against a machine that has already
    /// moved on, and its effects go out *in front of* the ones still running: a consumer told a turn
    /// was cancelled before it was told the turn existed, and two capture graphs open for one live
    /// turn. That window is exactly as wide as the microphone takes to open, which is how wide a
    /// second hotkey press is.
    ///
    /// `apply` returns only once its own reduction is finished, which is what `shutdown()` relies on
    /// when it drives a final cancel through the machine.
    private func apply(_ input: TurnMachine.Input, onlyIf isCurrent: () -> Bool = { true }) async {
        await acquireReduction()

        // A session whose streams have already finished performs no more effects. An input can be
        // queued behind a reduction that ends the session — a fatal failure tears down from inside
        // one — and reducing it afterwards would reopen the microphone on a session nobody is
        // listening to any more. The baton is still passed on, so nothing is left waiting.
        if lifecycle != .closed, isCurrent() { await reduce(input) }

        releaseReduction()
    }

    private func acquireReduction() async {
        if isReducing {
            // Resumed holding the turn: the reduction ahead hands it over rather than clearing the
            // flag, so nothing that arrives in between can slip in front.
            await withCheckedContinuation { waitingToReduce.append($0) }
        } else {
            isReducing = true
        }
    }

    private func releaseReduction() {
        if waitingToReduce.isEmpty {
            isReducing = false
        } else {
            waitingToReduce.removeFirst().resume()
        }
    }

    /// One reduction, without the queue. Only ``apply(_:)`` and the follow-up path in ``run(_:)``
    /// call this — the latter is already inside a reduction and must not queue behind itself.
    private func reduce(_ input: TurnMachine.Input) async {
        let fatal = machine.fatalFailureEndingLiveTurn(input)
        await run(machine.handle(input, policy: policy))
        if let fatal { await enterFatal(fatal) }
    }

    /// Performs one reduction's effects in order.
    ///
    /// Effects that produce a new input (a capture that refused to start) queue it instead of
    /// reducing immediately: the rest of this list still has to run, or a consumer would see
    /// `turn.failed` for a turn it was never told had started.
    private func run(_ effects: [TurnMachine.Effect]) async {
        var followUps: [TurnMachine.Input] = []

        for effect in effects {
            switch effect {
            case .startCapture:
                if let failure = await startCapture() { followUps.append(.captureFailed(failure)) }
            case .stopCapture:
                await stopCapture()
            case .beginBatchSTT(let turn):
                beginBatchSTT(turn: turn)
            case .beginStreamingSTT(let turn):
                beginStreamingSTT(turn: turn)
            case .finalizeStreamingSTT(let turn):
                finalizeStreamingSTT(turn: turn)
            case .cancelSTT(let turn):
                cancelSTT(turn: turn)
            case .emit(let event):
                if policy.retainTakeAudio {
                    switch event {
                    case .turnCompleted, .turnFailed, .turnCancelled:
                        retainTerminal(event)
                    default: break
                    }
                }
                if case .sessionState(.idle) = event { stopStall() }
                if case .sessionState = event, !speakRuns.isEmpty || !speakQueue.isEmpty {
                    emitDerivedSessionState()
                } else {
                    emit(event)
                }
            case .startWatchdog(let watchdog, let seconds):
                startWatchdog(watchdog, seconds: seconds)
            case .cancelWatchdog(let watchdog):
                cancelWatchdog(watchdog)
            }
        }

        for input in followUps { await reduce(input) }
    }

    // MARK: - Capture

    /// Opens the input and spawns the generation-tagged consumer. Returns the failure to feed back
    /// as `captureFailed` rather than throwing it: a mic that will not open must end the turn, and
    /// the machine is the only thing allowed to decide what ending a turn looks like.
    private func startCapture() async -> EngineFailure? {
        stageStarts = [:]
        stageMillis = [:]
        stageStarts[.capture] = clock.now
        takeSamples.removeAll()
        retainedTake = nil
        stopStall()
        streamingSTTTurn = false

        guard let audio = modules.audio else {
            return EngineFailure(
                module: .audioInput,
                kind: .recoverable,
                code: "no-audio-input",
                message: "no AudioInput module is assembled; set EngineModules.audio to capture"
            )
        }

        captureGeneration &+= 1
        let generation = captureGeneration
        do {
            let chunks = try await audio.start()
            let previous = deviceEventTask
            previous?.cancel()
            deviceEventTask = nil
            beginDeviceEvents(epoch: lifecycleEpoch, after: previous)
            captureTask = Task { [weak self] in
                for await chunk in chunks {
                    guard let self else { break }
                    await self.consume(chunk, generation: generation)
                }
                // The chunk stream finished on its own — an input that died mid-turn (device gone,
                // graph rebuild exhausted). A turn left "capturing" nothing would record silence
                // until a watchdog guessed; failing it through the machine names what happened.
                guard let self, !Task.isCancelled else { return }
                await self.captureStreamEnded(generation)
            }
            return nil
        } catch {
            return error
        }
    }

    /// The stream-finished path above, generation-guarded on the actor: a stream that ends because
    /// `stopCapture` closed it belongs to a generation that has already moved on and reduces to
    /// nothing here.
    private func captureStreamEnded(_ generation: UInt64) async {
        guard generation == captureGeneration else { return }
        await apply(.captureFailed(.captureStreamEnded))
    }

    private func stopCapture() async {
        if let started = stageStarts[.capture] {
            stageMillis[.capture] = durationMilliseconds(clock.now - started)
        }
        // Bumped here, not only at the next start: anything still in flight from this take belongs
        // to a turn that is over.
        captureGeneration &+= 1
        captureTask?.cancel()
        captureTask = nil
        await modules.audio?.stop()
    }

    /// The audio path: statistics to the machine, raw samples to whatever needs them, signals from
    /// capture. Chunks from a superseded turn are dropped before any of that.
    private func consume(_ chunk: AudioChunk, generation: UInt64) async {
        guard generation == captureGeneration else { return }

        sttInput?.yield(chunk.samples)
        // Batch STT always needs the samples; a streaming turn accumulates them only when retention
        // is on (Phase 6's streaming model depends on this path being live).
        if !streamingSTTTurn || policy.retainTakeAudio {
            takeSamples.append(contentsOf: chunk.samples)
        }
        await apply(.audio(Self.stats(of: chunk)))
    }

    private static func stats(of chunk: AudioChunk) -> ChunkStats {
        var peak: Float = 0
        var sumOfSquares: Float = 0
        for sample in chunk.samples {
            peak = max(peak, abs(sample))
            sumOfSquares += sample * sample
        }
        let rms = chunk.samples.isEmpty ? 0 : (sumOfSquares / Float(chunk.samples.count)).squareRoot()
        return ChunkStats(sampleCount: chunk.samples.count, rms: rms, peak: peak)
    }

    // MARK: - Speech to text

    private func beginBatchSTT(turn: TurnID) {
        guard let stt = modules.stt else { return }
        streamingSTTTurn = false
        stageStarts[.stt] = clock.now
        sttTurn = turn
        let samples = takeSamples
        sttTask = Task { [weak self] in
            await self?.consumeSTT(stt.transcribe(.samples(samples, sampleRate: Self.sampleRate)), turn: turn)
        }
        startStall(turn: turn)
    }

    private func beginStreamingSTT(turn: TurnID) {
        guard let stt = modules.stt else { return }
        streamingSTTTurn = true
        stageStarts[.stt] = clock.now
        sttTurn = turn
        let (samples, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .unbounded)
        sttInput = continuation
        sttTask = Task { [weak self] in
            await self?.consumeSTT(stt.transcribe(.stream(samples, sampleRate: Self.sampleRate)), turn: turn)
        }
        startStall(turn: turn)
    }

    /// Closing the input stream is what tells a streaming engine the utterance is over; its final
    /// result arrives on the same results stream the task is already reading.
    private func finalizeStreamingSTT(turn: TurnID) {
        guard sttTurn == turn else { return }
        sttInput?.finish()
        sttInput = nil
    }

    // MARK: - Stall reporting and take retention

    /// Arms the wall-clock stall reporter for the transcribing stage of `turn`. The reporter emits
    /// `turn.progress` every `stallReportSeconds` until cancelled. No-op when reporting is disabled.
    private func startStall(turn: TurnID) {
        stopStall()
        guard policy.stallReportSeconds > 0 else { return }
        stallEpoch &+= 1
        let epoch = stallEpoch
        let interval = policy.stallReportSeconds
        let startedAt = clock.now
        stallTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                await self.emitStallIfCurrent(turn: turn, epoch: epoch, startedAt: startedAt)
            }
        }
    }

    private func emitStallIfCurrent(
        turn: TurnID, epoch: UInt64, startedAt: ContinuousClock.Instant
    ) {
        guard lifecycle == .running, epoch == stallEpoch,
            case .transcribing(let current) = machine.phase, current.id == turn
        else { return }
        emit(
            .turnProgress(
                turn: turn, stage: .stt,
                elapsedSeconds: Self.seconds(clock.now - startedAt)))
    }

    private func stopStall() {
        stallEpoch &+= 1
        stallTask?.cancel()
        stallTask = nil
    }

    /// Snapshots the live `takeSamples` under the terminal turn, so `takeAudio(for:)` can serve it
    /// until the next turn starts.
    private func retainTerminal(_ event: EngineEvent) {
        let turn: TurnID
        switch event {
        case .turnCompleted(let t, _, _): turn = t
        case .turnFailed(let t, _, _): turn = t
        case .turnCancelled(let t, _, _): turn = t
        default: return
        }
        retainedTake = (turn: turn, samples: takeSamples)
    }

    /// Idempotent, and aimed by turn id: the machine emits this for batch turns that never opened
    /// an engine, and a cancel that reasons about what is running is a cancel that eventually gets
    /// it wrong.
    private func cancelSTT(turn: TurnID) {
        guard sttTurn == turn else { return }
        sttInput?.finish()
        sttInput = nil
        sttTask?.cancel()
        sttTask = nil
        sttTurn = nil
        streamingSTTTurn = false
    }

    private func consumeSTT(_ results: AsyncThrowingStream<STTResult, Error>, turn: TurnID) async {
        var final: STTResult?
        do {
            for try await result in results {
                if Task.isCancelled { return }
                if result.state == .final {
                    final = result
                } else {
                    await apply(.sttPartial(turn: turn, result))
                }
            }
        } catch {
            if Task.isCancelled { return }
            let failure: EngineFailure =
                error is CancellationError ? .sttCancelledByProvider : EngineFailure.wrapping(error, module: .stt)
            await completeSTT(turn: turn, with: .failure(failure))
            return
        }

        if Task.isCancelled { return }
        guard let final else {
            // A results stream that ends without a final result is an adapter bug, and a silent one
            // would look exactly like a hang. Name it instead.
            await completeSTT(turn: turn, with: .failure(.sttWithoutFinal))
            return
        }
        await completeSTT(turn: turn, with: .success(final))
    }

    private func completeSTT(turn: TurnID, with outcome: Result<STTResult, EngineFailure>) async {
        switch outcome {
        case .success(let result):
            await apply(.sttFinished(turn: turn, result))
        case .failure(let failure):
            await apply(.sttFailed(turn: turn, failure))
        }
    }

    // MARK: - Watchdogs

    private func startWatchdog(_ watchdog: TurnMachine.Watchdog, seconds: Double) {
        // Duration.seconds traps between roughly 1.7e20 and 1.8e20 seconds. The admitted upper
        // bound is 1e8 seconds (about 3.2 years, semantically "never fires"), and zero remains
        // valid because it preserves the existing fire-immediately behavior.
        guard seconds.isFinite, seconds >= 0, seconds <= 100_000_000 else { return }
        watchdogs[watchdog]?.cancel()
        watchdogGenerations[watchdog, default: 0] &+= 1
        let generation = watchdogGenerations[watchdog]!
        watchdogs[watchdog] = Task { [weak self] in
            try? await self?.watchdogSleep(seconds)
            guard !Task.isCancelled else { return }
            await self?.watchdogExpired(watchdog, generation: generation)
        }
    }

    private func watchdogExpired(_ watchdog: TurnMachine.Watchdog, generation: UInt64) async {
        await apply(.watchdogFired(watchdog), onlyIf: { watchdogGenerations[watchdog] == generation })
    }

    private func cancelWatchdog(_ watchdog: TurnMachine.Watchdog) {
        watchdogGenerations[watchdog, default: 0] &+= 1
        watchdogs.removeValue(forKey: watchdog)?.cancel()
    }

    // MARK: - Speech synthesis

    private func runSpeak(_ request: TTSRequest, engine: any TTSEngine, epoch: UInt64) async {
        guard let output = modules.audioOutput else {
            completeSpeak(
                request.id, epoch: epoch,
                reason: .failed(
                    failure: EngineFailure(
                        module: .audioOutput, kind: .recoverable, code: "no-audio-output",
                        message: "audio output module disappeared mid-utterance"
                    )
                ),
                playedSeconds: 0, timing: TurnTiming()
            )
            return
        }

        var reason = SpeechEndReason.finished
        var playedSeconds = 0.0
        var timing = TurnTiming()
        var synthesisFailure: EngineFailure?
        var didFlush = false

        let now = speechNow
        let ttsStart = now()
        var ttsFirstChunk: Double?
        var ttsEnd: ContinuousClock.Instant?
        var playbackStart: ContinuousClock.Instant?
        var began = false

        do {
            for try await chunk in engine.synthesize(request) {
                if Task.isCancelled { break }
                if !began {
                    try await output.beginUtterance(sampleRate: Double(chunk.sampleRate))
                    began = true
                    playbackStart = now()
                    ttsFirstChunk = durationMilliseconds(now() - ttsStart)
                }
                try await output.enqueue(chunk.samples, sampleRate: Double(chunk.sampleRate))
            }
            ttsEnd = now()
            if !Task.isCancelled, began {
                let outcome = try await output.finishUtterance()
                switch outcome {
                case .rendered(let seconds), .superseded(let seconds):
                    playedSeconds = seconds
                }
            }
        } catch is CancellationError {
            // The loop already broke on cancel; outcome is resolved below.
        } catch {
            let failure = EngineFailure.wrapping(error, module: .tts)
            synthesisFailure = failure
            reason = .failed(failure: failure)
            if began {
                playedSeconds = await output.flush()
                await output.stop()
                didFlush = true
            }
        }

        if Task.isCancelled || cancelledSpeech.contains(request.id) {
            // Flush the partial utterance so the output device is released and we learn the played
            // prefix. An `audio-output-no-utterance` from the output resolves to `.cancelled` here,
            // never to `.failed`.
            if began, !didFlush { playedSeconds = await output.flush() }
            reason = .cancelled
        } else if !began, synthesisFailure == nil {
            reason = .failed(
                failure: EngineFailure(
                    module: .audioOutput, kind: .recoverable, code: "audio-output-no-utterance",
                    message: "the utterance produced no audio to play"
                )
            )
        }

        if let ttsFirstChunk { timing.millis[.ttsFirstChunk] = ttsFirstChunk }
        timing.millis[.tts] = durationMilliseconds((ttsEnd ?? now()) - ttsStart)
        if let playbackStart { timing.millis[.playback] = durationMilliseconds(now() - playbackStart) }

        let endedCurrentRun = completeSpeak(
            request.id, epoch: epoch, reason: reason, playedSeconds: playedSeconds, timing: timing)
        if endedCurrentRun, let failure = reason.fatalFailure { await enterFatalFromSpeech(failure) }
    }

    /// Emits the request's single `speech.ended`.
    ///
    /// Exactly-once is enforced by table ownership rather than by a flag: the task's completion, a
    /// cancel that beat it, a superseding request, and `shutdown()` all race to remove the entry,
    /// and only the one that finds it there emits. The epoch is what keeps "the entry" meaning the
    /// run that is asking — a superseded run finishes *after* its replacement is already installed
    /// under the same key, and without it that run's completion would end a request that had only
    /// just started, leaving the live one with no terminal and nothing able to cancel it.
    @discardableResult
    private func completeSpeak(
        _ request: TTSRequestID, epoch: UInt64, reason: SpeechEndReason,
        playedSeconds: Double, timing: TurnTiming
    ) -> Bool {
        guard speakRuns[request]?.epoch == epoch else { return false }
        speakRuns.removeValue(forKey: request)
        cancelledSpeech.remove(request)
        emit(.speechEnded(request: request, reason: reason, playedSeconds: playedSeconds, timing: timing))

        // Pull the next queued request onto the head and start it, if anything is waiting.
        if lifecycle == .running, reason.fatalFailure == nil, let next = speakQueue.first {
            speakQueue.removeFirst()
            if let tts = modules.tts { beginSpeak(next, engine: tts) }
        }

        if speakRuns.isEmpty, speakQueue.isEmpty {
            if lifecycle == .running { emitDerivedSessionState() }
            stopLevelForwarding()
        }
        return true
    }

    // MARK: - Playback level forwarding

    /// (Re)opens the one playback-level subscription, once per utterance that reaches the head.
    ///
    /// Resubscribing rather than reusing is what keeps a failed utterance from silencing the meter
    /// for the rest of the session: `runSpeak`'s error path calls `output.stop()`, which finishes
    /// the level stream, and a *finished* task is not a `nil` one — a "start it only if the handle
    /// is nil" guard would be a no-op for every later request. The output's contract allows this: a
    /// second `levelEvents()` call supersedes the first, so there is still exactly one subscriber.
    ///
    /// The subscription is taken here, on the actor, rather than inside the task: a forwarder that
    /// has not been scheduled yet would otherwise be able to steal the live subscription out from
    /// under its replacement.
    private func beginLevelForwarding() {
        guard let output = modules.audioOutput else { return }
        speakLevelTask?.cancel()
        speakLevelGeneration &+= 1
        let generation = speakLevelGeneration
        lastPlaybackLevelEmit = nil
        let stream = output.levelEvents()
        speakLevelTask = Task { [weak self] in
            for await sample in stream {
                guard !Task.isCancelled else { break }
                await self?.emitPlaybackLevel(sample, generation: generation)
            }
            await self?.clearLevelForwarding(generation: generation)
        }
    }

    /// Releases the forwarding handle when the task that owns it ends. A newer generation means a
    /// later request (or teardown) already replaced the subscription, so the handle is not ours.
    private func clearLevelForwarding(generation: UInt64) {
        guard generation == speakLevelGeneration else { return }
        speakLevelTask = nil
        lastPlaybackLevelEmit = nil
    }

    /// A sample from a superseded subscription describes an utterance that has already ended, so it
    /// is dropped — and in particular it must not move the throttle stamp, or the successor's first
    /// real level would be swallowed by it.
    private func emitPlaybackLevel(_ sample: AudioLevelSample, generation: UInt64) {
        guard generation == speakLevelGeneration else { return }
        let now = clock.now
        if let last = lastPlaybackLevelEmit, now - last < .seconds(policy.levelEventInterval) { return }
        lastPlaybackLevelEmit = now
        emit(.audioLevel(rms: sample.rms, peak: sample.peak, source: .playback))
    }

    private func stopLevelForwarding() {
        speakLevelGeneration &+= 1
        speakLevelTask?.cancel()
        speakLevelTask = nil
        lastPlaybackLevelEmit = nil
    }

    // MARK: - Session state and emission

    /// Session chrome is derived from both machines. Speech ownership wins while any request is
    /// active or queued; otherwise the turn machine owns the state. This prevents a turn's idle
    /// event from hiding active speech and lets a speech terminal restore capturing/transcribing.
    private func emitDerivedSessionState() {
        if !speakRuns.isEmpty || !speakQueue.isEmpty {
            emit(.sessionState(.speaking))
            return
        }
        switch machine.phase {
        case .idle: emit(.sessionState(.idle))
        case .capturing: emit(.sessionState(.capturing))
        case .transcribing: emit(.sessionState(.transcribing))
        }
    }

    private func emit(_ event: EngineEvent) {
        guard lifecycle != .closed else { return }
        if case .sessionState(let state) = event {
            guard state != lastSessionState else { return }
            lastSessionState = state
        }
        bus.emit(stamped(event))
    }

    /// Terminal turn events leave the machine with an empty ``TurnTiming`` — the machine has no
    /// clock that survives the end of capture. This is where the budget breakdown is attached.
    private func stamped(_ event: EngineEvent) -> EngineEvent {
        switch event {
        case .turnCompleted(let turn, let transcript, _):
            return .turnCompleted(turn: turn, transcript: transcript, timing: currentTiming())
        case .turnFailed(let turn, let failure, _):
            return .turnFailed(turn: turn, failure: failure, timing: currentTiming())
        default:
            return event
        }
    }

    /// Any stage still open is closed at this instant, so a turn that died mid-STT still reports
    /// how long STT had been running rather than omitting the stage that explains the delay.
    private func currentTiming() -> TurnTiming {
        var millis = stageMillis
        let now = clock.now
        for (stage, started) in stageStarts where millis[stage] == nil {
            millis[stage] = durationMilliseconds(now - started)
        }
        var timing = TurnTiming()
        timing.millis = millis
        return timing
    }

    // MARK: - Teardown

    /// Fatal means the session cannot continue: the failure is reported, the state moves to
    /// `.error`, and every stream ends. Recoverable failures never come through here.
    private func enterFatal(_ failure: EngineFailure) async {
        guard beginClosing() else { return }
        await closeAfterFatal(failure)
    }

    private func enterFatalFromSpeech(_ failure: EngineFailure) async {
        guard beginClosing() else { return }
        await acquireReduction()
        await run(machine.failLiveTurn(failure))
        await closeAfterFatal(failure)
        releaseReduction()
    }

    private func beginClosing() -> Bool {
        guard lifecycle == .running else { return false }
        lifecycle = .closing
        lifecycleEpoch &+= 1
        return true
    }

    private func closeAfterFatal(_ failure: EngineFailure) async {
        emit(.engineError(failure: failure))
        emit(.sessionState(.error))
        await drainSpeechForTeardown()
        await teardown()
        lifecycle = .closed
        bus.finishAll()
    }

    /// Ends every accepted speech request before teardown drops module ownership. The adapter cancel
    /// is explicit because task cancellation alone cannot stop a synthesizer that owns its resources.
    private func drainSpeechForTeardown() async {
        let queuedRequests = speakQueue
        for queued in queuedRequests {
            await modules.tts?.cancel(queued.id)
            terminateQueued(queued.id, reason: .cancelled)
        }
        speakQueue.removeAll()
        let runs = Array(speakRuns)
        for (id, run) in runs {
            cancelledSpeech.insert(id)
            await modules.tts?.cancel(id)
            run.task.cancel()
        }
        for (_, run) in runs { try? await run.task.value }

        // A misbehaving adapter can still leave its run table behind. Claim and emit the terminal
        // here so fatal teardown cannot strand an accepted request without `speech.ended`.
        for (id, _) in Array(speakRuns) {
            speakRuns.removeValue(forKey: id)
            cancelledSpeech.remove(id)
            emit(
                .speechEnded(
                    request: id, reason: .cancelled, playedSeconds: 0, timing: TurnTiming()))
        }
    }

    private func teardown() async {
        for watchdog in Array(watchdogs.keys) { cancelWatchdog(watchdog) }
        watchdogs.removeAll()
        stopStall()

        sttInput?.finish()
        sttInput = nil
        sttTask?.cancel()
        sttTask = nil
        sttTurn = nil
        streamingSTTTurn = false

        for (_, run) in speakRuns { run.task.cancel() }
        speakRuns.removeAll()
        speakQueue.removeAll()

        deviceEventTask?.cancel()
        deviceEventTask = nil
        stopLevelForwarding()
        await modules.audioOutput?.stop()

        captureTask?.cancel()
        captureTask = nil
        captureGeneration &+= 1
        await modules.audio?.stop()
        takeSamples.removeAll()
    }

    // MARK: - Helpers

    /// The engine's one audio interchange rate.
    private static let sampleRate = SampleClock.sampleRate

    private static func seconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) + Double(attoseconds) / 1_000_000_000_000_000_000
    }
}

/// Converts a Swift duration to the millisecond scalar used by Core and server wire timestamps.
package func durationMilliseconds(_ duration: Duration) -> Double {
    let (seconds, attoseconds) = duration.components
    return Double(seconds) * 1_000 + Double(attoseconds) / 1_000_000_000_000_000
}
