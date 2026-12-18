import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization
import VikyEngineAppleSupport
import VikyEngineCore
import os

/// Capture-lifecycle telemetry. The one place a dead microphone can explain itself: every start,
/// stop, configuration change, and rebuild outcome leaves a line, because the failure mode this
/// module has actually produced — a graph that looks open and delivers nothing — is otherwise
/// invisible from outside the process.
private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "audio-input")

/// Serializes permission, graph mutation, and stop edges. Permission is part of a start's lifecycle
/// transaction; letting two starts await it outside the serializer reopens the old stale-stream race.
private actor AudioInputLifecycleLock {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.resume()
        } else {
            locked = false
        }
    }
}

public final class AppleAudioInput: AudioInput, @unchecked Sendable {
    /// Everything the graph needs to be rebuilt, and the only mutable state on the instance.
    private struct State: @unchecked Sendable {
        var selection: AudioDeviceSelection = .systemDefault
        var engine: AVAudioEngine?
        var directCapture: (id: UUID, capture: DirectCapture)?
        var handoff: (directFailure: (@Sendable () -> EngineFailure?)?, openFailure: EngineFailure?) = (nil, nil)
        var tap: CaptureTap?
        var sink: AsyncStream<AudioChunk>.Continuation?
        var streamID = UUID()
        var timestampSink: (@Sendable (AudioChunk, UInt64) -> Void)?
        /// Where the next chunk starts. Parked here between captures so that a stop/start — or a
        /// device switch mid-turn — does not rewind the positions the turn detector reasons about.
        var nextSample: Int64 = 0
        /// The `AVAudioEngineConfigurationChange` observer for the currently open graph.
        var configObserver: ObserverToken?
        /// Bumped on every external lifecycle edge (`start`, `stop`, `setPreferredDevice`). A
        /// rebuild retry sleeping across one of those edges must die rather than tear down the
        /// healthy graph the edge produced — the epoch is how a stale retry knows.
        var rebuildEpoch: UInt64 = 0
        /// The device format the open graph's tap was built for — the configuration-change echo
        /// test compares against it.
        var tapFormat: AVAudioFormat?
        var builtSelection: AudioDeviceSelection?
        /// The device the open graph's input unit was bound to, read before voice processing could
        /// put an aggregate in its place.
        var boundDevice: (id: AudioDeviceID, uid: String?, defaultInput: DefaultInputObservation?)?
        /// Whether the open graph runs voice processing, which it does only on a Bluetooth device.
        var voiceProcessingOn = false
        var deviceEventRegistration: DeviceEventRegistration?
        var heldDeviceEvent: (@Sendable () -> Void)?
        var captureWatchdogArms = 0
        var watchedCaptureEpoch: UInt64?
        /// Whether the open capture is a meeting's. Only a meeting graph connects the
        /// voice-processing render path; dictation keeps `main`'s tap-only graph.
        var meetingCapture = false
        var timestamped: TimestampedInputRoute?
        var timestampedGraph: TimestampedInputRoute.Graph?
        var liveInputBinding: InputUnitBinding?
    }

    private let state = Mutex(State())
    private let lifecycleLock = AudioInputLifecycleLock()
    private let deviceEventTransitionLock = Mutex(())
    private let ensurePermission: @Sendable () async throws -> Void
    /// `false` only through the package test initializer: `start` then skips the hardware graph so
    /// its lifecycle decisions can be observed on a machine without a microphone.
    private let opensGraph: Bool
    private let findDirectInput: DirectInputTarget.Finder?
    private let deviceList: DeviceListSource

    /// Builds nothing. The `AVAudioEngine` and its input unit come into existence in ``start()``, so
    /// constructing an `AppleAudioInput` cannot touch hardware or prompt for anything.
    public convenience init() {
        self.init(permission: { try await MicPermission.ensure() })
    }

    init(
        permission: @escaping @Sendable () async throws -> Void,
        findDirectInput: @escaping DirectInputTarget.Finder = DirectInputTarget.find,
        deviceList: DeviceListSource = .coreAudio, opensGraph: Bool = true
    ) {
        self.ensurePermission = permission
        self.opensGraph = opensGraph
        self.findDirectInput = findDirectInput
        self.deviceList = deviceList
    }

    /// Test seam: an input whose `start` records its decisions without opening a capture graph.
    package init(permission: @escaping @Sendable () async throws -> Void, opensGraph: Bool) {
        self.ensurePermission = permission
        self.opensGraph = opensGraph
        self.findDirectInput = opensGraph ? DirectInputTarget.find : nil
        self.deviceList = .coreAudio
    }

    deinit {
        state.withLock { state in
            state.liveInputBinding?.invalidate()
            return state.deviceEventRegistration
        }?.finish()
    }

    package var captureWatchdogArmCount: Int {
        state.withLock { $0.captureWatchdogArms }
    }

    /// Whether a voice-processing graph opened for the current capture connects its render path.
    package var connectsVoiceProcessingRenderPath: Bool {
        state.withLock { $0.meetingCapture }
    }

    public func devices() async throws(EngineFailure) -> [AudioDevice] {
        try AudioDeviceCatalog.devices()
    }

    /// The device the open graph resolved, as recorded when it was built. Querying the unit now could
    /// answer with the voice-processing aggregate instead of the microphone behind it.
    public func boundDeviceUID() async -> String? {
        state.withLock { $0.boundDevice?.uid }
    }

