import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization
import VikyEngineAppleSupport
import VikyEngineCore

/// Adds non-negative frame counts without trapping at `Int.max`.
func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
    guard rhs > 0 else { return lhs }
    guard lhs <= Int.max - rhs else { return Int.max }
    return lhs + rhs
}

/// Owns the non-realtime level drain. The render callback only stores the latest sample.
private final class PlaybackLevelSubscription: @unchecked Sendable {
    let slot: PlaybackLevelSlot
    private let continuation: AsyncStream<AudioLevelSample>.Continuation
    private let task: Task<Void, Never>
    private let stopped = Mutex(false)

    init(continuation: AsyncStream<AudioLevelSample>.Continuation) {
        let slot = PlaybackLevelSlot()
        self.slot = slot
        self.continuation = continuation
        self.task = Task {
            while !Task.isCancelled {
                // Drain at 30 Hz: the remediation contract requires a non-realtime latest-sample
                // drain rather than render-callback cadence.
                do { try await Task.sleep(for: .seconds(1.0 / 30.0)) } catch { return }
                if let sample = slot.load() { continuation.yield(sample) }
            }
        }
        continuation.onTermination = { [weak self] _ in self?.stop() }
    }

    func stop() {
        let shouldStop = stopped.withLock { stopped -> Bool in
            guard !stopped else { return false }
            stopped = true
            return true
        }
        guard shouldStop else { return }
        task.cancel()
        continuation.finish()
    }
}

