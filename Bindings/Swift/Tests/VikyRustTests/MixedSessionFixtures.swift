import Synchronization
import VikyEngineCore
import VikyRust

protocol MixedSession: Sendable {
    func events() async -> AsyncStream<EngineEvent>
    func send(_ command: EngineCommand) async
    func pushAudio(_ samples: [Float]) async
    func takeAudio(for turn: TurnID) async -> [Float]?
    func shutdown() async
}

extension EngineSession: MixedSession {}
extension RustSession: MixedSession {}

extension Backend {
    func makeMixedSession(_ modules: EngineModules) throws(EngineFailure) -> any MixedSession {
        switch self {
        case .swift: try EngineSession(modules: modules, policy: mixedPolicy())
        case .rust: try RustSession(modules: modules, policy: mixedPolicy())
        }
    }
}

func mixedPolicy() -> SessionPolicy {
    var policy = SessionPolicy()
    policy.retainTakeAudio = true
    policy.maxTakeSeconds = 0
    return policy
}

struct MixedListener {
    private var events: AsyncStream<EngineEvent>.AsyncIterator

    init(_ session: any MixedSession) async {
        events = await session.events().makeAsyncIterator()
    }

    mutating func read(through last: String? = nil) async -> [EngineEvent] {
        var received: [EngineEvent] = []
        while let event = await events.next() {
            received.append(event)
            if let last, milestone(event) == last { break }
        }
        return received
    }
}

func milestones(_ events: [EngineEvent]) -> [String] {
    events.compactMap(milestone).filter { !$0.hasPrefix("level") }
}

func states(_ events: [EngineEvent]) -> [SessionState] {
    events.compactMap { event in
        if case .sessionState(let state) = event { state } else { nil }
    }
}

func milestone(_ event: EngineEvent) -> String? {
    switch event {
    case .audioLevel(_, _, let source): "level \(source.rawValue)"
    case .turnStarted(let turn, _): "turn \(turn.rawValue) started"
    case .turnCompleted(let turn, _, _): "turn \(turn.rawValue) completed"
    case .turnFailed(let turn, let failure, _): "turn \(turn.rawValue) failed \(failure.code)"
    case .turnCancelled(let turn, _, _): "turn \(turn.rawValue) cancelled"
    case .speechStarted(let request, _): "\(request.rawValue) started"
    case .speechEnded(let request, .finished, _, _): "\(request.rawValue) finished"
    case .speechEnded(let request, .cancelled, _, _): "\(request.rawValue) cancelled"
    case .speechEnded(let request, .failed(let failure), _, _): "\(request.rawValue) failed \(failure.code)"
    case .capabilityMissing(let module, let command): "missing \(module.rawValue) for \(command)"
    case .engineError(let failure): "engine \(failure.code)"
    case .sessionState(.error): "error"
    case .sessionState, .inputDeviceEvent, .sttPartial, .turnProgress, .unknown: nil
    }
}

extension MixedSession {
    func speak(_ line: String, as request: TTSRequestID, mode: SpeakMode = .interrupt) async {
        await send(.speak(text: line, voice: nil, request: request, mode: mode))
    }
}

final class HeldVoice: TTSEngine {
    private typealias Line = AsyncThrowingStream<TTSChunk, Error>.Continuation

    private struct State {
        var open: [String: Line] = [:]
        var endings: [String: EngineFailure?] = [:]
    }

    let id = ModuleID(rawValue: "held-voice")
    let capabilities = TTSCapabilities(voices: [], streamingAudioOut: true, outputSampleRate: 16_000)
    private let state = Mutex(State())

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func cancel(_ id: TTSRequestID) async {}

    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        let (chunks, line) = AsyncThrowingStream<TTSChunk, Error>.makeStream()
        line.yield(TTSChunk(samples: [Float](repeating: 0.25, count: 1_600), sampleRate: 16_000))
        let ending = state.withLock { state in
            state.open[request.text] = line
            return state.endings[request.text]
        }
        if let ending { line.finish(throwing: ending) }
        return chunks
    }

    func finish(_ text: String, throwing failure: EngineFailure? = nil) {
        let line = state.withLock { state in
            state.endings[text] = .some(failure)
            return state.open[text]
        }
        line?.finish(throwing: failure)
    }
}