    /// Records the preference and, when capture is already running, switches under it.
    ///
    /// The outward stream survives the switch — the consumer of `start()`'s stream keeps reading the
    /// same one. A rebuild that fails finishes that stream instead: an input that looks alive and
    /// produces nothing is the one failure mode nobody can debug, so the stream ending says plainly
    /// that capture stopped, and the next `start()` reports the real error.
    ///
    /// The switch goes through ``rebuildGraph(epoch:attempt:)`` rather than opening the graph here,
    /// and that is the whole point of the indirection: selecting a Bluetooth microphone engages the
    /// very A2DP → HFP renegotiation whose 0 Hz window ``rebuildGraph(epoch:attempt:)`` was given
    /// retries for. Opening once and finishing the stream on the first throw would kill capture on
    /// exactly the device switch a user is most likely to make mid-turn. One retry policy, both
    /// edges. The first attempt still runs inline, so a switch that succeeds has completed by the
    /// time this returns.
    public func setPreferredDevice(_ selection: AudioDeviceSelection) async {
        await lifecycleLock.acquire()
        let epoch: UInt64? = state.withLock { state in
            let hasOpenGraph = state.engine != nil || state.directCapture != nil
            let rebuild = Self.rebuildIsRequired(
                selection: selection,
                current: state.selection,
                built: state.builtSelection,
                hasLiveGraph: (hasOpenGraph || !opensGraph) && state.sink != nil)
            if let timestamped = state.timestamped, rebuild || !hasOpenGraph {
                if rebuild { timestamped.invalidate() }
                timestamped.authorize(
                    try? AudioDeviceCatalog.resolvedInput(for: selection), isNewSelection: selection != state.selection)
            }
            state.selection = selection
            guard rebuild else { return nil }
            state.rebuildEpoch &+= 1
            return state.rebuildEpoch
        }
        if let epoch { rebuildGraph(epoch: epoch, attempt: 0) }
        await lifecycleLock.release()
    }

    /// Whether a preference has to tear the live graph down and open a new one.
    ///
    /// Re-selecting what is already selected must not: `ClaimedAudioInput.start()` calls
    /// `setPreferredDevice` on *every* start, so an unconditional rebuild would reopen the device —
    /// and hand the rebuilt graph to a sink that is on its way out — whenever one take's graph is
    /// still up as the next one starts.
    ///
    /// `built` is the second half of the question and not redundant with `current`: a rebuild that
    /// failed clears it, and that state has to be recoverable by re-selecting the same device.
    package static func rebuildIsRequired(
        selection: AudioDeviceSelection,
        current: AudioDeviceSelection,
        built: AudioDeviceSelection?,
        hasLiveGraph: Bool
    ) -> Bool {
        guard hasLiveGraph else { return false }
        return selection != current || built != selection
    }

    private func observeConfiguration(of engine: AVAudioEngine) -> ObserverToken {
        makeConfigObserver(for: engine) { [weak self] engineID in
            Task { [weak self] in
                guard let self else { return }
                await self.lifecycleLock.acquire()
                self.handleConfigurationChange(of: engineID)
                await self.lifecycleLock.release()
            }
        }
    }

    /// Rebuilds the graph when CoreAudio reconfigures it out from under us.
    ///
    /// `AVAudioEngine` *stops itself* on `AVAudioEngineConfigurationChange` — a default-device
    /// switch, a sample-rate change, or another process touching the shared device — and waits for
    /// its owner to restart it. Unhandled, capture silently freezes: the first take inside the real
    /// app died after 1–3 chunks exactly this way, while the demo binary's quieter process never
    /// triggered a change at all. The rebuild reuses the running turn's sink, so the outward stream
    /// keeps its identity (the same contract `setPreferredDevice` already keeps), and the sample
    /// cursor carries over so positions stay monotonic. A rebuild that fails finishes the stream —
    /// same reasoning as above: a dead stream is debuggable, a silent one is not.
    private func handleConfigurationChange(of engineID: ObjectIdentifier) {
        let outcome: (verdict: ConfigChangeVerdict?, epoch: UInt64?, engine: AVAudioEngine?) = state.withLock { state in
            guard let engine = state.engine, ObjectIdentifier(engine) == engineID else {
                return (nil, nil, nil)
            }
            let verdict = ConfigChangeVerdict.evaluate(
                tapFormat: state.tapFormat,
                currentFormat: engine.inputNode.outputFormat(forBus: 0),
                engineIsRunning: engine.isRunning,
                captureActive: state.sink != nil)
            if state.timestamped != nil {
                let epoch = verdict == .ignore ? nil : Self.claimTimestampedRebuild(&state)
                return (.endStream, epoch, nil)
            }
            switch verdict {
            case .ignore: return (verdict, nil, nil)
            case .restart:
                // A default-input switch that keeps the format still moved the unit to another
                // device. Voice processing is decided per device, so a switch across the Bluetooth
                // line needs a rebuild rather than a restart.
                if Self.voiceProcessingMismatch(state) {
                    log.notice("config change outcome=rebuild reason=voice-processing-device-changed")
                    return (verdict, state.rebuildEpoch, nil)
                }
                return (verdict, nil, engine)
            case .endStream: return (verdict, state.rebuildEpoch, nil)
            }
        }
        guard let verdict = outcome.verdict else { return }
        if verdict == .restart, let engine = outcome.engine {
            do {
                try engine.start()
            } catch {
                let epoch = state.withLock { state -> UInt64? in
                    guard let current = state.engine, ObjectIdentifier(current) == engineID else { return nil }
                    return state.rebuildEpoch
                }
                if let epoch { rebuildGraph(epoch: epoch, attempt: 0) }
            }
            return
        }
        guard let epoch = outcome.epoch else { return }
        rebuildGraph(epoch: epoch, attempt: 0)
    }