/// The lock-guarded playback state machine shared by the plain output and the VPIO duplex.
///
/// The engine is deliberately not an actor. `AVAudioPlayerNode` completion blocks are unannotated
/// Objective-C callbacks that run on an audio-owned queue; explicit `@Sendable` blocks and one
/// non-recursive lock keep those callbacks honest under Swift 6. Continuations are always removed
/// while holding `state` and resumed only after the lock is released. No method parks an await while
/// holding the lock.
package final class PlaybackCore: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        let engine: AVAudioEngine
        var selection: AudioDeviceSelection = .systemDefault
        var playerNode: AVAudioPlayerNode?
        var mixerNode: AVAudioMixerNode?
        var connectedRate: Double?
        var outputFormat: AVAudioFormat?
        var graphBuilt = false
        var needsGraphRebuild = false
        var configObserver: ObserverToken?

        var utteranceRate: Double?
        var assembler: UtteranceAssembler?
        var scheduledFrames = 0
        var playerStarted = false
        var runToken: UInt64 = 0
        var finishContinuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?
        /// Cancellation can arrive between the handler's registration and continuation parking.
        /// Keep the played prefix so that the operation still resolves as a superseding flush.
        var cancellationSeconds: Double?
        /// A configuration change has no event channel when finish has not been called yet. Hold the
        /// failure for the next operation rather than silently turning it into no-utterance.
        var pendingFailure: EngineFailure?

        /// The one live level subscriber (a new `levelEvents()` call supersedes it) and the mixer
        /// the render tap is installed on, so a graph adoption can move the tap.
        var levelSubscription: PlaybackLevelSubscription?
        var levelTapNode: AVAudioMixerNode?
        var renderObservation: FirstRenderObservation?

        var onIdle: (@Sendable () -> Void)?
    }

    private let state: Mutex<State>
    /// Serializes AVAudioPlayerNode schedule/stop calls without holding `state`. Completion blocks
    /// may arrive before rendering begins, so they must be able to re-enter `state` while one of
    /// these calls is in progress.
    private let playerOperationLock = Mutex(())
    /// Serializes remove/install tap transitions. State bookkeeping alone is not enough: two
    /// callers can otherwise both observe different nodes and make AVAudioMixerNode reject the
    /// second install.
    private let meterTransitionLock = Mutex(())

    /// Whether this core owns its engine outright, as the plain output's does. A standalone core
    /// discards its graph once an utterance ends, so the output device is held only while speaking.
    /// The duplex shares its engine with capture; its core reports the end through ``onIdle`` and
    /// leaves the teardown to the duplex.
    private let standalone: Bool

    package init(engine: AVAudioEngine, standalone: Bool = false) {
        self.state = Mutex(State(engine: engine))
        self.standalone = standalone
    }

    deinit { _ = state.withLock { $0.renderObservation?.end() } }

    /// Called once each time an utterance ends on a non-standalone core — drained, flushed, or
    /// failed — asynchronously and with no `PlaybackCore` lock held.
    package var onIdle: (@Sendable () -> Void)? {
        get { state.withLock { $0.onIdle } }
        set { state.withLock { $0.onIdle = newValue } }
    }

    /// A changed selection is applied on the next utterance, when the graph is rebuilt.
    package func setPreferredDevice(_ selection: AudioDeviceSelection) async {
        state.withLock { state in
            if state.selection != selection { state.needsGraphRebuild = true }
            state.selection = selection
        }
    }

    package func devices() throws(EngineFailure) -> [AudioDevice] {
        try AudioDeviceCatalog.devices(scope: .output)
    }

    /// Prepares an output graph supplied by the VPIO owner. The owner performs the input/VP setup
    /// first, then calls this once the single stopped-engine graph pass has connected its player and
    /// mixer. The playback state machine still owns scheduling and drain accounting.
    package func adoptPreparedGraph(
        playerNode: AVAudioPlayerNode,
        mixerNode: AVAudioMixerNode,
        connectedRate: Double
    ) {
        var retarget: (from: AVAudioMixerNode?, subscription: PlaybackLevelSubscription)?
        meterTransitionLock.withLock { _ in
            state.withLock { state in
                state.playerNode = playerNode
                state.mixerNode = mixerNode
                state.connectedRate = connectedRate
                state.outputFormat = state.engine.outputNode.inputFormat(forBus: 0)
                state.graphBuilt = true
                state.needsGraphRebuild = false
                state.playerStarted = false
                if let subscription = state.levelSubscription, state.levelTapNode !== mixerNode {
                    retarget = (from: state.levelTapNode, subscription: subscription)
                    state.levelTapNode = mixerNode
                }
                if state.configObserver == nil {
                    state.configObserver = makeConfigObserver(for: state.engine) { [weak self] engineID in
                        self?.handleConfigurationChange(of: engineID)
                    }
                }
            }
            if let retarget {
                retarget.from?.removeTap(onBus: 0)
                PlaybackTap.install(on: mixerNode, level: retarget.subscription.slot, observation: nil)
            }
        }
    }

    package var isUtteranceOpen: Bool {
        state.withLock { $0.assembler != nil }
    }

    /// One subscriber: a new call supersedes the previous stream (it finishes); the stream finishes
    /// on `stopNow()`. Levels are computed inside the render tap — a `@Sendable` block that never
    /// takes `state` — and the tap lives on the standalone graph's `mainMixerNode` (stable across
    /// rate reconnects) or the duplex's adopted mixer (re-targeted by `adoptPreparedGraph`).
    package func levelEvents() -> AsyncStream<AudioLevelSample> {
        let (stream, continuation) = AsyncStream<AudioLevelSample>.makeStream()
        let subscription = PlaybackLevelSubscription(continuation: continuation)
        meterTransitionLock.withLock { _ in
            var previous: PlaybackLevelSubscription?
            var previousNode: AVAudioMixerNode?
            var target: AVAudioMixerNode?
            var observation: FirstRenderObservation?
            state.withLock { state in
                previous = state.levelSubscription
                previousNode = state.levelTapNode
                observation = state.renderObservation
                state.levelSubscription = subscription
                let node = state.mixerNode ?? state.engine.mainMixerNode
                state.levelTapNode = node
                target = node
            }
            previousNode?.removeTap(onBus: 0)
            previous?.stop()
            if let target { PlaybackTap.install(on: target, level: subscription.slot, observation: observation) }
        }
        return stream
    }

    package func stopMeteringNow() {
        meterTransitionLock.withLock { _ in
            var subscription: PlaybackLevelSubscription?
            var node: AVAudioMixerNode?
            state.withLock { state in
                subscription = state.levelSubscription
                state.levelSubscription = nil
                node = state.levelTapNode
                state.levelTapNode = nil
            }
            node?.removeTap(onBus: 0)
            subscription?.stop()
        }
    }

    private func reinstallTapForOpenedUtterance() {
        meterTransitionLock.withLock { _ in
            var previousNode: AVAudioMixerNode?
            var target: AVAudioMixerNode?
            var level: PlaybackLevelSlot?
            var observation: FirstRenderObservation?
            state.withLock { state in
                previousNode = state.levelTapNode
                target = state.mixerNode
                level = state.levelSubscription?.slot
                observation = state.renderObservation
                state.levelTapNode = level == nil && observation == nil ? nil : target
            }
            if previousNode !== target { previousNode?.removeTap(onBus: 0) }
            if let target { PlaybackTap.install(on: target, level: level, observation: observation) }
        }
    }

    package func beginUtterance(sampleRate: Double) async throws(EngineFailure) {
        try beginUtteranceNow(sampleRate: sampleRate)
    }

    /// Synchronous lifecycle entry used by the duplex while its owner lock serializes graph setup.
    /// It contains no await; the async protocol wrapper above delegates here.
    package func beginUtteranceNow(
        sampleRate: Double, observation: FirstRenderObservation? = nil
    ) throws(EngineFailure) {
        try AudioOutputValidation.validateRate(sampleRate)

        let failure: EngineFailure? = playerOperationLock.withLock { _ in
            var changesTap = false
            let failure: EngineFailure? = state.withLock { state in
                do throws(EngineFailure) {
                    guard state.assembler == nil else {
                        throw Self.failure(
                            code: "audio-output-utterance-open",
                            message: "an audio utterance is already open")
                    }

                    // A prior configuration change belongs to the old utterance. A new begin is the
                    // explicit recovery boundary and is allowed to clear that latched failure.
                    state.pendingFailure = nil
                    try ensureGraphLocked(&state, sampleRate: sampleRate)
                    state.runToken &+= 1
                    state.utteranceRate = sampleRate
                    state.assembler = UtteranceAssembler(sampleRate: sampleRate)
                    state.scheduledFrames = 0
                    state.playerStarted = false
                    state.cancellationSeconds = nil
                    changesTap = observation != nil || state.renderObservation != nil
                    observation?.arm(generation: state.runToken)
                    state.renderObservation = observation
                    return nil
                } catch {
                    return error
                }
            }
            if changesTap { reinstallTapForOpenedUtterance() }
            return failure
        }
        if let failure { throw failure }
    }

    package func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        // Validate the producer's declared rate before any state-dependent graph work.
        try AudioOutputValidation.validateRate(sampleRate)

        var failedPlayer: AVAudioPlayerNode?
        var failedContinuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?
        var failedSeconds = 0.0
        var endedToken: UInt64?
        let failure: EngineFailure? = playerOperationLock.withLock { _ in
            var request: (buffer: AVAudioPCMBuffer, frames: Int, token: UInt64, player: AVAudioPlayerNode)?
            var shouldStart = false
            let failure: EngineFailure? = state.withLock { state in
                do throws(EngineFailure) {
                    if let pendingFailure = state.pendingFailure {
                        state.pendingFailure = nil
                        throw pendingFailure
                    }
                    guard let utteranceRate = state.utteranceRate, var assembler = state.assembler else {
                        throw Self.failure(
                            code: "audio-output-no-utterance",
                            message: "no audio utterance is open")
                    }
                    guard sampleRate == utteranceRate else {
                        throw Self.failure(
                            code: "audio-output-rate-mismatch",
                            message: "audio output chunk rate differs from utterance rate;"
                                + " utterance_rate=\(utteranceRate), chunk_rate=\(sampleRate)")
                    }

                    guard let samplesToSchedule = assembler.append(samples) else {
                        state.assembler = assembler
                        return nil
                    }
                    guard let player = state.playerNode else {
                        throw Self.failure(
                            code: "audio-output-buffer",
                            message: "audio output has no player node for asked_frames=\(samplesToSchedule.count)")
                    }
                    guard state.engine.isRunning else {
                        throw Self.failure(
                            code: "audio-engine-start",
                            message: "audio output engine is not running while starting playback")
                    }
                    let shouldRamp = assembler.consumeResumeRamp()
                    let buffer = try Self.makeBuffer(
                        samplesToSchedule, sampleRate: utteranceRate, fadeIn: shouldRamp)
                    assembler.bufferScheduled(frames: samplesToSchedule.count)
                    state.scheduledFrames = saturatingAdd(
                        state.scheduledFrames, samplesToSchedule.count)
                    state.assembler = assembler
                    shouldStart = !state.playerStarted || !player.isPlaying
                    state.playerStarted = true
                    request = (
                        buffer,
                        samplesToSchedule.count,
                        state.runToken,
                        player
                    )
                    return nil
                } catch {
                    endedToken = Self.invalidateUtteranceLocked(
                        &state,
                        continuation: &failedContinuation,
                        player: &failedPlayer,
                        seconds: &failedSeconds,
                        pendingFailure: error)
                    return error
                }
            }

            // The callback may run before rendering begins. `state` is released before entering
            // AVFoundation, while `playerOperationLock` still prevents a racing flush or begin.
            if failure == nil, let request {
                schedule(request.buffer, frames: request.frames, token: request.token, on: request.player)
                if shouldStart { request.player.play() }
            } else {
                failedPlayer?.stop()
            }
            if let failedContinuation, let failure {
                failedContinuation.resume(returning: .failure(failure))
            }
            return failure
        }
        if let endedToken { utteranceDidEnd(leaving: endedToken) }
        if let failure { throw failure }
    }

    package func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        let result: Result<UtteranceOutcome, EngineFailure> = await withTaskCancellationHandler(
            operation: {
                await withCheckedContinuation {
                    (continuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>) in
                    finishAndPark(continuation)
                }
            },
            onCancel: { [weak self] in
                self?.cancelFinish()
            }
        )
        return try result.get()
    }

    /// The non-async implementation is also used by the synchronous cancellation handler.
    @discardableResult
    package func flushNow() -> Double {
        var continuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?
        var player: AVAudioPlayerNode?
        var seconds = 0.0
        var endedToken: UInt64?

        playerOperationLock.withLock { _ in
            endedToken = invalidateOpenUtteranceLocked(
                continuation: &continuation,
                player: &player,
                seconds: &seconds)
            // Stop can synchronously cause discarded completion callbacks. The token/empty assembler
            // gate is already installed before entering AVFoundation; `state` is not held here.
            player?.stop()
        }
        continuation?.resume(returning: .success(.superseded(seconds: seconds)))
        if let endedToken { utteranceDidEnd(leaving: endedToken) }
        return seconds
    }

    package func flush() async -> Double {
        flushNow()
    }

    /// Stops and detaches the output graph, releasing the output device, and finishes the level
    /// stream. Only the standalone output calls it: the duplex shares its engine with capture and
    /// tears down through ``discardIdleGraphNow()`` instead.
    package func stop() async {
        stopNow()
    }

    package func stopNow() {
        var continuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?
        var flushedPlayer: AVAudioPlayerNode?
        var seconds = 0.0
        var player: AVAudioPlayerNode?
        var observer: ObserverToken?
        var engine: AVAudioEngine?
        var levelSubscription: PlaybackLevelSubscription?
        var levelNode: AVAudioMixerNode?

        playerOperationLock.withLock { _ in
            meterTransitionLock.withLock { _ in
                invalidateOpenUtteranceLocked(
                    continuation: &continuation,
                    player: &flushedPlayer,
                    seconds: &seconds)
                flushedPlayer?.stop()

                state.withLock { state in
                    observer = state.configObserver
                    state.configObserver = nil
                    player = state.playerNode
                    state.playerNode = nil
                    state.mixerNode = nil
                    state.connectedRate = nil
                    state.outputFormat = nil
                    state.graphBuilt = false
                    state.needsGraphRebuild = false
                    levelSubscription = state.levelSubscription
                    levelNode = state.levelTapNode
                    state.levelSubscription = nil
                    state.levelTapNode = nil
                    state.renderObservation = nil
                    engine = state.engine
                }
                levelNode?.removeTap(onBus: 0)
                levelSubscription?.stop()
                player?.stop()
                if let player, let engine {
                    engine.detach(player)
                }
                engine?.stop()
            }
        }

        if let observer { NotificationCenter.default.removeObserver(observer.raw) }
        continuation?.resume(returning: .success(.superseded(seconds: seconds)))
    }

    // MARK: - Finish/drain

    private func finishAndPark(
        _ continuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>
    ) {
        var immediate: Result<UtteranceOutcome, EngineFailure>?
        var request: (buffer: AVAudioPCMBuffer, frames: Int, token: UInt64, player: AVAudioPlayerNode)?
        var shouldStart = false
        var invalidationContinuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?
        var invalidatedPlayer: AVAudioPlayerNode?
        var invalidatedSeconds = 0.0
        var endedToken: UInt64?

        playerOperationLock.withLock { _ in
            let preparationFailure: EngineFailure? = state.withLock { state in
                if let seconds = state.cancellationSeconds {
                    state.cancellationSeconds = nil
                    immediate = .success(.superseded(seconds: seconds))
                    return nil
                }
                if let pendingFailure = state.pendingFailure {
                    state.pendingFailure = nil
                    immediate = .failure(pendingFailure)
                    return nil
                }
                guard var assembler = state.assembler, let utteranceRate = state.utteranceRate else {
                    immediate = .failure(
                        Self.failure(
                            code: "audio-output-no-utterance",
                            message: "no audio utterance is open"))
                    return nil
                }
                guard state.finishContinuation == nil else {
                    immediate = .failure(
                        Self.failure(
                            code: "audio-output-finish-pending",
                            message: "finishUtterance already has a parked continuation for this utterance"))
                    return nil
                }

                do throws(EngineFailure) {
                    if let tail = assembler.finish() {
                        guard let player = state.playerNode else {
                            throw Self.failure(
                                code: "audio-output-buffer",
                                message: "audio output has no player node for asked_frames=\(tail.count)")
                        }
                        guard state.engine.isRunning else {
                            throw Self.failure(
                                code: "audio-engine-start",
                                message: "audio output engine is not running while starting playback")
                        }
                        let shouldRamp = assembler.consumeResumeRamp()
                        let buffer = try Self.makeBuffer(tail, sampleRate: utteranceRate, fadeIn: shouldRamp)
                        assembler.bufferScheduled(frames: tail.count)
                        state.scheduledFrames = saturatingAdd(state.scheduledFrames, tail.count)
                        state.assembler = assembler
                        shouldStart = !state.playerStarted || !player.isPlaying
                        state.playerStarted = true
                        request = (buffer, tail.count, state.runToken, player)
                    } else {
                        state.assembler = assembler
                    }
                    return nil
                } catch {
                    endedToken = Self.invalidateUtteranceLocked(
                        &state,
                        continuation: &invalidationContinuation,
                        player: &invalidatedPlayer,
                        seconds: &invalidatedSeconds,
                        pendingFailure: error)
                    return error
                }
            }

            if let preparationFailure {
                immediate = .failure(preparationFailure)
            } else if let request {
                // The callback can re-enter `state` while this schedule call is active.
                schedule(request.buffer, frames: request.frames, token: request.token, on: request.player)
                if shouldStart { request.player.play() }
                endedToken = parkAfterScheduling(&immediate, continuation: continuation)
            } else if immediate == nil {
                // No tail: the zero-buffer path drains immediately, while already-completed
                // buffers use the same exact-once mark-finished transition.
                endedToken = parkAfterScheduling(&immediate, continuation: continuation)
            }
        }
        invalidatedPlayer?.stop()

        // The continuation is never resumed inside `state.withLock` or the player operation lock.
        if let immediate {
            continuation.resume(returning: immediate)
        }
        if let endedToken { utteranceDidEnd(leaving: endedToken) }
    }

    /// Completes the post-schedule `markFinished` transition. Caller holds the player-operation
    /// lock but not `state`; it is deliberately separate so schedule callbacks can re-enter state.
    /// Returns the run token when the utterance drained here.
    private func parkAfterScheduling(
        _ immediate: inout Result<UtteranceOutcome, EngineFailure>?,
        continuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>
    ) -> UInt64? {
        state.withLock { state -> UInt64? in
            guard var current = state.assembler else {
                immediate = .failure(
                    Self.failure(
                        code: "audio-output-config-changed",
                        message: "audio output utterance was invalidated before it drained"))
                return nil
            }
            switch current.markFinished() {
            case .drained:
                let seconds = current.renderedSeconds
                closeUtteranceLocked(&state)
                immediate = .success(.rendered(seconds: seconds))
                return state.runToken
            case .notYet:
                state.assembler = current
                state.finishContinuation = continuation
                return nil
            case .alreadyReported:
                immediate = .failure(
                    Self.failure(
                        code: "audio-output-config-changed",
                        message: "audio output utterance was invalidated before it drained"))
                return nil
            }
        }
    }

    private func cancelFinish() {
        var continuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?
        var player: AVAudioPlayerNode?
        var seconds = 0.0
        var endedToken: UInt64?

        playerOperationLock.withLock { _ in
            endedToken = invalidateOpenUtteranceLocked(
                continuation: &continuation,
                player: &player,
                seconds: &seconds,
                preserveCancellation: true)
            player?.stop()
        }
        continuation?.resume(returning: .success(.superseded(seconds: seconds)))
        if let endedToken { utteranceDidEnd(leaving: endedToken) }
    }

    private func bufferDidComplete(token: UInt64, frames: Int) {
        var continuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?
        var result: Result<UtteranceOutcome, EngineFailure>?
        var endedToken: UInt64?

        state.withLock { state in
            guard token == state.runToken, var assembler = state.assembler else { return }
            let verdict = assembler.bufferCompleted(frames: frames)
            state.assembler = assembler
            guard verdict == .drained else { return }
            let seconds = assembler.renderedSeconds
            closeUtteranceLocked(&state)
            endedToken = state.runToken
            continuation = state.finishContinuation
            state.finishContinuation = nil
            if continuation != nil {
                result = .success(.rendered(seconds: seconds))
            }
        }

        if let continuation, let result {
            continuation.resume(returning: result)
        }
        if let endedToken { utteranceDidEnd(leaving: endedToken) }
    }

    /// Schedules the idle work for an utterance that just ended, leaving `token` behind. The work
    /// runs after an async hop: never on the player-completion callback, and never under
    /// `playerOperationLock`, which the discard takes itself.
    private func utteranceDidEnd(leaving token: UInt64) {
        if standalone {
            DispatchQueue.global().async { [weak self] in
                self?.discardIdleGraph(ifStillAt: token, stopEngine: true)
            }
        } else if let onIdle {
            DispatchQueue.global().async { onIdle() }
        }
    }

    /// Discards the playback side of the duplex's graph while the duplex tears it down. The duplex
    /// holds its own lock and stops the shared engine itself. Nothing happens while an utterance is
    /// open.
    package func discardIdleGraphNow() {
        discardIdleGraph(ifStillAt: nil, stopEngine: false)
    }

    /// Discards the graph once no utterance is open and, for the standalone core, stops the engine,
    /// releasing the output device. With a `token`, a begin that ran since the utterance ended
    /// either opened a new utterance or moved the token on, and the graph stays. The level
    /// subscription is left alone: a consumer subscribes before it begins the next utterance.
    private func discardIdleGraph(ifStillAt token: UInt64?, stopEngine: Bool) {
        playerOperationLock.withLock { _ in
            let engine: AVAudioEngine? = state.withLock { state in
                guard state.graphBuilt, state.assembler == nil else { return nil }
                if let token, state.runToken != token { return nil }
                discardGraphLocked(&state)
                return state.engine
            }
            if stopEngine { engine?.stop() }
        }
    }

    private func closeUtteranceLocked(_ state: inout State) {
        state.renderObservation?.end()
        state.assembler = nil
        state.utteranceRate = nil
        state.scheduledFrames = 0
        state.playerStarted = false
        state.cancellationSeconds = nil
    }

    /// Caller holds `playerOperationLock`; this helper only holds `state` and extracts every value
    /// needed by the subsequent AVFoundation stop. All reset paths use this one transition so token,
    /// assembler, cancellation, pending-failure, and parked-continuation state cannot drift.
    /// Returns the run token the invalidation left behind, or `nil` when no utterance was open.
    @discardableResult
    private func invalidateOpenUtteranceLocked(
        continuation: inout CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?,
        player: inout AVAudioPlayerNode?,
        seconds: inout Double,
        pendingFailure: EngineFailure? = nil,
        preserveCancellation: Bool = false
    ) -> UInt64? {
        state.withLock { state in
            Self.invalidateUtteranceLocked(
                &state,
                continuation: &continuation,
                player: &player,
                seconds: &seconds,
                pendingFailure: pendingFailure,
                preserveCancellation: preserveCancellation)
        }
    }

    /// Mutates an open utterance while the caller holds `state`. Returns the run token the
    /// invalidation left behind, or `nil` when no utterance was open.
    @discardableResult
    private static func invalidateUtteranceLocked(
        _ state: inout State,
        continuation: inout CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?,
        player: inout AVAudioPlayerNode?,
        seconds: inout Double,
        pendingFailure: EngineFailure? = nil,
        preserveCancellation: Bool = false
    ) -> UInt64? {
        guard let assembler = state.assembler else { return nil }
        seconds = assembler.renderedSeconds
        state.runToken &+= 1
        var invalidated = assembler
        _ = invalidated.invalidate()
        state.renderObservation?.end()
        state.assembler = nil
        state.utteranceRate = nil
        state.scheduledFrames = 0
        state.playerStarted = false
        state.pendingFailure = pendingFailure
        state.cancellationSeconds = preserveCancellation ? seconds : nil
        continuation = state.finishContinuation
        state.finishContinuation = nil
        player = state.playerNode
        return state.runToken
    }

    // MARK: - Graph

    private func ensureGraphLocked(_ state: inout State, sampleRate: Double) throws(EngineFailure) {
        if state.graphBuilt, !state.needsGraphRebuild {
            if !state.engine.isRunning {
                do {
                    try state.engine.start()
                } catch {
                    state.needsGraphRebuild = true
                }
            }
            if state.needsGraphRebuild {
                discardGraphLocked(&state)
            } else {
                if let player = state.playerNode, let mixer = state.mixerNode,
                    state.connectedRate != sampleRate
                {
                    guard let format = monoFloat32(at: sampleRate) else {
                        throw Self.failure(
                            code: "audio-output-format",
                            message: "could not build playback format asked_rate=\(sampleRate), channels=1")
                    }
                    // Dynamic reconnections upstream of a mixer are supported while an engine runs.
                    state.engine.disconnectNodeOutput(player)
                    state.engine.connect(player, to: mixer, format: format)
                    state.connectedRate = sampleRate
                }
                return
            }
        }

        let engine = state.engine
        // Access outputNode first. Never touch inputNode in this output-only graph: doing so
        // instantiates the AUHAL and can light the process microphone indicator.
        let output = engine.outputNode
        guard let unit = output.audioUnit else {
            throw Self.failure(
                code: "audio-output-device",
                message: "the output node exposes no audio unit for the selected output device")
        }

        if let deviceID = Self.resolveOutput(state.selection) {
            let status = pinAudioDevice(unit, deviceID: deviceID)
            guard status == noErr else {
                throw Self.failure(
                    code: "audio-output-device",
                    message: "could not pin output to device_id=\(deviceID) (OSStatus \(status))")
            }
        }

        let mixer = engine.mainMixerNode
        guard let format = monoFloat32(at: sampleRate) else {
            throw Self.failure(
                code: "audio-output-format",
                message: "could not build playback format asked_rate=\(sampleRate), channels=1")
        }
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: mixer, format: format)
        // `nil` preserves the output node's device format; the mixer performs the conversion.
        engine.connect(mixer, to: output, format: nil)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            engine.detach(player)
            throw Self.failure(
                code: "audio-engine-start",
                message: "AVAudioEngine could not start output (OSStatus/error \(error))")
        }

        state.playerNode = player
        state.mixerNode = mixer
        state.connectedRate = sampleRate
        state.outputFormat = output.inputFormat(forBus: 0)
        state.graphBuilt = true
        state.needsGraphRebuild = false
        state.configObserver = makeConfigObserver(for: engine) { [weak self] engineID in
            self?.handleConfigurationChange(of: engineID)
        }
    }

    private func discardGraphLocked(_ state: inout State) {
        if let observer = state.configObserver {
            NotificationCenter.default.removeObserver(observer.raw)
            state.configObserver = nil
        }
        if let player = state.playerNode {
            state.engine.detach(player)
        }
        state.playerNode = nil
        state.mixerNode = nil
        state.connectedRate = nil
        state.outputFormat = nil
        state.graphBuilt = false
        state.needsGraphRebuild = false
    }

    private func handleConfigurationChange(of engineID: ObjectIdentifier) {
        let shouldFailOpenUtterance: Bool = state.withLock { state in
            guard ObjectIdentifier(state.engine) == engineID, state.graphBuilt else { return false }
            let verdict = ConfigChangeVerdict.evaluate(
                tapFormat: state.outputFormat,
                currentFormat: state.engine.outputNode.inputFormat(forBus: 0),
                engineIsRunning: state.engine.isRunning,
                captureActive: state.assembler != nil)
            // A restart alone does not settle an open utterance: nothing establishes that the
            // player's schedule survives the engine stopping itself, and a lost schedule would leave
            // `finishUtterance` waiting forever. Both verdicts fail the utterance, and the failure
            // path restarts the engine.
            return verdict != .ignore
        }
        guard shouldFailOpenUtterance else { return }
        failOpenUtteranceForConfigurationChange(of: engineID)
    }

    private func failOpenUtteranceForConfigurationChange(of engineID: ObjectIdentifier) {
        var continuation: CheckedContinuation<Result<UtteranceOutcome, EngineFailure>, Never>?
        var failure: EngineFailure?
        var player: AVAudioPlayerNode?
        var engine: AVAudioEngine?
        var seconds = 0.0
        var endedToken: UInt64?

        playerOperationLock.withLock { _ in
            state.withLock { state in
                guard ObjectIdentifier(state.engine) == engineID, state.graphBuilt else { return }
                guard let assembler = state.assembler else { return }
                engine = state.engine
                let knownRendered = assembler.renderedSeconds
                let scheduled = state.scheduledFrames
                let changed = Self.failure(
                    code: "audio-output-config-changed",
                    message: "audio output configuration changed; scheduled_frames=\(scheduled),"
                        + " known_rendered_frames=\(Int((knownRendered * (state.utteranceRate ?? 1)).rounded(.down)))")
                failure = changed
                endedToken = Self.invalidateUtteranceLocked(
                    &state,
                    continuation: &continuation,
                    player: &player,
                    seconds: &seconds,
                    pendingFailure: changed)
            }

            // The engine may call completion handlers while stopping. Invalidate/token-gate first,
            // then serialize the player stop without holding the non-recursive state lock.
            player?.stop()

            if let engine, !engine.isRunning {
                do {
                    try engine.start()
                } catch {
                    state.withLock { state in
                        guard ObjectIdentifier(state.engine) == engineID else { return }
                        state.needsGraphRebuild = true
                    }
                }
            }
        }
        if let continuation, let failure {
            continuation.resume(returning: .failure(failure))
        }
        if let endedToken { utteranceDidEnd(leaving: endedToken) }
    }

    private static func makeBuffer(
        _ samples: [Float], sampleRate: Double, fadeIn: Bool = false
    ) throws(EngineFailure) -> AVAudioPCMBuffer {
        guard samples.count <= Int(AVAudioFrameCount.max) else {
            throw failure(
                code: "audio-output-buffer",
                message: "audio output buffer asked_frames=\(samples.count), allowed_frames=\(AVAudioFrameCount.max)")
        }
        guard let format = monoFloat32(at: sampleRate) else {
            throw failure(
                code: "audio-output-format",
                message: "could not build buffer format asked_rate=\(sampleRate), channels=1")
        }
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count)
            )
        else {
            throw failure(
                code: "audio-output-buffer",
                message: "AVAudioPCMBuffer refused asked_frames=\(samples.count)")
        }
        guard let destination = buffer.floatChannelData?[0] else {
            throw failure(
                code: "audio-output-buffer",
                message: "audio output buffer has no Float32 channel for asked_frames=\(samples.count)")
        }
        samples.withUnsafeBufferPointer { source in
            guard let source = source.baseAddress else { return }
            destination.update(from: source, count: samples.count)
        }
        if fadeIn, samples.count > 1 {
            let rampFrames = min(samples.count, max(2, Int((sampleRate * 0.004).rounded(.up))))
            let denom = Float(rampFrames)
            for index in 0..<rampFrames {
                destination[index] *= Float(index) / denom
            }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    private func schedule(
        _ buffer: AVAudioPCMBuffer,
        frames: Int,
        token: UInt64,
        on player: AVAudioPlayerNode
    ) {
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            self?.bufferDidComplete(token: token, frames: frames)
        }
    }

    private static func resolveOutput(_ selection: AudioDeviceSelection) -> AudioDeviceID? {
        AudioDeviceCatalog.resolve(selection, scope: .output)
    }

    private static func failure(code: String, message: String) -> EngineFailure {
        EngineFailure(module: .audioOutput, kind: .recoverable, code: code, message: message)
    }
}