final class DuplexGraph: Sendable {
    private struct State {
        var chunks: AsyncStream<AudioChunk>.Continuation?
        var nextSample: Int64 = 0
        var selections: [AudioDeviceSelection] = []
        var playedFrames: Int?
        var levels: AsyncStream<AudioLevelSample>.Continuation?
        var refusal: EngineFailure?
    }

    let openRequested = AudioGate()
    private let opening: AudioGate?
    private let state: Mutex<State>

    init(opening: AudioGate? = nil, refusingFirstUtterance refusal: EngineFailure? = nil) {
        self.opening = opening
        state = Mutex(State(refusal: refusal))
    }

    var input: any AudioInput { Microphone(graph: self) }
    var output: any AudioOutput { Speaker(graph: self) }
    var isCapturing: Bool { state.withLock { $0.chunks != nil } }
    var isPlaying: Bool { state.withLock { $0.playedFrames != nil } }
    var selections: [AudioDeviceSelection] { state.withLock { $0.selections } }

    fileprivate func select(_ selection: AudioDeviceSelection) {
        state.withLock { $0.selections.append(selection) }
    }

    fileprivate func openInput() async -> AsyncStream<AudioChunk> {
        await openRequested.open()
        await opening?.wait()
        let (stream, chunks) = AsyncStream<AudioChunk>.makeStream()
        state.withLock { $0.chunks = chunks }
        return stream
    }

    fileprivate func closeInput() {
        let chunks = state.withLock { state in
            defer { state.chunks = nil }
            return state.chunks
        }
        chunks?.finish()
    }

    fileprivate func capture(_ samples: [Float]) {
        state.withLock { state in
            state.chunks?.yield(AudioChunk(samples: samples, startSample: state.nextSample))
            state.nextSample += Int64(samples.count)
        }
    }

    fileprivate func observeLevels() -> AsyncStream<AudioLevelSample> {
        let (stream, levels) = AsyncStream<AudioLevelSample>.makeStream()
        state.withLock { $0.levels = levels }
        return stream
    }

    fileprivate func openUtterance() throws(EngineFailure) {
        let refusal = state.withLock { state in
            let refusal = state.refusal
            state.refusal = nil
            if refusal == nil { state.playedFrames = 0 }
            return refusal
        }
        if let refusal { throw refusal }
    }

    fileprivate func play(_ samples: [Float]) {
        let levels = state.withLock { state in
            state.playedFrames? += samples.count
            return state.levels
        }
        levels?.yield(AudioLevelSample(rms: 0.25, peak: 0.25))
    }

    fileprivate func closeUtterance() -> Double {
        let frames = state.withLock { state in
            defer { state.playedFrames = nil }
            return state.playedFrames
        }
        return Double(frames ?? 0) / 16_000
    }
}

private final class Microphone: AudioInput {
    private let graph: DuplexGraph

    init(graph: DuplexGraph) {
        self.graph = graph
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async { graph.select(selection) }
    func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> { await graph.openInput() }
    func stop() async { graph.closeInput() }

    func push(_ samples: [Float]) async -> Bool {
        graph.capture(samples)
        return true
    }
}

private final class Speaker: AudioOutput {
    private let graph: DuplexGraph

    init(graph: DuplexGraph) {
        self.graph = graph
    }

    func devices() async throws(EngineFailure) -> [AudioDevice] { [] }
    func setPreferredDevice(_ selection: AudioDeviceSelection) async {}
    func beginUtterance(sampleRate: Double) async throws(EngineFailure) { try graph.openUtterance() }
    func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) { graph.play(samples) }
    func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        .rendered(seconds: graph.closeUtterance())
    }
    func flush() async -> Double { graph.closeUtterance() }
    func stop() async { _ = graph.closeUtterance() }
    func levelEvents() -> AsyncStream<AudioLevelSample> { graph.observeLevels() }
}
