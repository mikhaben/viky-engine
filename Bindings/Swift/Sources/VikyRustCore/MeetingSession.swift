import Foundation
import VikyEngineCore

public actor RustMeetingSession {
    public static var labelGridSeconds: Double { MeetingBridge.gridSeconds }

    private typealias Report = @Sendable (MeetingCompletion) async -> Void

    private enum Work: Equatable {
        case recognition(MeetingAudioSource)
        case labelling(MeetingAudioSource)
        case archiveRead(MeetingAudioSource)
        case timer(UInt64)
    }

    private struct Job {
        let work: Work
        let epoch: UInt64
        let task: Task<Void, Never>
    }

    private struct ActiveCapture {
        let epoch: UInt64
        let opening: Task<Void, Never>
        var pump: Task<Void, Never>?

        func cancel() {
            opening.cancel()
            pump?.cancel()
        }
    }

    private struct Feed: Hashable {
        let source: MeetingAudioSource
        let window: UInt64
    }

    private struct PendingCall {
        let id: UInt64
        let resume: Resume

        enum Resume {
            case start(CheckedContinuation<Void, any Error>)
            case replay(CheckedContinuation<MeetingResult, any Error>)
        }

        func fail(_ failure: EngineFailure) {
            switch resume {
            case .start(let continuation): continuation.resume(throwing: failure)
            case .replay(let continuation): continuation.resume(throwing: failure)
            }
        }
    }

    private let modules: RustMeetingModules
    private let bridge: MeetingBridge
    private let clock: @Sendable () -> Double
    private let isStreaming: Bool
    private var continuation: AsyncStream<MeetingEvent>.Continuation?
    private var isPoisoned = false
    private var poisonSettlement: Task<Void, Never>?
    private var lastResult: MeetingResult?
    private var lastIdentifier: UInt64 = 0
    private var pendingCall: PendingCall?
    private var waiters: [UInt64: CheckedContinuation<MeetingResult, Never>] = [:]
    private var archiveURLs: [MeetingAudioSource: URL] = [:]
    private var jobs: [UInt64: Job] = [:]
    private var captures: [MeetingAudioSource: ActiveCapture] = [:]
    private var closings: [MeetingAudioSource: Task<Void, Never>] = [:]
    private var writer: (any RustMeetingArchiveWriter)?
    private var archiveTail: Task<Void, Never>?
    private var readers: [MeetingAudioSource: any RustMeetingArchiveReader] = [:]
    private var feeds: [Feed: BoundedAudioMailbox] = [:]
    private var labellerLoad: Task<any RustMeetingLabeller, any Error>?
    private var labeller: (any RustMeetingLabeller)?
    private var diarizers: [MeetingAudioSource: any RustMeetingDiarizer] = [:]

    public init(
        modules: RustMeetingModules, finalizationDeadline: Duration? = nil,
        clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) throws(EngineFailure) {
        self.bridge = try MeetingBridge(modules: modules, finalizationDeadline: finalizationDeadline)
        self.modules = modules
        self.clock = clock
        self.isStreaming = modules.systemSTT.engine.capabilities.streaming
    }

    deinit {
        continuation?.finish()
        for job in jobs.values { job.task.cancel() }
        labellerLoad?.cancel()
        for feed in feeds.values { feed.finish() }
        for capture in captures.values { capture.cancel() }
        let modules = modules
        let opened = Array(captures.keys)
        let openWriter = writer
        let pendingWrites = archiveTail
        Task {
            for source in opened { await Self.closer(of: source, in: modules)?() }
            await pendingWrites?.value
            _ = await openWriter?.finish()
        }
    }

    public func events() -> AsyncStream<MeetingEvent> {
        continuation?.finish()
        let (stream, next) = AsyncStream<MeetingEvent>.makeStream(bufferingPolicy: .unbounded)
        continuation = next
        return stream
    }

    public func start(_ request: MeetingStartRequest) async throws {
        let urls = Self.archives(system: request.systemAudioURL, microphone: request.microphoneAudioURL)
        let call = nextIdentifier()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                begin(
                    .start(request, seed: UUID()), archives: urls,
                    call: PendingCall(id: call, resume: .start(continuation)))
            }
        } onCancel: {
            Task { await self.cancelCall(call) }
        }
    }

    public func replay(_ request: MeetingReplayRequest) async throws -> MeetingResult {
        let urls = Self.archives(system: request.systemAudioURL, microphone: request.microphoneAudioURL)
        let call = nextIdentifier()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                begin(
                    .replay(Set(urls.keys), seed: UUID()), archives: urls,
                    call: PendingCall(id: call, resume: .replay(continuation)))
            }
        } onCancel: {
            Task { await self.cancelCall(call) }
        }
    }

    public func stopArchiving() async {
        guard isStreaming || writer != nil else { return }
        run(.stopArchiving)
        if isStreaming {
            await archiveTail?.value
        } else {
            _ = await stop()
        }
    }

    public func stop() async -> MeetingResult {
        let waiter = nextIdentifier()
        return await withTaskCancellationHandler {
            await settlement(of: .stop, waiter: waiter)
        } onCancel: {
            Task { await self.cancelDeferredStop(waiter) }
        }
    }

    public func cancel() async -> MeetingResult {
        await settlement(of: .cancel, waiter: nextIdentifier())
    }

    private static func archives(system: URL?, microphone: URL?) -> [MeetingAudioSource: URL] {
        var urls: [MeetingAudioSource: URL] = [:]
        urls[.system] = system
        urls[.microphone] = microphone
        return urls
    }

    private func settlement(of input: MeetingInput, waiter: UInt64) async -> MeetingResult {
        await withCheckedContinuation { continuation in
            waiters[waiter] = continuation
            run(input)
        }
    }

    private func cancelCall(_ call: UInt64) {
        if pendingCall?.id == call { run(.cancel) }
    }

    private func cancelDeferredStop(_ waiter: UInt64) {
        if !isStreaming, waiters[waiter] != nil { run(.cancel) }
    }

    private func begin(_ input: MeetingInput, archives: [MeetingAudioSource: URL], call: PendingCall) {
        let step = bridge.step(input, at: clock())
        if let rejection = step.rejection {
            call.fail(rejection)
            return
        }
        pendingCall = call
        archiveURLs = archives
        perform(step)
    }

    private func run(_ input: MeetingInput) {
        perform(bridge.step(input, at: clock()))
    }

    private func perform(_ step: MeetingStep) {
        if step.isPoisoned {
            releaseAfterPoison(step.effects)
        } else {
            apply(step.effects)
        }
    }

    private func apply(_ effects: [MeetingEffect]) {
        for effect in effects {
            switch effect {
            case .emit(let event): continuation?.yield(event)
            case .returned(let failure): answerCall(failure)
            case .settled(let result): settle(result)
            case .request(let request, let epoch): execute(request, epoch: epoch)
            }
        }
    }

    private func answerCall(_ failure: EngineFailure?) {
        guard let call = pendingCall else { return }
        if let failure {
            pendingCall = nil
            call.fail(failure)
        } else if case .start(let continuation) = call.resume {
            pendingCall = nil
            continuation.resume()
        }
    }

    private func settle(_ result: MeetingResult) {
        lastResult = result
        archiveURLs.removeAll()
        readers.removeAll()
        labellerLoad = nil
        labeller = nil
        diarizers.removeAll()
        if let call = pendingCall, case .replay(let continuation) = call.resume {
            pendingCall = nil
            continuation.resume(returning: result)
        }
        let settled = waiters.values
        waiters.removeAll()
        for waiter in settled { waiter.resume(returning: result) }
    }

    private func releaseAfterPoison(_ effects: [MeetingEffect]) {
        isPoisoned = true
        answerCall(MeetingBridgeFailure.poisoned)
        cancelTake()
        for (source, capture) in captures { stopCapture(source, epoch: capture.epoch) }
        closeArchive(epoch: 0)
        let earlier = poisonSettlement
        let closing = Array(closings.values)
        poisonSettlement = Task {
            await earlier?.value
            for close in closing { await close.value }
            apply(effects)
            settle(lastResult ?? MeetingResult(state: .failed, durationSeconds: 0, segments: []))
        }
    }

    private func execute(_ request: MeetingRequest, epoch: UInt64) {
        switch request {
        case .prepareRecognizer(let source): prepareRecognizer(source, epoch: epoch)
        case .openArchive: openArchive()
        case .appendArchive(let source, let chunk): appendArchive(chunk, source: source, epoch: epoch)
        case .closeArchive: closeArchive(epoch: epoch)
        case .openDiarizer(let source): openDiarizer(source, epoch: epoch)
        case .diarize(let source, let operation, let samples):
            label(source, operation, epoch: epoch) { .probabilities(try await $0.append(samples)) }
        case .finishDiarizer(let source, let operation):
            label(source, operation, epoch: epoch) { .probabilities(try await $0.finish()) }
        case .embed(let source, let operation, let samples):
            label(source, operation, epoch: epoch) { .embedding(try await $0.embedding(for: samples)) }
        case .decodeTurn(let source, let operation, let samples):
            guard let labeller else {
                preconditionFailure("the Rust bridge decoded a turn before the labelling models loaded")
            }
            label(source, operation, epoch: epoch) { _ in .text(try await labeller.decodeTurn(samples)) }
        case .startSystemCapture: startCapture(.system, device: .systemDefault, epoch: epoch)
        case .startMicrophoneCapture(let device): startCapture(.microphone, device: device, epoch: epoch)
        case .stopCapture(let source): stopCapture(source, epoch: epoch)
        case .openRecognition(let source, let window): openRecognition(source, window: window, epoch: epoch)
        case .feedRecognition(let source, let window, let samples):
            feedRecognition(source, window: window, samples, epoch: epoch)
        case .finishRecognition(let source, let window):
            feeds.removeValue(forKey: Feed(source: source, window: window))?.finish()
        case .decodeWindow(let source, let window, let samples):
            decodeWindow(source, window: window, samples, epoch: epoch)
        case .inspectArchive(let source): inspectArchive(source, epoch: epoch)
        case .readArchive(let source, let startSample, let count):
            readArchive(source, startSample: startSample, count: count, epoch: epoch)
        case .startTimer(let timer, let seconds):
            launch(.timer(timer), epoch: epoch) { _ in
                try? await Task.sleep(for: .seconds(seconds))
                return .timerFired(timer)
            }
        case .cancelTimer(let timer): cancelJobs(.timer(timer))
        case .cancelRecognition(let source):
            cancelJobs(.recognition(source))
            finishFeeds { $0.source == source }
        case .cancelLabelling(let source):
            cancelJobs(.labelling(source))
            diarizers[source] = nil
        case .cancelArchiveRead(let source): cancelJobs(.archiveRead(source))
        case .cancelTake: cancelTake()
        }
    }

    private func nextIdentifier() -> UInt64 {
        lastIdentifier += 1
        return lastIdentifier
    }

    private func launch(
        _ work: Work, epoch: UInt64,
        _ body: @escaping @Sendable (_ report: Report) async -> MeetingCompletion
    ) {
        let id = nextIdentifier()
        let task = Task { [weak self] in
            let completion = await body { [weak self] in await self?.accept($0, from: id) }
            await self?.finish(id, with: completion)
        }
        jobs[id] = Job(work: work, epoch: epoch, task: task)
    }

    private func accept(_ completion: MeetingCompletion, from id: UInt64) {
        guard let job = jobs[id] else { return }
        run(.completion(completion, epoch: job.epoch))
    }

    private func finish(_ id: UInt64, with completion: MeetingCompletion) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        run(.completion(completion, epoch: job.epoch))
    }

    private func complete(_ completion: MeetingCompletion, epoch: UInt64) {
        run(.completion(completion, epoch: epoch))
    }

    private func cancelJobs(_ work: Work) {
        for (id, job) in jobs where job.work == work {
            jobs[id] = nil
            job.task.cancel()
        }
    }

    private func finishFeeds(where matches: (Feed) -> Bool) {
        for (feed, mailbox) in feeds where matches(feed) {
            feeds[feed] = nil
            mailbox.finish()
        }
    }

    private func cancelTake() {
        for job in jobs.values { job.task.cancel() }
        jobs.removeAll()
        labellerLoad?.cancel()
        finishFeeds { _ in true }
        for capture in captures.values { capture.cancel() }
    }
}

