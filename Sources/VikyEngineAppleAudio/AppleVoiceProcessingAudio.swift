import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization
import VikyEngineAppleSupport
import VikyEngineCore
import os

private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "audio-input")

/// A speakerphone-safe duplex built on one Apple VPIO unit.
///
/// This type conforms to neither audio protocol. Its ``input`` and ``output`` properties are
/// distinct side objects that forward to this shared core, because VPIO has one current-device
/// property and the input/output contracts otherwise share incompatible witnesses. Voice-processing
/// convergence takes a short warm-up on macOS; consumers should suppress VAD-triggered barge-in for
/// a brief start window rather than expecting this engine to guess a server-side VAD policy.
///
/// `@unchecked Sendable` is intentional: mutable lifecycle state is guarded by `state`, while the
/// tap converter and cursor are owned by one serial tap callback. No shipped path currently uses
/// this duplex; it remains available for construction and focused audio tests. No test in this package enables
/// voice processing; doing so from `swift test` can fail during AU initialization with `kAUInitialize
/// -10875` outside an application context.
public final class AppleVoiceProcessingAudio: @unchecked Sendable {
    private enum Side {
        case input
        case output

        var module: ModuleKind {
            switch self {
            case .input: return .audioInput
            case .output: return .audioOutput
            }
        }
    }

    private struct State: @unchecked Sendable {
        let engine: AVAudioEngine
        var selection: AudioDeviceSelection = .systemDefault
        var graphConfigured = false
        var graphRate: Double?
        var tapFormat: AVAudioFormat?
        var converterOutputFormat: AVAudioFormat?
        var captureTap: CaptureTap?
        var captureSink: AsyncStream<AudioChunk>.Continuation?
        var captureActive = false
        var configObserver: ObserverToken?
    }

    private let state: Mutex<State>
    private let playback: PlaybackCore
    private let deviceSnapshot: AudioDeviceCatalogSnapshot?
    private let deviceEventSource: AppleAudioInput

    /// The output side's level stream (see ``VoiceProcessingOutputSide/levelEvents()``).
    fileprivate func playbackLevelEvents() -> AsyncStream<AudioLevelSample> {
        playback.levelEvents()
    }

    /// The capture side of the duplex. The side retains its owner and is vended lazily so a side
    /// obtained from a temporary `AppleVoiceProcessingAudio()` keeps the duplex alive without a
    /// retain cycle.
    public var input: any AudioInput { VoiceProcessingInputSide(owner: self) }
    /// The playback side of the duplex, vended with the same ownership rule as ``input``.
    public var output: any AudioOutput { VoiceProcessingOutputSide(owner: self) }

    public convenience init() {
        self.init(deviceSnapshot: nil)
    }

    init(deviceSnapshot: AudioDeviceCatalogSnapshot?) {
        let engine = AVAudioEngine()
        self.state = Mutex(State(engine: engine))
        self.playback = PlaybackCore(engine: engine)
        self.deviceSnapshot = deviceSnapshot
        self.deviceEventSource = AppleAudioInput()
        // Playback that drains, flushes, or fails with capture closed leaves nothing using the
        // graph; the core reports it and the duplex decides whether to tear down.
        playback.onIdle = { [weak self] in self?.teardownIfIdle() }
    }

    // MARK: - Side forwarding

    fileprivate func inputDevices() throws(EngineFailure) -> [AudioDevice] {
        if let deviceSnapshot { return deviceSnapshot.input }
        return try AudioDeviceCatalog.devices(scope: .input)
    }

    fileprivate func outputDevices() throws(EngineFailure) -> [AudioDevice] {
        if let deviceSnapshot { return deviceSnapshot.output }
        return try AudioDeviceCatalog.devices(scope: .output)
    }

