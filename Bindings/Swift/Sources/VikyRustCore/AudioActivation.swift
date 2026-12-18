import Synchronization
import VikyEngineAppleAudio
import VikyEngineCore

public struct ActivationPolicy: Sendable, Equatable {
    public var speechThresholdDBFS: Float
    public var windowSamples: Int
    public var attackSamples: Int
    public var hangoverSamples: Int
    public var preRollSamples: Int

    public init(
        speechThresholdDBFS: Float, windowSamples: Int, attackSamples: Int, hangoverSamples: Int,
        preRollSamples: Int = 0
    ) {
        self.speechThresholdDBFS = speechThresholdDBFS
        self.windowSamples = windowSamples
        self.attackSamples = attackSamples
        self.hangoverSamples = hangoverSamples
        self.preRollSamples = preRollSamples
    }

    func validate() throws(EngineFailure) {
        guard (1...Int(UInt32.max)).contains(windowSamples) else {
            throw audioFailure(
                "input-activation-policy", "window_samples=\(windowSamples), allowed 1...\(UInt32.max)")
        }
        let durations = [
            ("attack_samples", attackSamples), ("hangover_samples", hangoverSamples),
            ("pre_roll_samples", preRollSamples),
        ]
        for (name, samples) in durations where samples < 0 {
            throw audioFailure("input-activation-policy", "\(name)=\(samples), allowed >= 0")
        }
    }
}

public enum SpeechEndCause: Sendable, Equatable {
    case silence
    case stopped
    case disarmed
    case failed(EngineFailure)
}

public enum SpeechEdge: Sendable {
    case started(SpeechUtterance, atSample: Int64)
    case ended(atSample: Int64, SpeechEndCause)
}

public final class SpeechMonitor: Sendable {
    private let arbiter: InputArbiter
    private let source: InputPacketSource
    private let capacitySamples: Int
    private let sharedBudget: AudioSampleBudget?
    private let activator: SpeechActivator
    private let listener: SpeechListener
    private let capture = Mutex<InputCapture?>(nil)

    public init(
        arbiter: InputArbiter, source: InputPacketSource, capacitySamples: Int, policy: ActivationPolicy,
        within sharedBudget: AudioSampleBudget? = nil
    ) throws(EngineFailure) {
        guard policy.preRollSamples <= capacitySamples else {
            throw audioFailure(
                "input-activation-policy",
                "pre_roll_samples=\(policy.preRollSamples), allowed <= capacity_samples=\(capacitySamples)")
        }
        self.arbiter = arbiter
        self.source = source
        self.capacitySamples = capacitySamples
        self.sharedBudget = sharedBudget
        let preRollBudget = try AudioSampleBudget(limitSamples: max(1, policy.preRollSamples), within: sharedBudget)
        self.activator = try SpeechActivator(policy: policy, budget: preRollBudget)
        self.listener = SpeechListener(
            activator: activator,
            budget: try AudioSampleBudget(limitSamples: capacitySamples, within: sharedBudget))
    }

    deinit {
        capture.withLock { $0 }?.cancel()
    }

    public var levelDBFS: Float? { listener.levelDBFS }

    public var captureOutcome: CaptureOutcome {
        capture.withLock { $0 }?.outcome ?? CaptureOutcome()
    }

    public func arm(on selection: AudioDeviceSelection) async throws(EngineFailure) -> AsyncStream<SpeechEdge> {
        let armed = InputCapture(
            arbiter: arbiter, source: source, selection: selection, capacitySamples: capacitySamples,
            sharedBudget: sharedBudget, activator: activator,
            deliver: { [listener] admitted, capture in listener.hear(admitted.events, from: capture) },
            deviceEventRecipient: { [listener] in listener.deviceEventRecipient() },
            deviceEventsEnded: { [listener] in listener.endDeviceEvents() },
            finished: { [listener] failure in listener.close(failure) })
        let isFirst = capture.withLock { capture in
            guard capture == nil else { return false }
            capture = armed
            return true
        }
        guard isFirst else {
            throw audioFailure("input-activation-in-use", "a SpeechMonitor arms once; create another to listen again")
        }
        let edges = listener.open { armed.cancel() }
        try await armed.open()
        return edges
    }

    public func disarm() async {
        guard let capture = capture.withLock({ $0 }) else { return }
        capture.exclusively { listener.refuseNewSpeech() }
        await capture.stop()
    }

    public func setPaused(_ paused: Bool) -> Bool {
        guard let capture = capture.withLock({ $0 }), capture.setPaused(paused) else { return false }
        if paused { listener.forgetLevel() }
        return true
    }
}

public final class SpeechUtterance: AudioInput {
    private let speech: Speech
    private let listener: SpeechListener
    private let capture: InputCapture
    private let hasStarted = Atomic<Bool>(false)

    fileprivate init(speech: Speech, listener: SpeechListener, capture: InputCapture) {
        self.speech = speech
        self.listener = listener
        self.capture = capture
    }

    deinit {
        Task { [speech, listener, capture] in listener.stop(speech, in: capture) }
    }

    public func devices() async throws(EngineFailure) -> [AudioDevice] {
        try await capture.source.devices()
    }