    func rebuildTimestampedGraph(_ graphEpoch: UInt64) async {
        await lifecycleLock.acquire()
        let epoch = state.withLock { state -> UInt64? in
            guard state.timestampedGraph?.epoch == graphEpoch else { return nil }
            return Self.claimTimestampedRebuild(&state)
        }
        if let epoch { rebuildGraph(epoch: epoch, attempt: 0) }
        await lifecycleLock.release()
    }

    private static func claimTimestampedRebuild(_ state: inout State) -> UInt64? {
        guard state.timestampedGraph != nil, state.sink != nil else { return nil }
        state.timestampedGraph = nil
        state.timestamped?.invalidate()
        state.rebuildEpoch &+= 1
        return state.rebuildEpoch
    }

    /// One rebuild attempt, retried on failure while the device settles.
    ///
    /// A Bluetooth headset engaging its microphone renegotiates the whole link (A2DP → HFP), and
    /// for a second or two the input unit reports a 0 Hz format — `openGraph` throws on it. Killing
    /// the stream on that first throw is what silenced capture entirely on a Bluetooth default
    /// input, so a transient failure gets ``rebuildRetries`` chances at ``rebuildRetryDelay``
    /// spacing (together ~2 s — HFP engagement measured on the owner's Beats) before the stream is
    /// declared dead and finished.
    private func rebuildGraph(epoch: UInt64, attempt: Int) {
        // Snapshot and detach the old graph under the lock. AVFoundation work happens on the
        // configuration observer's private queue, never while lifecycle callers wait on `state`.
        guard
            let prepared = state.withLock({
                state -> (
                    candidate: State,
                    sink: AsyncStream<AudioChunk>.Continuation,
                    observer: ObserverToken?,
                    oldTap: CaptureTap?,
                    oldEngine: AVAudioEngine?,
                    stopDirect: (@Sendable () -> Void)?
                )? in
                guard state.rebuildEpoch == epoch, let sink = state.sink, state.timestamped?.isCancelled != true
                else { return nil }
                var candidate = state
                let oldTap = state.tap
                let oldEngine = state.engine
                let direct = state.directCapture?.capture
                if let direct, state.timestamped != nil, state.handoff.directFailure == nil {
                    state.handoff.directFailure = direct.failure
                }
                let observer = state.configObserver
                state.timestamped?.invalidate()
                state.liveInputBinding?.invalidate()
                state.liveInputBinding = nil
                (candidate.liveInputBinding, candidate.engine) = (nil, nil)
                candidate.directCapture = nil
                candidate.tap = nil
                candidate.tapFormat = nil
                candidate.builtSelection = nil
                candidate.boundDevice = nil
                candidate.voiceProcessingOn = false
                candidate.configObserver = nil
                candidate.timestampedGraph = nil
                (state.timestampedGraph, state.engine) = (nil, nil)
                state.directCapture = nil
                state.tap = nil
                state.tapFormat = nil
                state.builtSelection = nil
                state.boundDevice = nil
                state.voiceProcessingOn = false
                state.configObserver = nil
                return (candidate, sink, observer, oldTap, oldEngine, direct?.stop)
            })
        else { return }

        if let observer = prepared.observer { NotificationCenter.default.removeObserver(observer.raw) }
        if let oldTap = prepared.oldTap, let oldEngine = prepared.oldEngine {
            oldTap.remove(from: oldEngine)
        }
        prepared.oldEngine?.stop()
        prepared.stopDirect?()

        var candidate = prepared.candidate
        // The old tap's cursor is the only record of how far the stream got; without it the
        // rebuilt graph restarts `startSample` from the snapshot and the chunk timeline rewinds.
        if let oldTap = prepared.oldTap {
            candidate.nextSample = oldTap.position
            state.withLock { $0.nextSample = max($0.nextSample, oldTap.position) }
        }
        do throws(EngineFailure) {
            defer { candidate.heldDeviceEvent?() }
            try openGraph(&candidate, sink: prepared.sink)
            if let graph = candidate.timestampedGraph, !graph.isStillBound() {
                throw TimestampedInputFailure.deviceLost(graph.deviceUID)
            }
            if let rebuilt = candidate.engine {
                candidate.configObserver = observeConfiguration(of: rebuilt)
            }
        } catch {
            Self.closeGraph(&candidate)
            state.withLock { $0.handoff.openFailure = $0.timestamped == nil ? nil : error }
            if attempt >= Self.rebuildRetries {
                log.error(
                    "rebuild outcome=dead attempts=\(attempt + 1, privacy: .public) error=\(String(describing: error), privacy: .public)"
                )
                let shouldFinish = state.withLock { state -> Bool in
                    guard state.rebuildEpoch == epoch else { return false }
                    state.sink = nil
                    return true
                }
                if shouldFinish {
                    prepared.candidate.timestamped?.fail(error)
                    prepared.sink.finish()
                }
                return
            }
            log.notice(
                "rebuild outcome=retry attempt=\(attempt, privacy: .public) error=\(String(describing: error), privacy: .public)"
            )
            Task { [weak self] in
                try? await Task.sleep(for: Self.rebuildRetryDelay)
                guard let self else { return }
                await self.lifecycleLock.acquire()
                self.rebuildGraph(epoch: epoch, attempt: attempt + 1)
                await self.lifecycleLock.release()
            }
            return
        }

        let (accepted, unwatched) = state.withLock { state -> (Bool, Bool) in
            guard state.rebuildEpoch == epoch, state.sink != nil, state.timestamped?.isCancelled != true
            else { return (false, false) }
            state.engine = candidate.engine
            state.liveInputBinding = candidate.liveInputBinding
            state.directCapture = candidate.directCapture
            state.tap = candidate.tap
            state.tapFormat = candidate.tapFormat
            state.builtSelection = candidate.builtSelection
            state.boundDevice = candidate.boundDevice
            state.voiceProcessingOn = candidate.voiceProcessingOn
            state.configObserver = candidate.configObserver
            state.nextSample = candidate.nextSample
            state.handoff = (nil, nil)
            Self.publishGraph(candidate.timestampedGraph, in: &state)
            return (true, state.meetingCapture && state.watchedCaptureEpoch != epoch)
        }
        if !accepted {
            Self.closeGraph(&candidate)
        } else {
            log.info("rebuild outcome=ok attempt=\(attempt, privacy: .public)")
            if unwatched { watchCapture(epoch: epoch) }
        }
    }

