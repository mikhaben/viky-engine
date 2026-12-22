import Foundation
import VikyEngineCore

public actor RustSpeechSession {
    private struct Accepted {
        let request: TTSRequestID
        let adapter: UInt64
        let progress: SpeechProgress
    }

    private struct Synthesis {
        enum Demand {
            case none
            case granted
            case awaited(CheckedContinuation<Bool, Never>)
        }

        let adapter: SpeechAdapter
        let request: TTSRequestID
        let reader: Task<Void, Never>
        var chunk: TTSChunk?
        var demand = Demand.none
    }

    private struct Playback {
        let run: UInt64
        let levels: Task<Void, Never>
        var rendering: Task<Void, Never>?
    }

    private let output: any AudioOutput
    private let bridge: SpeechBridge
    private let send: CloudSpeech.Send
    private let stream: CloudSpeech.StreamSend
    private let connectRealtime: CloudSpeech.RealtimeConnect
    private let realtimeTimeout: Duration?
    private let onRealtimeTranscriptMismatch: (@Sendable (CloudRealtimeTranscriptMismatch) -> Void)?
    private let openUtterance: OpenUtterance
    private let createdAt = ContinuousClock.now
    private let closed = Settlement<Void>()

    private var sanitizesText: Bool
    private var subscribers: [AsyncStream<SpeechSessionEvent>.Continuation]
    private(set) var publishedEvents = 0
    private var isClosed = false

    private var lastAdapter: UInt64 = 0
    private var adapters: [UInt64: SpeechAdapter] = [:]
    private var accepted: [UInt64: Accepted] = [:]
    private var syntheses: [UInt64: Synthesis] = [:]
    private var playback: Playback?
    private var stopping: Task<Void, Never>?

    public init(output: any AudioOutput, policy: SessionPolicy = SessionPolicy()) throws(EngineFailure) {
        try self.init(output: output, policy: policy, send: CloudSpeech.sendOnce, stream: CloudSpeech.streamOnce)
    }

    init(
        output: any AudioOutput, policy: SessionPolicy, send: @escaping CloudSpeech.Send,
        stream: CloudSpeech.StreamSend? = nil,
        connectRealtime: @escaping CloudSpeech.RealtimeConnect = CloudSpeech.realtimeConnect,
        realtimeTimeout: Duration? = nil,
        onRealtimeTranscriptMismatch: (@Sendable (CloudRealtimeTranscriptMismatch) -> Void)? = nil,
        openUtterance: OpenUtterance? = nil, observer: AsyncStream<SpeechSessionEvent>.Continuation? = nil
    ) throws(EngineFailure) {
        bridge = try SpeechBridge(policy: policy)
        subscribers = observer.map { [$0] } ?? []
        self.output = output
        self.send = send
        self.stream = stream ?? CloudSpeech.stream(from: send)
        self.connectRealtime = connectRealtime
        self.realtimeTimeout = realtimeTimeout
        self.onRealtimeTranscriptMismatch = onRealtimeTranscriptMismatch
        self.openUtterance = openUtterance ?? observedOpening(of: output)
        sanitizesText = policy.sanitizeSpokenText
    }

    deinit {
        let outcome = SpeechOutcome(reason: .cancelled, playedSeconds: 0, timing: TurnTiming())
        for request in accepted.values { request.progress.end(outcome) }
        for subscriber in subscribers { subscriber.finish() }
    }

    public func events() -> AsyncStream<SpeechSessionEvent> {
        let (stream, continuation) = AsyncStream<SpeechSessionEvent>.makeStream()
        if isClosed {
            continuation.finish()
        } else {
            subscribers.append(continuation)
        }
        return stream
    }

    public func speak(
        _ request: TTSRequest, using adapter: SpeechAdapter, mode: SpeakMode = .interrupt
    ) throws(EngineFailure) -> SpeechTicket {
        lastAdapter += 1
        let adapterID = lastAdapter
        adapters[adapterID] = adapter
        var spoken = request
        spoken.id = liveRequestID(matching: request.id)
        if sanitizesText { spoken.text = TTSTextSanitizer.sanitize(request.text) }

        let effects = bridge.step(.speak(spoken, adapter: adapterID, mode: mode), atNanoseconds: nanoseconds())
        var ticket: SpeechTicket?
        for case .emit(.scheduled(_, let run, let ahead)) in effects {
            let progress = SpeechProgress()
            accepted[run] = Accepted(request: request.id, adapter: adapterID, progress: progress)
            ticket = SpeechTicket(request: request.id, ahead: ahead, progress: progress)
        }
        perform(effects)
        guard let ticket else {
            adapters[adapterID] = nil
            throw Self.refusal(in: effects)
        }
        return ticket
    }

    private func liveRequestID(matching request: TTSRequestID) -> TTSRequestID {
        accepted.values.first { $0.request == request }?.request ?? request
    }

    public func cancel(_ request: TTSRequestID) {
        apply(.cancel(liveRequestID(matching: request)))
    }

    func settleCancellation(of request: TTSRequestID) async {
        let ending = accepted.values.filter { $0.request == request }
        cancel(request)
        for run in ending { _ = await run.progress.ended.value }
    }

    public func cancelAll() {
        apply(.cancelAll)
    }

    public func holdForCapture() {
        apply(.holdForCapture)
    }

    public func releaseCaptureHold() {
        apply(.releaseCaptureHold)
    }

    public func configure(_ policy: SessionPolicy) throws(EngineFailure) {
        perform(try bridge.configure(policy, atNanoseconds: nanoseconds()))
        sanitizesText = policy.sanitizeSpokenText
    }

    public func outputDevices() async throws(EngineFailure) -> [AudioDevice] {
        try await output.devices()
    }

    public func setPreferredOutputDevice(_ selection: AudioDeviceSelection) async {
        await output.setPreferredDevice(selection)
    }

    public func shutdown() async {
        apply(.shutdown)
        await closed.value
        await stopping?.value
    }

    private func apply(_ input: SpeechInput) {
        perform(bridge.step(input, atNanoseconds: nanoseconds()))
    }

    private func perform(_ effects: [SpeechEffect]) {
        for effect in effects {
            switch effect {
            case .emit(let event): report(event)
            case .beginSynthesis(let run, let adapter, let request):
                beginSynthesis(of: request, with: adapter, for: run)
            case .pullChunk(let run): grantChunk(to: run)
            case .cancelSynthesis(let run): cancelSynthesis(for: run)
            case .openOutput(let run, let sampleRate): openOutput(at: sampleRate, for: run)
            case .enqueueChunk(let run): enqueueChunk(of: run)
            case .finishOutput(let run): finishOutput(for: run)
            case .flushOutput(let run, let stopsDevice): flushOutput(for: run, stopsDevice: stopsDevice)
            case .stopOutput: stopping = Task { await output.stop() }
            case .finishEvents: finishEvents()
            }
        }
    }

    private func report(_ event: SpeechQueueEvent) {
        switch event {
        case .refused:
            return
        case .speaking(let isSpeaking):
            publish(.speaking(isSpeaking))
        case .scheduled(let request, _, let ahead):
            publish(.scheduled(request: request, ahead: ahead))
        case .started(let request, let run, let voice):
            publish(.started(request: request, voice: voice))
            accepted[run]?.progress.begin()
        case .outputOpened(let request, let run, let sampleRate):
            publish(.outputOpened(request: request, sampleRate: sampleRate))
            accepted[run]?.progress.open()
        case .firstFrameRendered(let request):
            publish(.firstFrameRendered(request: request))
        case .level(let level):
            publish(.level(level))
        case .ended(let request, let run, let outcome):
            end(request, run: run, outcome: outcome)
        case .engineError(let failure):
            publish(.failed(failure))
        }
    }

    private func publish(_ event: SpeechSessionEvent) {
        publishedEvents += 1
        subscribers = subscribers.filter { subscriber in
            if case .terminated = subscriber.yield(event) { false } else { true }
        }
    }

    private func end(_ request: TTSRequestID, run: UInt64, outcome: SpeechOutcome) {
        if let playback, playback.run == run {
            playback.levels.cancel()
            playback.rendering?.cancel()
            self.playback = nil
        }
        publish(.ended(request: request, outcome: outcome))
        if let ended = accepted.removeValue(forKey: run) {
            adapters[ended.adapter] = nil
            ended.progress.end(outcome)
        }
    }

    private func finishEvents() {
        isClosed = true
        for subscriber in subscribers { subscriber.finish() }
        subscribers = []
        closed.settle(())
    }

    private func beginSynthesis(of request: TTSRequest, with adapterID: UInt64, for run: UInt64) {
        guard let adapter = adapters[adapterID] else {
            preconditionFailure("the Rust bridge started a speech request with an unknown provider")
        }
        var attempt = request
        attempt.id = TTSRequestID(rawValue: "\(request.id.rawValue)/\(run)")
        let chunks = adapter.frames(
            attempt, send: send, stream: stream, connectRealtime: connectRealtime,
            realtimeTimeout: realtimeTimeout, onTranscriptMismatch: onRealtimeTranscriptMismatch)
        let reader = Task {
            let ending: SpeechRunInput
            do {
                for try await chunk in chunks {
                    guard await deliver(chunk, to: run) else { return }
                }
                ending = .synthesisEnded
            } catch {
                ending = Self.ending(after: error)
            }
            finishSynthesis(for: run, with: ending)
        }
        syntheses[run] = Synthesis(adapter: adapter, request: attempt.id, reader: reader)
    }

    private func deliver(_ chunk: TTSChunk, to run: UInt64) async -> Bool {
        guard syntheses[run] != nil else { return false }
        syntheses[run]?.chunk = chunk
        apply(.run(run, .chunkReady(frames: chunk.samples.count, sampleRate: chunk.sampleRate)))
        guard let synthesis = syntheses[run] else { return false }
        if case .granted = synthesis.demand {
            syntheses[run]?.demand = .none
            return true
        }
        return await withCheckedContinuation { syntheses[run]?.demand = .awaited($0) }
    }

    private func grantChunk(to run: UInt64) {
        guard let synthesis = syntheses[run] else { return }
        if case .awaited(let reader) = synthesis.demand {
            syntheses[run]?.demand = .none
            reader.resume(returning: true)
        } else {
            syntheses[run]?.demand = .granted
        }
    }

    private func finishSynthesis(for run: UInt64, with ending: SpeechRunInput) {
        guard syntheses.removeValue(forKey: run) != nil else { return }
        apply(.run(run, ending))
    }

    private func cancelSynthesis(for run: UInt64) {
        guard let synthesis = syntheses.removeValue(forKey: run) else { return }
        if case .awaited(let reader) = synthesis.demand { reader.resume(returning: false) }
        synthesis.reader.cancel()
        Task { await synthesis.adapter.cancel(synthesis.request) }
    }

    private func openOutput(at sampleRate: Double, for run: UInt64) {
        let levels = output.levelEvents()
        playback = Playback(
            run: run,
            levels: Task {
                for await level in levels { apply(.run(run, .levelMeasured(level))) }
            })
        Task {
            do throws(EngineFailure) {
                let observation = try await openUtterance(sampleRate)
                guard accepted[run] != nil else { return await output.stop() }
                if let observation { observeRendering(of: run, through: observation) }
                apply(.run(run, .outputOpened))
            } catch {
                apply(.run(run, .outputOpenFailed(error)))
            }
        }
    }

    private func observeRendering(of run: UInt64, through observation: @escaping RenderObservation) {
        playback?.rendering = Task {
            if await observation() { apply(.run(run, .firstFrameObserved)) }
        }
    }

    private func enqueueChunk(of run: UInt64) {
        guard let chunk = syntheses[run]?.chunk else {
            preconditionFailure("the Rust bridge asked to play speech that was never delivered")
        }
        syntheses[run]?.chunk = nil
        Task {
            do throws(EngineFailure) {
                try await output.enqueue(chunk.samples, sampleRate: chunk.sampleRate)
                apply(.run(run, .chunkEnqueued))
            } catch {
                apply(.run(run, .enqueueFailed(error)))
            }
        }
    }

    private func finishOutput(for run: UInt64) {
        let rendering = playback?.rendering
        Task {
            do throws(EngineFailure) {
                let outcome = try await output.finishUtterance()
                await rendering?.value
                switch outcome {
                case .rendered(let seconds), .superseded(let seconds):
                    apply(.run(run, .playbackFinished(playedSeconds: seconds)))
                }
            } catch {
                apply(.run(run, .playbackFailed(error)))
            }
        }
    }

    private func flushOutput(for run: UInt64, stopsDevice: Bool) {
        Task {
            let playedSeconds = await output.flush()
            if stopsDevice { await output.stop() }
            apply(.run(run, .flushed(playedSeconds: playedSeconds)))
        }
    }

    private func nanoseconds() -> UInt64 {
        let (seconds, attoseconds) = (ContinuousClock.now - createdAt).components
        return UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000)
    }

    private static func ending(after error: any Error) -> SpeechRunInput {
        if error is CancellationError { return .synthesisCancelled }
        if let failure = error as? EngineFailure { return .synthesisFailed(failure) }
        let cause = error as NSError
        return .synthesisFailed(
            EngineFailure(
                module: .tts,
                kind: .recoverable,
                code: "tts-failed",
                message: "the tts module failed",
                underlying: "\(cause.domain) \(cause.code)"))
    }

    private static func refusal(in effects: [SpeechEffect]) -> EngineFailure {
        for case .emit(let event) in effects {
            switch event {
            case .refused(let failure), .engineError(let failure): return failure
            default: continue
            }
        }
        return EngineFailure(
            module: .session,
            kind: .fatal,
            code: "session-poisoned",
            message: "speech hit an internal error and cannot continue")
    }
}
