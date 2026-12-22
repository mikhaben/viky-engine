import Foundation
import VikyEngineCore

public actor RustSession {
    typealias Sleep = @Sendable (Double) async throws -> Void
    typealias Reduce = @Sendable (BridgeInput, _ nanoseconds: UInt64) -> [BridgeEffect]

    private struct Capture {
        enum Phase {
            case opening
            case refused(EngineFailure)
            case reading
            case ended
        }

        let operation: UInt64
        var phase = Phase.opening
        var reader: Task<Void, Never>?
        var ceiling: UInt64?

        var isOpening: Bool { if case .opening = phase { true } else { false } }
        var isReading: Bool { if case .reading = phase { true } else { false } }
        var refusal: EngineFailure? { if case .refused(let failure) = phase { failure } else { nil } }
    }

    private struct Transcription {
        let operation: UInt64
        let queue: SessionSampleQueue?
        let task: Task<Void, Never>
    }

    private struct Arrival {
        let input: BridgeInput
        var charge: SampleCharge?
    }

    private struct Take {
        private(set) var samples: [Float] = []
        private(set) var charge: SampleCharge?

        mutating func append(_ samples: [Float], charge: SampleCharge) {
            self.samples.append(contentsOf: samples)
            if let held = self.charge {
                held.absorb(charge)
            } else {
                self.charge = charge
            }
        }
    }

    private static let sampleRate: Double = 16_000

    private let modules: EngineModules
    private let reduce: Reduce
    private let sleep: Sleep
    private let sampleBudget: SampleBudget
    private let createdAt = ContinuousClock.now

    private var subscribers: SessionSubscribers
    private var activity = SessionActivity()

    private let speech: RustSpeechSession?
    private var relayedSpeechEvents = 0
    private var hasSpeechFailed = false
    private var hasSpeechFinished = false

    private var isApplying = false
    private var waitingToApply: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [Arrival] = []
    private var holds: [CheckedContinuation<Void, Never>] = []
    private var pendingCancellations = 0
    private var isShutdownRequested = false

    private var liveTake = Take()
    private var retainedTake: (turn: TurnID, take: Take)?
    private var progressiveEncoder: (any ProgressiveUploadEncoder)?

    private var isReleased = false
    private var isInputLive: Bool
    private var isClosingInput = false
    private var inputWork: Task<Void, Never>?
    private var capture: Capture?
    private var transcription: Transcription?
    private var cancelledSTTOperations: Set<UInt64> = []
    private var timers: [UInt64: Task<Void, Never>] = [:]
    private var deviceTask: Task<Void, Never>?

    public init(modules: EngineModules, policy: SessionPolicy = SessionPolicy()) throws(EngineFailure) {
        try self.init(modules: modules, policy: policy, budget: SessionBudget())
    }

    public init(
        modules: EngineModules, policy: SessionPolicy = SessionPolicy(), budget: SessionBudget
    ) throws(EngineFailure) {
        try self.init(
            modules: modules, policy: policy, budget: budget, sleep: { try await Task.sleep(for: .seconds($0)) })
    }

    init(
        modules: EngineModules, policy: SessionPolicy, budget: SessionBudget, sleep: @escaping Sleep,
        reduce: Reduce? = nil
    ) throws(EngineFailure) {
        self.modules = modules
        self.sleep = sleep
        sampleBudget = budget.samples ?? SampleBudget(limit: .max)
        subscribers = SessionSubscribers(limit: budget.eventsPerSubscriber)
        if let reduce {
            self.reduce = reduce
        } else {
            let bridge = try BridgeSession(
                hasAudioInput: modules.audio != nil, hasAudioOutput: modules.audioOutput != nil,
                stt: modules.stt?.capabilities, hasTTS: modules.tts != nil, policy: policy)
            self.reduce = { bridge.step($0, atNanoseconds: $1) }
        }
        isInputLive = modules.audio != nil
        let (speechEvents, observer) = AsyncStream<SpeechSessionEvent>.makeStream()
        if let output = modules.audioOutput {
            speech = try RustSpeechSession(
                output: output, policy: policy, send: CloudSpeech.sendOnce, observer: observer)
        } else {
            speech = nil
            observer.finish()
        }
        Task { [weak self] in await self?.observeInitialDevices() }
        Task { [weak self] in
            for await event in speechEvents { await self?.relay(event) }
            await self?.finishRelaying()
        }
    }

    public func events() -> AsyncStream<EngineEvent> {
        subscribers.subscribe()
    }

    public func send(_ command: EngineCommand) async {
        switch command {
        case .configure(let policy):
            await run(.configure(policy))
        case .startTurn(let origin, let transcribe):
            await apply(.startTurn(origin: origin, transcribe: transcribe))
            await settleOpening()
        case .stopTurn:
            await apply(.stopTurn)
        case .cancelTurn(let reason):
            pendingCancellations += 1
            reconsiderHolds()
            await apply(.cancelTurn(reason: reason))
        case .speak(let text, let voice, let request, let mode):
            await run(.speak(TTSRequest(id: request, text: text, voice: voice), mode: mode))
        case .cancelSpeech(let request):
            guard let speech else { return }
            await speech.settleCancellation(of: request)
            await catchUp(with: speech)
        case .setInputDevice(let selection):
            await run(.selectInputDevice(selection))
        }
    }

    public func takeAudio(for turn: TurnID) async -> [Float]? {
        retainedTake?.turn == turn ? retainedTake?.take.samples : nil
    }

    public func pushAudio(_ samples: [Float]) async {
        await run(.pushAudio(samples))
    }

    public func inputDevices() async -> Result<[AudioDevice], EngineFailure> {
        guard let audio = modules.audio else {
            return .failure(
                EngineFailure(
                    module: .audioInput,
                    kind: .recoverable,
                    code: "no-audio-input",
                    message: "no AudioInput module is assembled; set EngineModules.audio to enumerate devices"))
        }
        do {
            return .success(try await audio.devices())
        } catch {
            return .failure(error)
        }
    }

    public func shutdown() async {
        isShutdownRequested = true
        reconsiderHolds()
        await apply(.shutdown)
        await hold { isClosingInput }
    }

    private var isInterrupted: Bool { isShutdownRequested || pendingCancellations > 0 }

    private func hold(while isPending: () -> Bool) async {
        while isPending() {
            await withCheckedContinuation { holds.append($0) }
        }
    }

    private func reconsiderHolds() {
        let waiting = holds
        holds = []
        for hold in waiting { hold.resume() }
    }

    private func apply(_ input: BridgeInput? = nil) async {
        if isApplying {
            await withCheckedContinuation { waitingToApply.append($0) }
        } else {
            isApplying = true
        }
        if case .cancelTurn? = input { pendingCancellations -= 1 }
        await runArrivals()
        if let input, !isCancelledSTT(input), await drainCapture(before: input) { await run(input) }
        while !arrivals.isEmpty { await runArrivals() }
        if waitingToApply.isEmpty {
            isApplying = false
        } else {
            waitingToApply.removeFirst().resume()
        }
    }

    private func applyArrivals() {
        guard !isApplying else { return }
        Task { [weak self] in await self?.apply() }
    }

    private func runArrivals() async {
        while !arrivals.isEmpty {
            let batch = arrivals
            arrivals = []
            for arrival in batch { await run(arrival.input, charge: arrival.charge) }
        }
    }

    private func drainCapture(before input: BridgeInput) async -> Bool {
        let endsCapture =
            switch input {
            case .stopTurn: capture != nil
            case .timerFired(let timer): capture?.ceiling == timer
            default: false
            }
        guard endsCapture else { return true }
        closeInput()
        await hold { (capture?.isOpening == true || capture?.isReading == true) && !isInterrupted }
        await runArrivals()
        return !isInterrupted
    }

    private func isCancelledSTT(_ input: BridgeInput) -> Bool {
        switch input {
        case .sttResult(let stt, _), .sttEnded(let stt), .sttFailed(let stt, _), .sttCancelled(let stt):
            cancelledSTTOperations.contains(stt)
        default:
            false
        }
    }

    private func run(_ input: BridgeInput, charge: SampleCharge? = nil) async {
        var next: BridgeInput? = input
        while let current = next {
            let effects = reduce(current, elapsedNanoseconds())
            if overlapsHardwareClose(effects) {
                next = await performOverlappedClose(effects, for: current, charge: charge)
            } else {
                activity.turnReduced(by: effects)
                next = await perform(effects, for: current, charge: charge)
            }
        }
    }

    private func overlapsHardwareClose(_ effects: [BridgeEffect]) -> Bool {
        guard isClosingInput else { return false }
        var hasStopCapture = false
        var startsRecognition = false
        for effect in effects {
            switch effect {
            case .stopCapture: hasStopCapture = true
            case .beginBatchSTT, .finalizeSTT: startsRecognition = true
            default: continue
            }
        }
        return hasStopCapture && startsRecognition
    }

    private func performOverlappedClose(
        _ effects: [BridgeEffect], for input: BridgeInput, charge: SampleCharge?
    ) async -> BridgeInput? {
        var deferred: [BridgeEffect] = []
        var overlappedSTT: UInt64?
        for effect in effects {
            switch effect {
            case .stopCapture:
                closeInput()
                capture?.reader?.cancel()
                capture = nil
                reconsiderHolds()
            case .cancelTimer(let timer):
                timers.removeValue(forKey: timer)?.cancel()
            case .beginBatchSTT(let stt):
                overlappedSTT = stt
                let encoder = progressiveEncoder
                progressiveEncoder = nil
                beginTranscription(
                    stt, of: .samples(liveTake.samples, sampleRate: Self.sampleRate), charge: liveTake.charge,
                    progressiveEncoder: encoder)
            case .finalizeSTT(let stt):
                overlappedSTT = stt
                if transcription?.operation == stt { transcription?.queue?.finish() }
            default:
                deferred.append(effect)
            }
        }
        while isClosingInput && !isShutdownRequested {
            if isInterrupted {
                if let overlappedSTT { cancelledSTTOperations.insert(overlappedSTT) }
                cancelTranscription()
            }
            await withCheckedContinuation { holds.append($0) }
        }
        if isInterrupted {
            if let overlappedSTT { cancelledSTTOperations.insert(overlappedSTT) }
            cancelTranscription()
            return nil
        }
        activity.turnReduced(by: deferred)
        return await perform(deferred, for: input, charge: charge)
    }

    private func perform(
        _ effects: [BridgeEffect], for input: BridgeInput, charge: SampleCharge?
    ) async -> BridgeInput? {
        var followUp: BridgeInput?
        for effect in effects {
            switch effect {
            case .emit(.sessionState(let state)):
                publish(activity.turnReported(state))
            case .emit(let event):
                subscribers.emit(event)
            case .resetTake:
                liveTake = Take()
                retainedTake = nil
                cancelledSTTOperations.removeAll()
                resetProgressiveEncoder(for: input)
            case .admitAudio(let toTake, let toSTT):
                guard let charge else {
                    preconditionFailure("the session admits only audio that its sample budget has counted")
                }
                admit(input.capturedSamples, charge: charge, toTake: toTake, toSTT: toSTT)
            case .retainTake(let turn):
                cancelProgressiveEncoder()
                retainedTake = (turn: turn, take: liveTake)
                liveTake = Take()
            case .discardTake:
                cancelProgressiveEncoder()
                liveTake = Take()
            case .startCapture(let capture):
                followUp = await startCapture(capture)
            case .stopCapture:
                await stopCapture()
            case .beginBatchSTT(let stt):
                let encoder = progressiveEncoder
                progressiveEncoder = nil
                beginTranscription(
                    stt, of: .samples(liveTake.samples, sampleRate: Self.sampleRate), charge: liveTake.charge,
                    progressiveEncoder: encoder)
            case .beginStreamingSTT(let stt):
                let queue = SessionSampleQueue()
                beginTranscription(stt, of: .stream(queue.stream, sampleRate: Self.sampleRate), queue: queue)
            case .finalizeSTT(let stt):
                if transcription?.operation == stt { transcription?.queue?.finish() }
            case .cancelSTT(let stt):
                if transcription?.operation == stt { cancelTranscription() }
            case .startTimer(let timer, let seconds):
                startTimer(timer, seconds: seconds)
            case .cancelTimer(let timer):
                timers.removeValue(forKey: timer)?.cancel()
            case .useAudioInput:
                followUp = await useAudioInput(for: input)
            case .useSpeech:
                await useSpeech(for: input)
            case .releaseModules:
                await releaseModules()
            case .finishEvents:
                subscribers.finish()
            }
        }
        return followUp
    }

    private func startCapture(_ operation: UInt64) async -> BridgeInput? {
        guard let audio = modules.audio else {
            preconditionFailure("the session admits a turn only when an audio input is assembled")
        }
        guard !isReleased else { return nil }
        isInputLive = true
        capture = Capture(operation: operation)
        let previous = inputWork
        inputWork = Task { [weak self] in
            await previous?.value
            guard await self?.beginOpening(operation, of: audio) == true else { return }
            let opened: Result<AsyncStream<AudioChunk>, EngineFailure>
            do throws(EngineFailure) {
                opened = .success(try await audio.start())
            } catch {
                opened = .failure(error)
            }
            await self?.finishOpening(operation, of: audio, with: opened)
        }
        await hold { capture?.isOpening == true && !isInterrupted }
        guard let refusal = capture?.refusal else { return nil }
        return .captureFailed(operation, refusal)
    }

    private func settleOpening() async {
        let opened = capture?.operation
        await inputWork?.value
        await hold { isClosingInput || (isInterrupted && opened != nil && capture?.operation == opened) }
    }

    private func isOpening(_ operation: UInt64) -> Bool {
        capture?.operation == operation && capture?.isOpening == true
    }

    private func beginOpening(_ operation: UInt64, of audio: any AudioInput) -> Bool {
        guard isOpening(operation) else { return false }
        if audio is any LeaseBoundInput { observeLease(of: audio) }
        return true
    }

    private func finishOpening(
        _ operation: UInt64, of audio: any AudioInput, with opened: Result<AsyncStream<AudioChunk>, EngineFailure>
    ) {
        guard isOpening(operation) else {
            isClosingInput = true
            return
        }
        switch opened {
        case .success(let chunks):
            capture?.phase = .reading
            capture?.reader = Task { [weak self] in
                for await chunk in chunks {
                    guard let self else { return }
                    await self.receive(chunk.samples, from: operation)
                }
                await self?.finishReading(operation, of: audio)
            }
            observeDevices(of: audio)
        case .failure(let failure):
            capture?.phase = .refused(failure)
        }
        reconsiderHolds()
    }

    private func receive(_ samples: [Float], from operation: UInt64) {
        guard capture?.operation == operation else { return }
        do throws(SampleOverflow) {
            let charge = try chargeCapture(samples.count)
            arrivals.append(Arrival(input: .audio(operation, samples), charge: charge))
        } catch {
            arrivals.append(Arrival(input: .captureFailed(operation, error.captureFailure)))
        }
        applyArrivals()
    }

    private func chargeCapture(_ samples: Int) throws(SampleOverflow) -> SampleCharge {
        do throws(SampleOverflow) {
            return try sampleBudget.charge(samples)
        } catch {
            guard transcription?.queue?.hasBacklog == true else { throw error }
            failTranscription(for: error)
            return try sampleBudget.charge(samples)
        }
    }

    private func admit(_ samples: [Float], charge: SampleCharge, toTake: Bool, toSTT: Bool) {
        if toTake {
            liveTake.append(samples, charge: charge)
            if !toSTT { progressiveEncoder?.append(samples) }
        }
        guard toSTT, let queue = transcription?.queue else { return }
        do throws(SampleOverflow) {
            queue.push(samples, charge: try toTake ? sampleBudget.charge(samples.count) : charge)
        } catch {
            failTranscription(for: error)
        }
    }

    private func resetProgressiveEncoder(for input: BridgeInput) {
        cancelProgressiveEncoder()
        guard case .startTurn(_, let transcribe) = input, transcribe,
            let progressive = modules.stt as? any ProgressiveUploadEncoding
        else { return }
        progressiveEncoder = progressive.beginProgressiveEncoding(sampleRate: Self.sampleRate)
    }

    private func cancelProgressiveEncoder() {
        progressiveEncoder?.cancel()
        progressiveEncoder = nil
    }

    private func finishReading(_ operation: UInt64, of audio: any AudioInput) {
        guard capture?.operation == operation else { return }
        capture?.phase = .ended
        if let failure = (audio as? any CaptureOutcomeReporting)?.captureFailure {
            arrivals.append(Arrival(input: .captureFailed(operation, failure)))
        } else if isInputLive {
            arrivals.append(Arrival(input: .captureEnded(operation)))
        }
        reconsiderHolds()
        applyArrivals()
    }

    private func stopCapture() async {
        closeInput()
        capture?.reader?.cancel()
        capture = nil
        reconsiderHolds()
        await hold { isClosingInput && !isShutdownRequested }
    }

    private func closeInput() {
        guard isInputLive, let audio = modules.audio else { return }
        isInputLive = false
        isClosingInput = isClosingInput || capture?.isOpening != true
        let previous = inputWork
        inputWork = Task { [weak self] in
            await previous?.value
            await audio.stop()
            await self?.finishClosing()
        }
    }

    private func finishClosing() {
        isClosingInput = false
        reconsiderHolds()
    }

    private func useAudioInput(for input: BridgeInput) async -> BridgeInput? {
        guard let audio = modules.audio else {
            preconditionFailure("the session grants input access only when an audio input is assembled")
        }
        switch input {
        case .pushAudio(let samples):
            return await audio.push(samples) ? nil : .pushRejected
        case .selectInputDevice(let selection):
            await audio.setPreferredDevice(selection)
            return nil
        default:
            preconditionFailure("the session granted input access for an input that did not ask for it")
        }
    }

    private func beginTranscription(
        _ stt: UInt64, of audio: STTAudioSource, queue: SessionSampleQueue? = nil, charge: SampleCharge? = nil,
        progressiveEncoder: (any ProgressiveUploadEncoder)? = nil
    ) {
        guard let engine = modules.stt else {
            preconditionFailure("the session starts transcription only when an STT engine is assembled")
        }
        guard !isReleased, !isInterrupted else {
            progressiveEncoder?.cancel()
            return
        }
        let stream: AsyncThrowingStream<STTResult, Error>
        if let progressive = engine as? any ProgressiveUploadEncoding, let progressiveEncoder {
            stream = progressive.transcribe(audio, progressiveEncoder: progressiveEncoder)
        } else {
            progressiveEncoder?.cancel()
            stream = engine.transcribe(audio)
        }
        let task = Task { [weak self] in
            defer { withExtendedLifetime(charge) {} }
            do {
                for try await result in stream {
                    guard let self, !Task.isCancelled else { return }
                    await self.apply(.sttResult(stt, result))
                }
                guard !Task.isCancelled else { return }
                await self?.endTranscription(stt, with: .sttEnded(stt))
            } catch {
                guard !Task.isCancelled else { return }
                await self?.endTranscription(stt, with: Self.ending(stt, after: error))
            }
        }
        transcription = Transcription(operation: stt, queue: queue, task: task)
    }

    private func endTranscription(_ stt: UInt64, with input: BridgeInput) async {
        if transcription?.operation == stt {
            transcription?.queue?.discard()
        }
        await apply(input)
        if transcription?.operation == stt {
            transcription = nil
        }
    }

    private func failTranscription(for overflow: SampleOverflow) {
        guard let stt = transcription?.operation else { return }
        cancelTranscription()
        arrivals.append(Arrival(input: .sttFailed(stt, overflow.recognitionFailure)))
    }

    private func cancelTranscription() {
        if let stt = transcription?.operation { cancelledSTTOperations.insert(stt) }
        transcription?.queue?.discard()
        transcription?.task.cancel()
        transcription = nil
    }

    private static func ending(_ stt: UInt64, after error: any Error) -> BridgeInput {
        if error is CancellationError { return .sttCancelled(stt) }
        if let failure = error as? EngineFailure { return .sttFailed(stt, failure) }
        let cause = error as NSError
        return .sttFailed(
            stt,
            EngineFailure(
                module: .stt,
                kind: .recoverable,
                code: "stt-failed",
                message: "the stt module failed",
                underlying: "\(cause.domain) \(cause.code)"))
    }

    private func startTimer(_ timer: UInt64, seconds: Double) {
        guard !isReleased else { return }
        capture?.ceiling = timer
        timers[timer] = Task { [weak self, sleep] in
            do { try await sleep(seconds) } catch { return }
            await self?.fireTimer(timer)
        }
    }

    private func fireTimer(_ timer: UInt64) async {
        guard timers.removeValue(forKey: timer) != nil else { return }
        await apply(.timerFired(timer))
    }

    private func observeInitialDevices() {
        guard deviceTask == nil, let audio = modules.audio else { return }
        observeDevices(of: audio)
    }

    private func observeDevices(of audio: any AudioInput) {
        guard !isReleased, !(audio is any LeaseBoundInput) else { return }
        deviceTask?.cancel()
        forwardDeviceEvents { audio.deviceEvents() }
    }

    private func observeLease(of audio: any AudioInput) {
        guard !isReleased else { return }
        let events = audio.deviceEvents()
        forwardDeviceEvents { events }
    }

    private func forwardDeviceEvents(from subscribe: @escaping @Sendable () -> AsyncStream<AudioDeviceEvent>) {
        deviceTask = Task { [weak self, previous = deviceTask] in
            await previous?.value
            guard !Task.isCancelled else { return }
            for await event in subscribe() {
                guard let self, !Task.isCancelled else { return }
                await self.run(.device(event))
            }
        }
    }

    private func releaseModules() async {
        isReleased = true
        for timer in timers.values { timer.cancel() }
        timers = [:]
        cancelProgressiveEncoder()
        cancelTranscription()
        deviceTask?.cancel()
        deviceTask = nil
        liveTake = Take()
        await stopCapture()
        guard let speech else { return }
        await speech.shutdown()
        await hold { !hasSpeechFinished }
    }

    private func useSpeech(for input: BridgeInput) async {
        guard let speech, let tts = modules.tts else {
            preconditionFailure("the session grants speech only when a TTS engine and an audio output are assembled")
        }
        switch input {
        case .configure(let policy):
            do throws(EngineFailure) {
                try await speech.configure(policy)
            } catch {
                subscribers.emit(.engineError(failure: error))
            }
        case .speak(let request, let mode):
            guard !isShutdownRequested else { return }
            do throws(EngineFailure) {
                let ticket = try await speech.speak(request, using: .engine(tts), mode: mode)
                if mode == .interrupt { await ticket.progress.begun.value }
                await catchUp(with: speech)
            } catch {
                await catchUp(with: speech)
                refuse(request.id, for: error)
            }
        default:
            preconditionFailure("the session granted speech for an input that did not ask for it")
        }
    }

    private func refuse(_ request: TTSRequestID, for failure: EngineFailure) {
        switch failure.code {
        case "session-closed", "session-poisoned":
            return
        case "speech-queue-full":
            subscribers.emit(.engineError(failure: failure))
            subscribers.emit(
                .speechEnded(
                    request: request, reason: .failed(failure: failure), playedSeconds: 0, timing: TurnTiming()))
        default:
            subscribers.emit(.engineError(failure: failure))
        }
    }

    private func catchUp(with speech: RustSpeechSession) async {
        let published = await speech.publishedEvents
        await hold { relayedSpeechEvents < published && !hasSpeechFailed && !hasSpeechFinished }
    }

    private func relay(_ event: SpeechSessionEvent) async {
        switch event {
        case .speaking(let isSpeaking):
            publish(activity.speechMoved(isSpeaking: isSpeaking))
        case .started(let request, let voice):
            subscribers.emit(.speechStarted(request: request, voice: voice))
        case .level(let level):
            subscribers.emit(.audioLevel(rms: level.rms, peak: level.peak, source: .playback))
        case .ended(let request, let outcome):
            subscribers.emit(
                .speechEnded(
                    request: request, reason: outcome.reason, playedSeconds: outcome.playedSeconds,
                    timing: outcome.timing))
        case .failed(let failure):
            hasSpeechFailed = true
            reconsiderHolds()
            Task { await apply(.speechFailed(failure)) }
            await hold { !isReleased }
        case .scheduled, .outputOpened, .firstFrameRendered:
            break
        }
        relayedSpeechEvents += 1
        reconsiderHolds()
    }

    private func finishRelaying() {
        hasSpeechFinished = true
        reconsiderHolds()
    }

    private func publish(_ change: SessionState?) {
        if let change { subscribers.emit(.sessionState(change)) }
    }

    private func elapsedNanoseconds() -> UInt64 {
        let (seconds, attoseconds) = (ContinuousClock.now - createdAt).components
        return UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000)
    }
}