    fileprivate func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        deviceEventSource.deviceEvents()
    }

    fileprivate func boundDeviceUID() async -> String? {
        state.withLock { state in
            guard let unit = state.engine.inputNode.audioUnit else { return nil }
            var deviceID: AudioDeviceID = 0
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            guard
                AudioUnitGetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global, 0, &deviceID, &size) == noErr
            else { return nil }
            return (try? AudioDeviceCatalog.devices(scope: .input))?.first {
                AudioDeviceCatalog.audioDeviceID(forUID: $0.id, scope: .input) == deviceID
            }?.id
        }
    }

    fileprivate func setPreferredDevice(_ selection: AudioDeviceSelection) async {
        state.withLock { state in
            state.selection = selection
        }
        await playback.setPreferredDevice(selection)
    }

    fileprivate func startCapture() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        do {
            try await MicPermission.ensure()
        } catch let failure as EngineFailure {
            throw failure
        } catch {
            throw EngineFailure(
                module: .audioInput,
                kind: .recoverable,
                code: "mic-permission-cancelled",
                message: "microphone permission wait was cancelled",
                underlying: "\(error)")
        }
        _ = try AudioDeviceCatalog.resolvedInput(for: state.withLock { $0.selection })
        // Remove a previous tap and finish its outward stream before installing the successor.
        await stopCapture()

        let (stream, sink) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .unbounded)
        let failure: EngineFailure? = state.withLock { state in
            do throws(EngineFailure) {
                try configureGraphLocked(
                    &state,
                    playbackRate: state.graphRate ?? SampleClock.sampleRate,
                    side: .input,
                    captureSink: sink)
                try installCaptureTapLocked(&state, sink: sink)
                state.captureSink = sink
                state.captureActive = true
                return nil
            } catch {
                return error
            }
        }
        if let failure {
            sink.finish()
            throw failure
        }
        return stream
    }

    fileprivate func stopCapture() async {
        var tap: CaptureTap?
        var sink: AsyncStream<AudioChunk>.Continuation?
        var engine: AVAudioEngine?
        state.withLock { state in
            tap = state.captureTap
            state.captureTap = nil
            sink = state.captureSink
            state.captureSink = nil
            state.captureActive = false
            engine = state.engine
        }
        if let tap, let engine { tap.remove(from: engine) }
        sink?.finish()
        await deviceEventSource.stop()
        teardownIfIdle()
    }

    fileprivate func pushCapture(_ samples: [Float]) async -> Bool {
        _ = samples
        return false
    }

    fileprivate func beginOutput(sampleRate: Double) async throws(EngineFailure) {
        try AudioOutputValidation.validateRate(sampleRate)
        let failure: EngineFailure? = state.withLock { state in
            do throws(EngineFailure) {
                try configureGraphLocked(&state, playbackRate: sampleRate, side: .output)
                // The synchronous entry makes graph adoption and logical utterance opening one
                // owner-locked lifecycle edge; teardown cannot cut between the two.
                try playback.beginUtteranceNow(sampleRate: sampleRate)
                return nil
            } catch {
                return error
            }
        }
        if let failure { throw failure }
    }

    fileprivate func enqueueOutput(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        try await playback.enqueue(samples, sampleRate: sampleRate)
    }

    fileprivate func finishOutput() async throws(EngineFailure) -> UtteranceOutcome {
        try await playback.finishUtterance()
    }

    fileprivate func flushOutput() async -> Double {
        await playback.flush()
    }

    fileprivate func stopOutput() async {
        _ = playback.flushNow()
        // Capture may still own the duplex graph. Stop only playback metering here; the graph
        // teardown remains with `teardownIfIdle()` once both sides are closed.
        playback.stopMeteringNow()
        teardownIfIdle()
    }

    // MARK: - VPIO graph

    /// Configures both directions while the engine is stopped. The first side to request a graph
    /// pays the VP enable cost (the measured enable call blocks for about 0.8 s on the receipt
    /// machine); later side starts only install/remove their tap or reconnect the player upstream
    /// of the mixer. Tests must never call this path: AU initialization can fail with
    /// `kAUInitialize -10875` outside an application context.
    private func configureGraphLocked(
        _ state: inout State,
        playbackRate: Double,
        side: Side,
        captureSink: AsyncStream<AudioChunk>.Continuation? = nil
    ) throws(EngineFailure) {
        if state.graphConfigured {
            if let captureSink {
                try installCaptureTapLocked(&state, sink: captureSink)
            }
            if !state.engine.isRunning {
                do {
                    try state.engine.start()
                } catch {
                    if captureSink != nil, let tap = state.captureTap {
                        tap.remove(from: state.engine)
                        state.captureTap = nil
                    }
                    throw Self.failure(
                        module: .aec,
                        code: "voice-processing-unavailable",
                        message: "voice-processing graph could not restart; OSStatus/error \(error)")
                }
            }
            return
        }

        let engine = state.engine
        // Touching inputNode is deliberately confined to this VPIO path. Plain output never calls
        // it because doing so instantiates the input unit and lights the mic indicator for the
        // process after permission has been granted.
        let input = engine.inputNode
        guard !input.isVoiceProcessingEnabled else {
            try configureRemainingGraphLocked(
                &state,
                playbackRate: playbackRate,
                side: side,
                captureSink: captureSink)
            return
        }

        do {
            try input.setVoiceProcessingEnabled(true)
        } catch let failure as EngineFailure {
            throw failure
        } catch {
            throw Self.failure(
                module: .aec,
                code: "voice-processing-unavailable",
                message: "voice processing could not be enabled; os_status=\((error as NSError).code);"
                    + " swift test CLI contexts can fail AU initialization with kAUInitialize -10875;"
                    + " underlying=\(error)")
        }

        // Same call as ``AppleAudioInput``: voice processing ducks every other app's audio while
        // the unit runs, and a dictation take has no far end whose intelligibility that protects.
        // Minimum level, advanced ducking off.
        input.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                enableAdvancedDucking: false, duckingLevel: .min)
        log.info("duplex ducking advanced=false level=min")

        try configureRemainingGraphLocked(
            &state,
            playbackRate: playbackRate,
            side: side,
            captureSink: captureSink)
    }

    private func configureRemainingGraphLocked(
        _ state: inout State,
        playbackRate: Double,
        side: Side,
        captureSink: AsyncStream<AudioChunk>.Continuation?
    ) throws(EngineFailure) {
        let engine = state.engine
        let input = engine.inputNode

        if state.tapFormat == nil || state.converterOutputFormat == nil {
            guard let unit = input.audioUnit else {
                throw Self.failure(
                    module: side.module,
                    code: "audio-input-device",
                    message: "the VPIO input node exposes no audio unit for the selected device")
            }
            if let deviceID = Self.resolve(state.selection) {
                let status = pinAudioDevice(unit, deviceID: deviceID)
                guard status == noErr else {
                    throw Self.failure(
                        module: side.module,
                        code: "audio-\(side == .input ? "input" : "output")-device",
                        message: "could not pin VPIO device_id=\(deviceID) (OSStatus \(status))")
                }
            }

            // `inputFormat` belongs to the hardware side and is retained only for the no-device
            // guard. The tap format comes from the processed output side.
            let hardwareFormat = input.inputFormat(forBus: 0)
            guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
                throw Self.failure(
                    module: .audioInput,
                    code: "no-input-device",
                    message: "no usable VPIO input device (inputFormat rate=\(hardwareFormat.sampleRate),"
                        + " channels=\(hardwareFormat.channelCount))")
            }
            try prepareCaptureFormatLocked(&state)
        }

        let output = engine.outputNode
        guard output.audioUnit != nil else {
            throw Self.failure(
                module: side.module,
                code: "audio-output-device",
                message: "the VPIO output node exposes no audio unit for the selected device")
        }
        let mixer = engine.mainMixerNode
        guard let playbackFormat = monoFloat32(at: playbackRate) else {
            throw Self.failure(
                module: .audioOutput,
                code: "audio-output-format",
                message: "could not build VPIO playback format asked_rate=\(playbackRate), channels=1")
        }
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: mixer, format: playbackFormat)
        engine.connect(mixer, to: output, format: nil)

        if let captureSink {
            try installCaptureTapLocked(&state, sink: captureSink)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            if captureSink != nil, let tap = state.captureTap {
                tap.remove(from: engine)
                state.captureTap = nil
            }
            engine.detach(player)
            throw Self.failure(
                module: side.module,
                code: "audio-engine-start",
                message: "VPIO engine could not start (OSStatus/error \(error))")
        }

        state.graphConfigured = true
        state.graphRate = playbackRate
        state.configObserver = makeConfigObserver(for: engine) { [weak self] engineID in
            self?.handleConfigurationChange(of: engineID)
        }
        playback.adoptPreparedGraph(playerNode: player, mixerNode: mixer, connectedRate: playbackRate)
    }

    /// Records the input node's current processed format as the tap format. The tap builds its own
    /// converter from each buffer it receives, so only the format is validated here.
    private func prepareCaptureFormatLocked(_ state: inout State) throws(EngineFailure) {
        let tapFormat = state.engine.inputNode.outputFormat(forBus: 0)
        guard tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            throw Self.failure(
                module: .audioInput,
                code: "audio-input-format",
                message: "VPIO tap format is unusable; rate=\(tapFormat.sampleRate),"
                    + " channels=\(tapFormat.channelCount)")
        }
        if tapFormat.channelCount > 2, tapFormat.channelLayout == nil {
            throw Self.failure(
                module: .aec,
                code: "voice-processing-format",
                message: "VPIO tap format has no channel layout; rate=\(tapFormat.sampleRate),"
                    + " channels=\(tapFormat.channelCount), layout=nil")
        }
        guard let outputFormat = monoFloat32(at: SampleClock.sampleRate) else {
            throw Self.failure(
                module: .audioInput,
                code: "audio-format",
                message: "could not build VPIO capture format asked_rate=16000, channels=1")
        }
        state.tapFormat = tapFormat
        state.converterOutputFormat = outputFormat
    }

    /// The graph can outlive a capture while an utterance plays, and a configuration change in that
    /// window ends the capture without tearing the graph down. The tap format is therefore re-read
    /// whenever it is missing or no longer matches what the input produces; a capture that cannot
    /// get a tap throws rather than returning a stream nothing feeds.
    private func installCaptureTapLocked(
        _ state: inout State,
        sink: AsyncStream<AudioChunk>.Continuation
    ) throws(EngineFailure) {
        guard state.captureTap == nil else { return }
        if state.converterOutputFormat == nil
            || state.tapFormat != state.engine.inputNode.outputFormat(forBus: 0)
        {
            try prepareCaptureFormatLocked(&state)
        }
        guard let tapFormat = state.tapFormat,
            let outputFormat = state.converterOutputFormat
        else {
            throw Self.failure(
                module: .audioInput,
                code: "audio-input-format",
                message: "VPIO capture format is missing after it was re-read")
        }

        let tap = CaptureTap(
            outFormat: outputFormat,
            sink: sink,
            startSample: 0)
        state.engine.inputNode.installTap(
            onBus: 0,
            bufferSize: 4_096,
            format: tapFormat
        ) { @Sendable buffer, _ in
            tap.consume(buffer)
        }
        state.captureTap = tap
    }

    /// Runs entirely under the duplex lock, so a capture start or an output begin that arrives
    /// meanwhile waits for it and then configures a fresh graph instead of failing. With no
    /// utterance open no playback continuation is pending, so nothing is resumed under the lock; the
    /// lock order is the same as ``beginOutput(sampleRate:)``'s, duplex `state` → playback. The
    /// playback level subscription is left alone: a consumer subscribes before it begins the next
    /// utterance.
    private func teardownIfIdle() {
        let observer: ObserverToken? = state.withLock { state in
            guard state.graphConfigured,
                !state.captureActive,
                !playback.isUtteranceOpen
            else { return nil }
            let observer = state.configObserver
            state.configObserver = nil
            playback.discardIdleGraphNow()
            state.engine.stop()
            // The engine is kept for the duplex's lifetime, so disabling voice processing is the
            // only release left: a stopped engine that kept it on was seen holding the microphone
            // while idle. The next graph configuration enables it again.
            do {
                try state.engine.inputNode.setVoiceProcessingEnabled(false)
            } catch {
                log.error(
                    "duplex teardown voiceProcessing=still-on os_status=\((error as NSError).code, privacy: .public) error=\(String(describing: error), privacy: .public)"
                )
            }
            state.graphConfigured = false
            state.graphRate = nil
            state.tapFormat = nil
            state.converterOutputFormat = nil
            return observer
        }
        if let observer { NotificationCenter.default.removeObserver(observer.raw) }
    }

    private func handleConfigurationChange(of engineID: ObjectIdentifier) {
        var tap: CaptureTap?
        var sink: AsyncStream<AudioChunk>.Continuation?
        var engineToRestart: AVAudioEngine?
        var shouldTeardown = false
        state.withLock { state in
            guard ObjectIdentifier(state.engine) == engineID, state.graphConfigured else { return }
            guard state.captureActive else { return }
            let verdict = ConfigChangeVerdict.evaluate(
                tapFormat: state.tapFormat,
                currentFormat: state.engine.inputNode.outputFormat(forBus: 0),
                engineIsRunning: state.engine.isRunning,
                captureActive: state.captureActive)
            switch verdict {
            case .ignore:
                return
            case .restart:
                engineToRestart = state.engine
                return
            case .endStream:
                tap = state.captureTap
                state.captureTap = nil
                sink = state.captureSink
                state.captureSink = nil
                state.captureActive = false
                shouldTeardown = !playback.isUtteranceOpen
            }
        }
        if let engineToRestart, (try? engineToRestart.start()) != nil { return }
        tap?.remove(from: state.withLock { $0.engine })
        sink?.finish()
        if shouldTeardown { teardownIfIdle() }
    }

    private static func resolve(_ selection: AudioDeviceSelection) -> AudioDeviceID? {
        AudioDeviceCatalog.resolve(selection, scope: .input)
    }

    private static func failure(
        module: ModuleKind,
        code: String,
        message: String
    ) -> EngineFailure {
        EngineFailure(module: module, kind: .recoverable, code: code, message: message)
    }
}