extension RustMeetingSession {
    private static func closer(
        of source: MeetingAudioSource, in modules: RustMeetingModules
    ) -> (@Sendable () async -> Void)? {
        switch source {
        case .system:
            let input = modules.systemCapture
            return { await input.stop() }
        case .microphone:
            guard let input = modules.microphone else { return nil }
            return { await input.stopMeetingCapture() }
        }
    }

    private func opener(
        of source: MeetingAudioSource, device: AudioDeviceSelection
    ) -> @Sendable () async throws -> RustMeetingCapture {
        switch source {
        case .system:
            let input = modules.systemCapture
            return { try await input.start() }
        case .microphone:
            guard let input = modules.microphone else {
                preconditionFailure("the Rust bridge opened a microphone the meeting was not given")
            }
            return {
                let packets = try await input.startMeetingCapture(device: device)
                return RustMeetingCapture(packets.map { RustMeetingCaptureEvent.packet($0) })
            }
        }
    }

    private func startCapture(_ source: MeetingAudioSource, device: AudioDeviceSelection, epoch: UInt64) {
        let open = opener(of: source, device: device)
        let close = Self.closer(of: source, in: modules)
        let closing = closings[source]
        let fallback = source == .microphone ? MeetingHostFailure.microphoneStart : .source(source)
        let opening = Task { [weak self] in
            await closing?.value
            guard !Task.isCancelled else { return }
            do {
                let capture = try await open()
                guard !Task.isCancelled else {
                    await close?()
                    return
                }
                await self?.captureOpened(source, capture, epoch: epoch)
            } catch {
                await self?.complete(.captureStarted(source, fallback.wrapping(error)), epoch: epoch)
            }
        }
        captures[source] = ActiveCapture(epoch: epoch, opening: opening)
    }