    private static let rebuildRetries = 8
    private static let rebuildRetryDelay: Duration = .milliseconds(250)

    /// What the watchdog can conclude about the open graph when its deadline fires.
    private enum CaptureLiveness {
        /// A non-zero sample arrived. The device is really producing audio.
        case live
        /// The graph is open and started, and no sample it has produced is non-zero — whether it
        /// never called its tap at all or called it steadily with silence.
        case noSignal
        /// A rebuild is between graphs, so there is nothing to judge yet.
        case pending
        /// A newer `start`, `stop`, or device change owns the input now.
        case superseded
    }

    /// Rebuilds a capture graph that is running but producing no audio, and finishes the stream if
    /// rebuilding cannot fix it.
    ///
    /// `engine.start()` returning without throwing does not mean capture is running, and there are
    /// two ways it silently is not. The tap may never be called at all: with voice processing on a
    /// Bluetooth headset, an output client holding the device in A2DP while VPIO wants HFP leaves
    /// the input unit in a state where nothing throws, no `AVAudioEngineConfigurationChange` is
    /// posted, and `outputFormat` reports a plausible rate, so every property the graph exposes says
    /// healthy. Measured on the owner's Beats with audio playing to them, a graph that started that
    /// way stayed silent for the full 15 s it was watched, while rebuilding it recovered capture.
    /// Or the tap may be called steadily with every sample exactly zero, which is what a muted
    /// device and a closed-lid built-in microphone both deliver, and what wrote a 21 s archive of
    /// digital silence for a meeting whose system audio recorded fine.
    ///
    /// Neither is distinguishable from a live quiet room by any property of the graph, so this
    /// watches what the tap actually forwards. Rebuilding is worth trying for both, because it is
    /// what re-runs the device negotiation. When the budget runs out the stream is finished rather
    /// than left open: a dead stream surfaces as a capture failure, a silent one records nothing and
    /// says nothing.
    private func armCaptureWatchdog(epoch: UInt64, attempt: Int = 0) {
        Task { [weak self] in
            try? await Task.sleep(for: Self.captureSignalDeadline)
            guard let self else { return }
            let (liveness, chunks) = self.state.withLock { state -> (CaptureLiveness, Int) in
                guard state.rebuildEpoch == epoch, state.sink != nil else { return (.superseded, 0) }
                guard let tap = state.tap else { return (.pending, 0) }
                if tap.hasSignal { state.watchedCaptureEpoch = nil }
                return (tap.hasSignal ? .live : .noSignal, tap.deliveredChunks)
            }
            switch liveness {
            case .live, .superseded:
                return
            case .pending:
                // `rebuildGraph` is mid-flight and bounded by its own retries; when it gives up it
                // finishes the sink, which this reads as `superseded` on the next pass. Waiting on it
                // is not evidence of anything, so it does not spend a rebuild.
                self.armCaptureWatchdog(epoch: epoch, attempt: attempt)
            case .noSignal:
                guard attempt < Self.captureRebuildBudget else {
                    log.error(
                        "capture watchdog outcome=dead attempts=\(attempt + 1, privacy: .public) chunks=\(chunks, privacy: .public)"
                    )
                    let sink = self.state.withLock { state -> AsyncStream<AudioChunk>.Continuation? in
                        guard state.rebuildEpoch == epoch else { return nil }
                        let sink = state.sink
                        state.sink = nil
                        return sink
                    }
                    sink?.finish()
                    return
                }
                log.notice(
                    "capture watchdog outcome=rebuild attempt=\(attempt, privacy: .public) chunks=\(chunks, privacy: .public)"
                )
                self.rebuildGraph(epoch: epoch, attempt: 0)
                self.armCaptureWatchdog(epoch: epoch, attempt: attempt + 1)
            }
        }
    }

    private func watchCapture(epoch: UInt64) {
        state.withLock { state in
            state.captureWatchdogArms += 1
            state.watchedCaptureEpoch = epoch
        }
        armCaptureWatchdog(epoch: epoch)
    }

