import VikyEngineCore

@MainActor
public final class MicrophoneHandoff {
    private var transitions: [CompletionLatch] = []

    public init() {}

    public func begin() -> CompletionLatch {
        let transition = CompletionLatch()
        transitions.removeAll { $0.isSettled }
        transitions.append(transition)
        return transition
    }

    public func waitForEarlierTakes() async {
        while let transition = transitions.first(where: { !$0.isSettled }) { await transition.wait() }
    }
}

public struct OpenCapture: Sendable {
    public let session: RustSession
    public let events: AsyncStream<EngineEvent>

    public nonisolated(nonsending) init(
        input: any AudioInput, stt: (any STTEngine)? = nil, policy: SessionPolicy = SessionPolicy(),
        budget: SessionBudget = SessionBudget()
    ) async throws(EngineFailure) {
        session = try RustSession(
            modules: EngineModules(audio: input, stt: stt), policy: policy, budget: budget)
        events = await session.events()
    }
}

@MainActor
public final class CaptureRuntime {
    public let handoff = MicrophoneHandoff()
    private let arbiter: InputArbiter
    private let source: InputPacketSource
    private let capacitySamples: Int
    private let inputBudget: AudioSampleBudget?
    private let sessionBudget: SessionBudget

    public init(
        arbiter: InputArbiter, source: InputPacketSource, capacitySamples: Int,
        inputBudget: AudioSampleBudget? = nil, sessionBudget: SessionBudget = SessionBudget()
    ) {
        self.arbiter = arbiter
        self.source = source
        self.capacitySamples = capacitySamples
        self.inputBudget = inputBudget
        self.sessionBudget = sessionBudget
    }

    public func makeInput() throws(EngineFailure) -> LeasedAudioInput {
        try LeasedAudioInput(
            arbiter: arbiter, source: source, capacitySamples: capacitySamples, within: inputBudget)
    }

    public func makeMonitor(policy: ActivationPolicy) throws(EngineFailure) -> SpeechMonitor {
        try SpeechMonitor(
            arbiter: arbiter, source: source, capacitySamples: capacitySamples, policy: policy,
            within: inputBudget)
    }

    public func open(
        input: any AudioInput, stt: (any STTEngine)? = nil, policy: SessionPolicy = SessionPolicy()
    ) async throws(EngineFailure) -> OpenCapture {
        try await OpenCapture(input: input, stt: stt, policy: policy, budget: sessionBudget)
    }
}