// MARK: - Protocol side objects

private final class VoiceProcessingInputSide: AudioInput, @unchecked Sendable {
    private let owner: AppleVoiceProcessingAudio

    init(owner: AppleVoiceProcessingAudio) { self.owner = owner }

    func devices() async throws(EngineFailure) -> [AudioDevice] {
        return try owner.inputDevices()
    }

    /// VPIO input and output are one audio unit with one current-device property; this side's pin
    /// therefore forwards to the duplex-wide selection rather than pretending to own a second pin.
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {
        await owner.setPreferredDevice(selection)
    }

    func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        owner.deviceEvents()
    }

    func boundDeviceUID() async -> String? {
        await owner.boundDeviceUID()
    }

    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        try await owner.startCapture()
    }

    func stop() async {
        await owner.stopCapture()
    }

    func push(_ samples: [Float]) async -> Bool {
        await owner.pushCapture(samples)
    }
}

private final class VoiceProcessingOutputSide: AudioOutput, @unchecked Sendable {
    private let owner: AppleVoiceProcessingAudio

    init(owner: AppleVoiceProcessingAudio) { self.owner = owner }

    func devices() async throws(EngineFailure) -> [AudioDevice] {
        return try owner.outputDevices()
    }

    /// VPIO input and output are one audio unit with one current-device property; this side's pin
    /// therefore forwards to the duplex-wide selection rather than pretending to own a second pin.
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {
        await owner.setPreferredDevice(selection)
    }

    /// The AEC path is where playback metering matters most — an inherited empty default here would
    /// be indistinguishable from silence.
    func levelEvents() -> AsyncStream<AudioLevelSample> {
        owner.playbackLevelEvents()
    }

    func beginUtterance(sampleRate: Double) async throws(EngineFailure) {
        try await owner.beginOutput(sampleRate: sampleRate)
    }

    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        try await owner.enqueueOutput(samples, sampleRate: sampleRate)
    }

    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        try await owner.finishOutput()
    }

    @discardableResult
    func flush() async -> Double {
        await owner.flushOutput()
    }

    func stop() async {
        await owner.stopOutput()
    }
}