    private func captureOpened(_ source: MeetingAudioSource, _ capture: RustMeetingCapture, epoch: UInt64) {
        guard captures[source]?.epoch == epoch else { return }
        complete(.captureStarted(source, nil), epoch: epoch)
        guard captures[source]?.epoch == epoch else { return }
        captures[source]?.pump = Task { [weak self] in
            var failure: EngineFailure?
            do {
                try await capture.forward { [weak self] event in
                    await self?.receive(event, from: source, epoch: epoch) ?? false
                }
            } catch {
                failure = MeetingHostFailure.source(source).wrapping(error)
            }
            await self?.complete(.captureEnded(source, failure), epoch: epoch)
        }
    }

    private func receive(
        _ event: RustMeetingCaptureEvent, from source: MeetingAudioSource, epoch: UInt64
    ) async -> Bool {
        guard !Task.isCancelled, !isPoisoned else { return false }
        switch event {
        case .backend(let backend): continuation?.yield(.captureBackend(backend))
        case .packet(let packet):
            complete(.captured(source, packet), epoch: epoch)
            await archiveTail?.value
        }
        return true
    }

    private func stopCapture(_ source: MeetingAudioSource, epoch: UInt64) {
        var stopped: ActiveCapture?
        if let capture = captures[source], capture.epoch == epoch {
            stopped = capture
            captures[source] = nil
        }
        stopped?.opening.cancel()
        let close = Self.closer(of: source, in: modules)
        let previous = closings[source]
        closings[source] = Task { [weak self, stopped] in
            await previous?.value
            await close?()
            await stopped?.opening.value
            await stopped?.pump?.value
            await self?.complete(.captureStopped(source), epoch: epoch)
        }
    }