    public func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        listener.deviceEvents(of: speech)
    }

    public func boundDeviceUID() async -> String? {
        capture.boundDeviceUID
    }

    public func setPreferredDevice(_ selection: AudioDeviceSelection) async {
        await capture.switchDevice(to: selection)
    }

    public func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        guard !hasStarted.exchange(true, ordering: .relaxed) else {
            throw audioFailure("speech-utterance-used", "an utterance is read once; wait for the next one")
        }
        return AsyncStream(
            unfolding: { [speech] in await speech.handoff.next() },
            onCancel: { [speech, listener, capture] in
                speech.handoff.discard()
                listener.stop(speech, in: capture)
            })
    }

    public func stop() async {
        listener.stop(speech, in: capture)
    }

    public func push(_ samples: [Float]) async -> Bool { false }
}

extension SpeechUtterance: LeaseBoundInput, CaptureOutcomeReporting {
    var captureFailure: EngineFailure? { speech.failure }
}

private final class Speech: Sendable {
    let handoff: AudioHandoff
    let deviceEvents = DeviceEventRelay()
    private let storedFailure = Mutex<EngineFailure?>(nil)

    init(budget: AudioSampleBudget) {
        self.handoff = AudioHandoff(budget: budget)
    }

    var failure: EngineFailure? { storedFailure.withLock { $0 } }

    func fail(_ failure: EngineFailure) {
        storedFailure.withLock { $0 = failure }
        handoff.finish()
    }
}

private final class SpeechListener: Sendable {
    private struct State {
        var levelDBFS: Float?
        var edges: AsyncStream<SpeechEdge>.Continuation?
        var current: Speech?
        var capturedTo: Int64?
        var isAbandoned = false
        var hearsDeviceEvents = true
    }

    private let activator: SpeechActivator
    private let budget: AudioSampleBudget
    private let state = Mutex(State())

    init(activator: SpeechActivator, budget: AudioSampleBudget) {
        self.activator = activator
        self.budget = budget
    }

    var levelDBFS: Float? { state.withLock { $0.levelDBFS } }

    func open(abandoned: @escaping @Sendable () -> Void) -> AsyncStream<SpeechEdge> {
        let (stream, edges) = AsyncStream<SpeechEdge>.makeStream()
        edges.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            self?.state.withLock { $0.isAbandoned = true }
            abandoned()
        }
        state.withLock { $0.edges = edges }
        return stream
    }

    func hear(_ events: [ActivationEvent], from capture: InputCapture) -> EngineFailure? {
        state.withLock { state in
            for event in events {
                if let failure = hear(event, from: capture, in: &state) { return failure }
            }
            return nil
        }
    }

    func deviceEventRecipient() -> AudioDeviceEventHandler? {
        guard let speech = state.withLock({ $0.current }) else { return nil }
        return { event in self.deliver(event, to: speech) }
    }

    private func deliver(_ event: AudioDeviceEvent, to speech: Speech) {
        state.withLock { state in
            guard state.current === speech else { return }
            speech.deviceEvents.send(event)
        }
    }

    func deviceEvents(of speech: Speech) -> AsyncStream<AudioDeviceEvent> {
        state.withLock { state in
            guard state.hearsDeviceEvents, state.current === speech else { return AsyncStream { $0.finish() } }
            return speech.deviceEvents.subscribe()
        }
    }

    func endDeviceEvents() {
        state.withLock { state in
            state.hearsDeviceEvents = false
            state.current?.deviceEvents.finish()
        }
    }

    func stop(_ speech: Speech, in capture: InputCapture) {
        capture.exclusively {
            state.withLock { state in
                guard state.current === speech else { return }
                activator.stop()
                end(.stopped, in: &state)
                speech.deviceEvents.finish()
                state.current = nil
                activator.drained()
            }
        }
        speech.handoff.finish()
    }

    func refuseNewSpeech() {
        state.withLock { state in
            if state.capturedTo == nil { activator.disarm() }
        }
    }

    func forgetLevel() {
        state.withLock { $0.levelDBFS = nil }
    }

    func close(_ failure: EngineFailure?) {
        let edges = state.withLock { state in
            activator.disarm()
            let interrupted = state.capturedTo == nil ? nil : state.current
            end(failure.map(SpeechEndCause.failed) ?? .disarmed, in: &state)
            if let failure {
                interrupted?.fail(failure)
            } else if state.isAbandoned {
                interrupted?.handoff.finish()
            }
            state.levelDBFS = nil
            defer { state.edges = nil }
            return state.edges
        }
        edges?.finish()
    }

    private func hear(
        _ event: ActivationEvent, from capture: InputCapture, in state: inout State
    ) -> EngineFailure? {
        switch event {
        case .level(let dbfs):
            if !dbfs.isNaN { state.levelDBFS = dbfs }
            return nil
        case .started(let atSample, let preRoll):
            let speech = Speech(budget: budget)
            state.current?.deviceEvents.finish()
            state.current = speech
            state.capturedTo = atSample
            let utterance = SpeechUtterance(speech: speech, listener: self, capture: capture)
            state.edges?.yield(.started(utterance, atSample: atSample))
            return preRoll.flatMap { speech.handoff.push([$0]) }
        case .audio(let chunk):
            guard let speech = state.current else { return nil }
            state.capturedTo = chunk.startSample + Int64(chunk.samples.count)
            return speech.handoff.push([chunk])
        case .ended(let atSample, let cause):
            state.capturedTo = atSample
            end(cause, in: &state)
            return nil
        }
    }

    private func end(_ cause: SpeechEndCause, in state: inout State) {
        guard let capturedTo = state.capturedTo else { return }
        state.capturedTo = nil
        state.edges?.yield(.ended(atSample: capturedTo, cause))
    }
}