    /// One tap callback is 4 096 frames: 256 ms at the 16 kHz a Bluetooth headset runs in call mode,
    /// 85 ms at a 48 kHz built-in input. A live input delivers its first chunk within one callback
    /// and carries its noise floor from the next one on, so a second is about four callbacks of
    /// headroom at the slowest rate this code sees.
    private static let captureSignalDeadline: Duration = .seconds(1)
    /// Rebuilds to spend before the input is declared dead and the stream finished.
    ///
    /// Rebuilding re-runs the device negotiation, and on the owner's Beats a graph that came up
    /// wrong did recover on a later attempt — the second in one run, the fifth in another. Whether
    /// that is the rebuild working or the device drifting back to health on its own is unresolved,
    /// and repeated VPIO open/close churn appears to make the device *worse*, so this number is a
    /// guess pending a device that reproduces reliably. What is certain is the fallback: when the
    /// budget runs out the stream is finished, which the session turns into a capture failure. That
    /// is the part worth keeping — a dead stream is debuggable, a silent one records nothing and
    /// says nothing.
    private static let captureRebuildBudget = 8

    /// Opens the microphone and returns the chunk stream.
    ///
    /// Permission is asked for *before* the graph is built: starting an engine with an input tap
    /// before TCC has answered fails with `kAUStartIO` (-10867) instead of prompting, which would
    /// surface as an unexplained capture failure the first time a user ever dictated.
    public func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        try await start(bufferingPolicy: .unbounded)
    }

    public func start(
        filter: @escaping @Sendable (AudioChunk, UInt64) -> AudioChunk?
    ) async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        try await start(bufferingPolicy: .unbounded, filter: filter)
    }

    static func filteredSink(
        _ sink: AsyncStream<AudioChunk>.Continuation,
        filter: @escaping @Sendable (AudioChunk, UInt64) -> AudioChunk?
    ) -> @Sendable (AudioChunk, UInt64) -> Void {
        { chunk, hostTime in
            if let admitted = filter(chunk, hostTime) { sink.yield(admitted) }
        }
    }

    /// - Parameter meetingCapture: arms ``armCaptureWatchdog(epoch:attempt:)`` for this capture
    ///   and connects the voice-processing render path in ``openGraph(_:sink:)``. Only meeting
    ///   capture passes `true`. Dictation keeps `main`'s behavior: its audio-lifecycle plan
    ///   (viky-voice `docs/plans/2026-09-23-audio-lifecycle-remediation-v1.md`, Ceiling) records
    ///   "The silence/zero-sample watchdog. The user declined it for this round." A muted device
    ///   therefore ends a dictation as a silent no-speech take, not a rebuild loop.
    func start(
        bufferingPolicy: AsyncStream<AudioChunk>.Continuation.BufferingPolicy,
        timestampSink: (@Sendable (AudioChunk, UInt64) -> Void)? = nil,
        filter: (@Sendable (AudioChunk, UInt64) -> AudioChunk?)? = nil,
        meetingCapture: Bool = false,
        timestamped: TimestampedInputRoute? = nil
    ) async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        await lifecycleLock.acquire()
        do {
            if meetingCapture { try Task.checkCancellation() }
            try await ensurePermission()
            if meetingCapture { try Task.checkCancellation() }

            let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: bufferingPolicy)
            let failure: EngineFailure? = state.withLock { state in
                state.rebuildEpoch &+= 1
                // A restart must not leave the previous consumer waiting on a stream nothing will feed.
                state.sink?.finish()
                state.sink = nil
                state.timestamped?.fail(
                    state.directCapture?.capture.failure() ?? TimestampedInputFailure.superseded)
                state.streamID = UUID()
                do throws(EngineFailure) {
                    // Every start opens a fresh graph. Closing first removes any tap and observer a
                    // start without a stop left behind, so a second tap is never installed.
                    Self.closeGraph(&state)
                    // `closeGraph` cleared the previous capture's timestamp route. Set this start's
                    // route before building the tap or meeting audio is delivered only to the
                    // monitor stream and never reaches its timestamped mailbox.
                    if let filter {
                        state.timestampSink = Self.filteredSink(continuation, filter: filter)
                    } else {
                        state.timestampSink = timestampSink
                    }
                    state.meetingCapture = meetingCapture
                    state.timestamped = timestamped
                    timestamped?.onCancel { [weak self, streamID = state.streamID] in
                        self?.endStream(streamID: streamID)
                    }
                    if let timestamped { state.selection = timestamped.selection }
                    try openGraph(&state, sink: continuation)
                } catch {
                    Self.closeGraph(&state)
                    return error
                }
                state.sink = continuation
                Self.publishGraph(state.timestampedGraph, in: &state)
                if let engine = state.engine {
                    state.configObserver = observeConfiguration(of: engine)
                }
                return nil
            }
            let deliverHeldEvent = state.withLock { state -> (@Sendable () -> Void)? in
                defer { state.heldDeviceEvent = nil }
                return state.heldDeviceEvent
            }
            deliverHeldEvent?()
            if let failure {
                log.error("start outcome=failed error=\(String(describing: failure), privacy: .public)")
                continuation.finish()
                throw failure
            }
            if meetingCapture {
                watchCapture(epoch: state.withLock { $0.rebuildEpoch })
            }
            await lifecycleLock.release()
            log.info("start outcome=ok")
            return stream
        } catch {
            await lifecycleLock.release()
            if let failure = error as? EngineFailure { throw failure }
            throw EngineFailure(
                module: .audioInput,
                kind: .recoverable,
                code: "audio-input-start-failed",
                message: "audio input start failed",
                underlying: "\(error)")
        }
    }

    public func stop() async {
        // `lifecycleLock` serializes this against `start()`, so a stop always closes the graph that
        // is open when it runs; it can never interleave with a successor's start.
        await lifecycleLock.acquire()
        state.withLock { state in
            state.rebuildEpoch &+= 1
            // The graph closes completely. A retained engine is not trusted to release the device
            // once stopped: a retained voice-processing engine was seen holding the microphone, and
            // ducking other apps, for as long as the input sat idle.
            Self.endCapture(&state)
        }
        let deviceRegistration = deviceEventTransitionLock.withLock { _ in
            state.withLock { state -> DeviceEventRegistration? in
                defer { state.deviceEventRegistration = nil }
                return state.deviceEventRegistration
            }
        }
        deviceRegistration?.finish()
        await lifecycleLock.release()
        log.info("stop")
    }

    /// Always `false`. This input owns real hardware, and mixing pushed samples into a live
    /// microphone stream would produce audio no microphone ever heard. The refusal is the point: the
    /// session turns it into `engine.error(code: "push-rejected")` rather than letting pushed audio
    /// vanish into a stream that looks like it took it.
    public func push(_ samples: [Float]) async -> Bool { false }

    /// A single synchronized CoreAudio listener. A second subscriber finishes the first; stopping
    /// the input finishes the surviving stream. The baseline is seeded before installation so the
    /// first actual removal can identify the lost device.
    func installDeviceEvents(
        recipient: @escaping AudioDeviceEventRecipient, ended: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        let (registration, previous, isInstalled) = deviceEventTransitionLock.withLock { _ in
            let registration = DeviceEventRegistration(source: deviceList, recipient: recipient, ended: ended)
            let previous = state.withLock { state -> DeviceEventRegistration? in
                let previous = state.deviceEventRegistration
                state.deviceEventRegistration = registration
                return previous
            }
            return (registration, previous, registration.install())
        }
        previous?.finish()
        if !isInstalled { registration.finish() }
        return { [weak registration] in registration?.finish() }
    }

    // MARK: - The graph

    private func openGraph(
        _ state: inout State, sink: AsyncStream<AudioChunk>.Continuation
    ) throws(EngineFailure) {
        guard let findDirectInput else { return }
        guard
            let outFormat = monoFloat32(at: SampleClock.sampleRate)
        else {
            throw Self.failure("audio-format", "could not build the 16 kHz mono Float32 output format")
        }

        let target = try findDirectInput(state.selection, state.meetingCapture, state.timestamped)
        Self.holdMissingPinEvent(&state)
        if let target {
            try openDirectGraph(&state, on: target, sink: sink, outFormat: outFormat)
        } else if opensGraph {
            try Self.openEngineGraph(&state, sink: sink, outFormat: outFormat)
        }
    }

    private static func holdMissingPinEvent(_ state: inout State) {
        guard case .device(let uid, let modelID) = state.selection,
            state.timestamped?.replacesMissingPin ?? (resolve(state.selection) == nil)
        else { return }
        state.heldDeviceEvent = state.deviceEventRegistration?.holdDelivery(
            of: .deviceLost(AudioDevice(id: uid, name: uid, modelID: modelID)))
    }

    private func openDirectGraph(
        _ state: inout State, on target: DirectInputTarget, sink: AsyncStream<AudioChunk>.Continuation,
        outFormat: AVAudioFormat
    ) throws(EngineFailure) {
        let streamID = state.streamID
        if state.timestamped == nil {
            sink.onTermination = { [weak self] termination in
                guard case .cancelled = termination else { return }
                self?.endStream(streamID: streamID, legacyDirect: true)
            }
        }
        let timestampSink = try Self.boundTimestampSink(
            &state, boundUID: target.deviceUID, isStillBound: target.isStillBound)
        let defaultInput = try target.observeDefault(
            state.selection, route: state.timestamped, graph: state.timestampedGraph)
        if state.timestamped != nil { try target.requireBound() }
        let tap = CaptureTap(
            outFormat: outFormat, sink: sink, startSample: state.nextSample, timestampSink: timestampSink,
            countsLostAudio: state.timestamped != nil)
        let captureID = UUID()
        let capture = try target.open(tap) { [weak self] failure in
            log.error("direct capture stopped error=\(String(describing: failure), privacy: .private)")
            self?.endStream(streamID: streamID, captureID: captureID)
        }
        state.directCapture = (captureID, capture)
        if state.timestamped != nil { try target.requireBound() }
        state.tap = tap
        state.builtSelection = state.selection
        state.boundDevice = (target.deviceID, target.deviceUID, defaultInput)
    }

    private static func boundTimestampSink(
        _ state: inout State, boundUID: String?, isStillBound: @escaping @Sendable () -> Bool
    ) throws(EngineFailure) -> (@Sendable (AudioChunk, UInt64) -> Void)? {
        guard let timestamped = state.timestamped else { return state.timestampSink }
        let graph = try timestamped.graph(boundUID: boundUID, isStillBound: isStillBound)
        state.timestampedGraph = graph
        return timestamped.sink(for: graph)
    }

    private func endStream(streamID: UUID, captureID: UUID? = nil, legacyDirect: Bool = false) {
        Task { [weak self] in
            guard let self else { return }
            await self.lifecycleLock.acquire()
            let epoch = self.state.withLock { state -> UInt64? in
                guard state.streamID == streamID, state.sink != nil, !legacyDirect || state.engine == nil,
                    captureID == nil || state.directCapture?.id == captureID
                else { return nil }
                if captureID != nil, let graph = state.timestampedGraph, !graph.isStillBound() {
                    return Self.claimTimestampedRebuild(&state)
                }
                state.rebuildEpoch &+= 1
                Self.endCapture(&state)
                return nil
            }
            if let epoch { self.rebuildGraph(epoch: epoch, attempt: 0) }
            await self.lifecycleLock.release()
        }
    }

    private static func endCapture(_ state: inout State) {
        let timestamped = state.timestamped
        let handoff = state.handoff
        if let timestamped, state.liveInputBinding != nil {
            timestamped.finish(with: handoff.directFailure?() ?? handoff.openFailure) { closeGraph(&state) }
        } else {
            let direct = state.directCapture?.capture
            closeGraph(&state)
            timestamped?.finish(with: direct?.failure() ?? handoff.directFailure?() ?? handoff.openFailure)
        }
        state.sink?.finish()
        state.sink = nil
    }

    private static func openEngineGraph(
        _ state: inout State, sink: AsyncStream<AudioChunk>.Continuation, outFormat: AVAudioFormat
    ) throws(EngineFailure) {
        let engine = AVAudioEngine()
        // Touching `inputNode` is what instantiates the AUHAL; its audio unit does not exist before.
        let input = engine.inputNode

        let requestedID = try state.timestamped?.deviceToPin(for: state.selection) ?? resolve(state.selection)
        guard let unit = input.audioUnit else {
            throw failure(
                "audio-unit-missing",
                "the input node exposes no audio unit, so the input device cannot be pinned or read")
        }

        // The device the unit is bound to right now, pinned or system default. Reading it from the
        // unit rather than asking for the system default separately is what keeps the answer from
        // racing the binding.
        let binding = try InputUnitBinding.bind(
            InputUnit(unit, isVoiceProcessing: false), pinning: requestedID, selection: state.selection,
            timestamped: state.timestamped)
        let boundID = binding.deviceID
        let timestampSink = try boundTimestampSink(
            &state, boundUID: binding.deviceUID, isStillBound: binding.isStillBound)
        let pinsDefault = state.selection == .systemDefault && binding.pinnedID != nil
        let defaultInput =
            pinsDefault ? state.timestampedGraph.flatMap { state.timestamped?.observeDefaultInput(for: $0) } : nil
        try defaultInput?.requireInstallation()

        // Voice processing only for Bluetooth. It keeps a Bluetooth headset in call mode (HFP) for
        // the whole capture; a plain AUHAL tap reads silence on those devices whenever any output
        // client — the take-start chime, a music app — has the headset in A2DP, because A2DP
        // carries no microphone: macOS switches profiles for AVCaptureSession clients but not for a
        // bare input tap, and an already-open tap never recovers. Every other device gets the plain
        // tap, because a voice-processing unit takes the microphone over from other apps — a call
        // app sharing the built-in microphone becomes nearly inaudible and its playback is ducked.
        let voiceProcessing = binding.needsVoiceProcessing
        if voiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                throw failure(
                    "voice-processing-unavailable",
                    "could not enable voice processing on the capture graph;"
                        + " os_status=\((error as NSError).code); underlying=\(error)")
            }

            // Voice processing ducks every other app's audio for as long as the unit runs. The
            // ducking exists for voice *chat*, where the far end has to stay intelligible; there is
            // no far end here, so it is turned down to the minimum. Advanced ducking stays off — it
            // ducks harder on detected speech, which is precisely when a dictation user is not
            // listening to anything and would only hear the volume move.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false, duckingLevel: .min)
            log.info("graph ducking advanced=false level=min")

            // Pinned again after the enable: pin after enable is the order the Bluetooth capture
            // path was verified with, and the enable reconfigures the input unit.
            if let pinnedID = binding.pinnedID {
                guard let processingUnit = input.audioUnit else {
                    throw failure(
                        "audio-unit-missing",
                        "the voice-processing input node exposes no audio unit, so the input device"
                            + " cannot be pinned")
                }
                try InputUnit(processingUnit, isVoiceProcessing: true).pin(to: pinnedID)
            }

            // Voice processing puts input and output on ONE unit, and its input side only runs
            // while something pulls its render side. A tap-only graph pulls nothing, so `start()`
            // succeeds, no error is thrown, no configuration change is posted, and the tap is simply
            // never called — capture that looks healthy from every property the graph exposes and
            // records silence. Connecting the mixer gives the render side a source. Measured on the
            // owner's Beats, round-robin against a tap-only graph to keep device drift off the
            // comparison: 2 of 8 graphs captured anything without this, 7 of 8 with it. The volume is
            // zeroed because nothing here is meant to be heard; the point is the pull, not the sound.
            // Meeting capture only: dictation keeps `main`'s tap-only graph.
            let outputFormat = engine.outputNode.outputFormat(forBus: 0)
            if !state.meetingCapture {
                log.info("openGraph renderPath=absent reason=dictation")
            } else if outputFormat.sampleRate > 0 {
                let mixer = engine.mainMixerNode
                mixer.outputVolume = 0
                engine.connect(mixer, to: engine.outputNode, format: outputFormat)
            } else {
                // No usable output device. `connect` throws an uncatchable ObjC exception on a 0 Hz
                // format, so the graph goes up tap-only; for meeting capture the watchdog covers the odds.
                log.notice("openGraph renderPath=absent reason=output-format-0hz")
            }
        }
        log.notice(
            "graph voiceProcessing=\(voiceProcessing ? "on" : "off", privacy: .public) device=\(boundID, privacy: .public)"
        )

        // Read the format *after* the pin, never before: the input format belongs to the device, and
        // the configuration-change echo test compares against the bound device's format, not the
        // previous one's.
        let hardwareFormat = input.inputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0 else {
            throw failure("no-input-device", "no usable input device (inputFormat reports 0 Hz)")
        }
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else {
            throw failure("audio-input-format", "no usable processed input format (outputFormat reports 0 Hz)")
        }

        // The accepted tap format is the one line that names a silent-graph bug (2026-09-19: a
        // nine-channel voice-processed layout folded to zeros for four weeks without a trace).
        log.info(
            "graph tapFormat rate=\(Int(inFormat.sampleRate), privacy: .public) channels=\(inFormat.channelCount, privacy: .public) layout=\(inFormat.channelLayout.map { String($0.layoutTag) } ?? "nil", privacy: .public) interleaved=\(inFormat.isInterleaved, privacy: .public)"
        )
        let tap = CaptureTap(
            outFormat: outFormat, sink: sink, startSample: state.nextSample, timestampSink: timestampSink,
            countsLostAudio: state.timestamped != nil)
        let bufferSize = CaptureTap.requestedBufferSize(
            sampleRate: inFormat.sampleRate, timestamped: state.timestamped != nil,
            meetingCapture: state.meetingCapture, voiceProcessing: voiceProcessing)
        input.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { @Sendable buffer, time in
            tap.consume(buffer, hostTime: time.isHostTimeValid ? time.hostTime : 0)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw EngineFailure(
                module: .audioInput,
                kind: .recoverable,
                code: "audio-engine-start",
                message: "AVAudioEngine could not start capture",
                underlying: String(describing: error))
        }
        if state.timestamped != nil {
            do throws(EngineFailure) {
                try binding.confirmStarted { [weak engine] () throws(EngineFailure) in
                    guard let engine, let startedUnit = engine.inputNode.audioUnit else {
                        throw failure("audio-unit-missing", "the started input node exposes no audio unit to verify")
                    }
                    defer { withExtendedLifetime(engine) {} }
                    return try InputUnit(startedUnit, isVoiceProcessing: voiceProcessing).device()
                }
            } catch {
                input.removeTap(onBus: 0)
                engine.stop()
                throw error
            }
            state.liveInputBinding = binding
        }

        state.engine = engine
        state.tap = tap
        state.tapFormat = inFormat
        state.builtSelection = state.selection
        state.boundDevice = (boundID, binding.deviceUID, defaultInput)
        state.voiceProcessingOn = voiceProcessing
    }

    /// Whether the system default input moved to a device on the other side of the Bluetooth line
    /// from the one the graph decided voice processing for. The unit itself is not asked: with voice
    /// processing on it can answer with its aggregate, which is never Bluetooth, and every restart
    /// of a Bluetooth take would become a rebuild. A pinned selection does not follow the default,
    /// and a read that fails is not a mismatch: the restart goes ahead, and a restart that fails
    /// rebuilds anyway.
    private static func voiceProcessingMismatch(_ state: State) -> Bool {
        guard state.selection == .systemDefault,
            let bound = state.boundDevice?.id,
            let current = AudioDeviceCatalog.defaultInputDeviceID(),
            current != bound
        else { return false }
        return AudioDeviceCatalog.isBluetooth(current) != state.voiceProcessingOn
    }

    /// Tears the graph down and parks the sample cursor. Idempotent — a closed graph closes again to
    /// nothing, which is what makes `stop()` idempotent too.
    private static func closeGraph(_ state: inout State) {
        if let graph = state.timestampedGraph { state.timestamped?.discardOpening(graph) }
        state.liveInputBinding?.invalidate()
        state.liveInputBinding = nil
        if let observer = state.configObserver {
            NotificationCenter.default.removeObserver(observer.raw)
            state.configObserver = nil
        }
        state.engine?.inputNode.removeTap(onBus: 0)
        state.engine?.stop()
        state.directCapture?.capture.stop()
        (state.directCapture, state.handoff) = (nil, (nil, nil))
        // Read the cursor only once the engine is down: after `removeTap` and `stop`, the tap thread
        // is finished with it, so the next graph resumes from exactly where this one left off.
        if let tap = state.tap { state.nextSample = tap.position }
        state.engine = nil
        state.tap = nil
        state.tapFormat = nil
        state.builtSelection = nil
        state.boundDevice = nil
        state.voiceProcessingOn = false
        state.timestampSink = nil
        state.meetingCapture = false
        (state.timestamped, state.timestampedGraph) = (nil, nil)
    }

    private static func publishGraph(_ graph: TimestampedInputRoute.Graph?, in state: inout State) {
        state.timestampedGraph = graph
        if let graph {
            state.timestamped?.activate(graph, followsDefault: state.selection == .systemDefault)
            if state.boundDevice?.defaultInput != nil { state.timestamped?.recheck(graph) }
        }
        state.directCapture?.capture.beginDelivery()
    }

    /// viky-voice's pinning order, ported: the exact UID when that device is present, else the first
    /// device of the same model — a microphone that came back under a new UID — else the system
    /// default, which is `nil` here and means "leave the input unit's device alone".
    private static func resolve(_ selection: AudioDeviceSelection) -> AudioDeviceID? {
        AudioDeviceCatalog.resolve(selection, scope: nil)
    }

    /// Every capture failure is recoverable: it fails the turn through the machine's `captureFailed`
    /// path and leaves the session alive to try the next one.
    private static func failure(_ code: String, _ message: String) -> EngineFailure {
        EngineFailure(module: .audioInput, kind: .recoverable, code: code, message: message)
    }
}