    private func openArchive() {
        guard let systemURL = archiveURLs[.system] else {
            preconditionFailure("a live meeting always names its system archive")
        }
        writer = modules.archives.makeWriter(systemURL: systemURL, microphoneURL: archiveURLs[.microphone])
    }

    private func appendArchive(_ chunk: AudioChunk, source: MeetingAudioSource, epoch: UInt64) {
        guard let writer else { return }
        let previous = archiveTail
        archiveTail = Task { [weak self] in
            await previous?.value
            var failure: EngineFailure?
            do {
                try await writer.append(chunk, source: source)
            } catch {
                failure = MeetingHostFailure.source(source).wrapping(error)
            }
            await self?.complete(.archiveAppended(source, failure), epoch: epoch)
        }
    }

    private func closeArchive(epoch: UInt64) {
        guard let writer else { return }
        self.writer = nil
        let previous = archiveTail
        archiveTail = Task { [weak self] in
            await previous?.value
            let summary = await writer.finish()
            await self?.complete(.archiveClosed(summary), epoch: epoch)
        }
    }

    private func inspectArchive(_ source: MeetingAudioSource, epoch: UInt64) {
        let fallback = MeetingHostFailure.archive(source, isStreaming: isStreaming)
        let opened: Result<any RustMeetingArchiveReader, EngineFailure>
        if let url = archiveURLs[source] {
            do {
                let reader = try modules.archives.openReader(at: url)
                readers[source] = reader
                opened = .success(reader)
            } catch {
                opened = .failure(fallback.wrapping(error))
            }
        } else {
            opened = .failure(
                EngineFailure(
                    module: fallback.module, kind: .recoverable, code: fallback.code,
                    message: "no archive location was given for \(source.rawValue)"))
        }
        launch(.archiveRead(source), epoch: epoch) { _ in
            switch opened {
            case .success(let reader): return .archiveInspected(source, .success(await reader.totalSamples))
            case .failure(let failure): return .archiveInspected(source, .failure(failure))
            }
        }
    }

    private func readArchive(_ source: MeetingAudioSource, startSample: Int64, count: Int, epoch: UInt64) {
        guard let reader = readers[source] else {
            preconditionFailure("the Rust bridge read an archive it never inspected")
        }
        let fallback = MeetingHostFailure.archive(source, isStreaming: isStreaming)
        launch(.archiveRead(source), epoch: epoch) { _ in
            do {
                let samples = try await reader.samples(from: startSample, count: count)
                return .archiveRead(source, startSample: startSample, .success(samples))
            } catch {
                return .archiveRead(source, startSample: startSample, .failure(fallback.wrapping(error)))
            }
        }
    }

    private func engine(for source: MeetingAudioSource) -> any STTEngine {
        switch source {
        case .system: return modules.systemSTT.engine
        case .microphone:
            guard let lane = modules.microphoneSTT else {
                preconditionFailure("the Rust bridge used a recognizer the meeting was not given")
            }
            return lane.engine
        }
    }

    private func prepareRecognizer(_ source: MeetingAudioSource, epoch: UInt64) {
        let engine = engine(for: source)
        launch(.recognition(source), epoch: epoch) { _ in
            do throws(EngineFailure) {
                try await engine.prepare()
                return .recognizerPrepared(source, nil)
            } catch {
                return .recognizerPrepared(source, error)
            }
        }
    }

    private func openRecognition(_ source: MeetingAudioSource, window: UInt64, epoch: UInt64) {
        let mailbox = BoundedAudioMailbox()
        feeds[Feed(source: source, window: window)] = mailbox
        let audio = AsyncStream<[Float]>(unfolding: { [weak self] in
            guard let samples = try? await mailbox.next() else { return nil }
            await self?.complete(
                .recognitionConsumed(source, window: window, samples: samples.count), epoch: epoch)
            return samples
        })
        transcribe(
            .stream(audio, sampleRate: 16_000), source: source, window: window, epoch: epoch,
            fallback: .source(source))
    }

    private func feedRecognition(
        _ source: MeetingAudioSource, window: UInt64, _ samples: [Float], epoch: UInt64
    ) {
        guard let mailbox = feeds[Feed(source: source, window: window)] else { return }
        do {
            try mailbox.offerChecked(samples)
        } catch {
            feeds[Feed(source: source, window: window)] = nil
            mailbox.finish()
            Task { [weak self] in
                await self?.complete(.recognitionEnded(source, window: window, error), epoch: epoch)
            }
        }
    }

    private func decodeWindow(_ source: MeetingAudioSource, window: UInt64, _ samples: [Float], epoch: UInt64) {
        let audio: STTAudioSource =
            isStreaming
            ? .stream(Self.chunks(of: samples), sampleRate: 16_000) : .samples(samples, sampleRate: 16_000)
        transcribe(
            audio, source: source, window: window, epoch: epoch,
            fallback: .decoding(source, isStreaming: isStreaming))
    }

    private static func chunks(of samples: [Float]) -> AsyncStream<[Float]> {
        let chunkSamples = 4_096
        return AsyncStream { continuation in
            for start in stride(from: 0, to: samples.count, by: chunkSamples) {
                continuation.yield(Array(samples[start..<min(start + chunkSamples, samples.count)]))
            }
            continuation.finish()
        }
    }

    private func transcribe(
        _ audio: STTAudioSource, source: MeetingAudioSource, window: UInt64, epoch: UInt64,
        fallback: MeetingHostFailure
    ) {
        let results = engine(for: source).transcribe(audio)
        launch(.recognition(source), epoch: epoch) { report in
            do {
                for try await result in results {
                    await report(.recognized(source, window: window, text: result.text, state: result.state))
                }
                return .recognitionEnded(source, window: window, nil)
            } catch {
                return .recognitionEnded(source, window: window, fallback.wrapping(error))
            }
        }
    }

    private func openDiarizer(_ source: MeetingAudioSource, epoch: UInt64) {
        guard let labelling = modules.labelling else {
            preconditionFailure("the Rust bridge asked for labels the meeting was not given")
        }
        let load = labellerLoad ?? Task { try await labelling.load() }
        labellerLoad = load
        launch(.labelling(source), epoch: epoch) { [weak self] _ in
            do {
                let labeller = try await load.value
                let diarizer = try await labeller.makeDiarizer(for: source)
                await self?.adopt(diarizer, from: labeller, for: source, load: load)
                return .diarizerOpened(
                    source,
                    .success(
                        MeetingDiarizerShape(
                            slotCount: diarizer.slotCount, frameSeconds: diarizer.frameSeconds,
                            embedsVoices: diarizer.embedsVoices)))
            } catch {
                return .diarizerOpened(
                    source, .failure(MeetingHostFailure.labelling(source).wrapping(error)))
            }
        }
    }

    private func adopt(
        _ diarizer: any RustMeetingDiarizer, from labeller: any RustMeetingLabeller, for source: MeetingAudioSource,
        load: Task<any RustMeetingLabeller, any Error>
    ) {
        guard labellerLoad == load else { return }
        self.labeller = labeller
        diarizers[source] = diarizer
    }

    private func label(
        _ source: MeetingAudioSource, _ operation: UInt64, epoch: UInt64,
        _ work: @escaping @Sendable (any RustMeetingDiarizer) async throws -> MeetingLabelResult
    ) {
        guard let diarizer = diarizers[source] else {
            preconditionFailure("the Rust bridge labelled a lane whose diarizer never opened")
        }
        launch(.labelling(source), epoch: epoch) { _ in
            do {
                return .labelled(source, operation: operation, .success(try await work(diarizer)))
            } catch {
                return .labelled(
                    source, operation: operation,
                    .failure(MeetingHostFailure.labelling(source).wrapping(error)))
            }
        }
    }
}
