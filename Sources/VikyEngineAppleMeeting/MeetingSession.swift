import Foundation
import VikyEngineCore

public struct MeetingSTTLane: Sendable {
    public let engine: any STTEngine
    public let windowSeconds: Double
    public init(engine: any STTEngine, windowSeconds: Double) {
        precondition(windowSeconds.isFinite && windowSeconds > 0)
        self.engine = engine
        self.windowSeconds = windowSeconds
    }
}

/// What live speaker labelling needs: the diarizer and embedder models and the lane's batch decoder.
public struct MeetingLabellingModules: Sendable {
    /// The FluidAudio models root `NemotronDiarizerProvisioner` installs into.
    public let diarizerRootDirectory: URL
    /// The pyannote folder `DiarizerProvisioner` installs; nil runs without voice matching.
    public let embedderModelsDirectory: URL?
    public let makeDecoder: MeetingEnhancer.DecoderFactory
    public let vocabulary: [String]

    public init(
        diarizerRootDirectory: URL, embedderModelsDirectory: URL?,
        makeDecoder: @escaping MeetingEnhancer.DecoderFactory, vocabulary: [String]
    ) {
        self.diarizerRootDirectory = diarizerRootDirectory
        self.embedderModelsDirectory = embedderModelsDirectory
        self.makeDecoder = makeDecoder
        self.vocabulary = vocabulary
    }
}

public actor MeetingSession {
    public typealias Modules = MeetingModules

    /// The delivery grid shared by the live STT windows and the labeller, `[k·30, (k+1)·30)` on
    /// the meeting timeline: the owner's choice, and daisy's `liveDiarizeIntervalSec = 30`.
    public static let labelGridSeconds: Double = 30

    /// One grid window of 16 kHz audio: the labeller feed must hold a whole window between two
    /// drains, which wait for the models to load and for each labeller call.
    package static let labellerFeedCapacitySamples = 480_000

    package typealias ArchiveFactory = @Sendable (MeetingStartRequest) -> any MeetingAudioArchiving
    package typealias ReaderFactory = @Sendable (URL) throws -> MeetingAudioFileReader
    package typealias Clock = @Sendable () -> Double

    let modules: Modules
    private let archiveFactory: ArchiveFactory
    private let readerFactory: ReaderFactory
    private let clock: Clock
    let finalizationDeadline: Duration?
    let labellingBackend: MeetingLabellingBackend.Loader
    private var continuation: AsyncStream<MeetingEvent>.Continuation?
    private var active = false
    private var take = MeetingTake()
    private var activeEpoch: UInt64 = 0
    private var stopping = false
    private var startedAt = 0.0
    private var capturedDuration: Double?
    private var captureEndSeconds = 0.0
    private var captureRequest: MeetingStartRequest?
    private var forcedStopTask: Task<Void, Never>?

    private var deferred: Bool { !modules.systemSTT.engine.capabilities.streaming }
    private var archive: (any MeetingAudioArchiving)?
    private var tasks: [Task<Void, Never>] = []
    private var captureTasks: [Task<Void, Never>] = []
    var opening: MeetingCaptureOpening?
    private var capturingSources: Set<MeetingAudioSource> = []
    private var taskTracker: MeetingTaskTracker?
    private var replayTask: Task<Result<MeetingResult, EngineFailure>?, Never>?
    private var replayProviderTasks: [Task<EngineFailure?, Never>] = []
    private var replayReaderTask: Task<ReplayReadOutcome, Never>?
    private var replayWindowGate: ReplayWindowGate?
    private var replayArchiveSources: Set<MeetingAudioSource> = []
    private var replaying = false
    private var mailboxes: [MeetingAudioSource: BoundedAudioMailbox] = [:]
    private var allMailboxes: [BoundedAudioMailbox] = []
    private var timelines: [MeetingAudioSource: MeetingTimeline] = [:]
    private var assembler = MeetingTranscriptAssembler()
    private var segments: [MeetingTranscriptSegment] = []
    private var failures: [MeetingAudioSource: EngineFailure] = [:]
    private var archiveFrames: [MeetingAudioSource: Bool] = [:]
    private var laneSawSignal: Set<MeetingAudioSource> = []
    /// Mean-absolute energy per unsettled (or settled but not yet released) STT window, for the
    /// hallucination filter. An entry lives until its window's segment is released, its window
    /// settles empty, or its lane stops transcribing — never longer than the window backlog.
    private var windowEnergy:
        [MeetingAudioSource: [MeetingSTTWindowID: (start: Double, end: Double, sum: Double, count: Int)]] = [:]
    private var lastSourceStates: [MeetingAudioSource: MeetingSourceState] = [:]
    var origin = 0.0
    private var laneDurations: [MeetingAudioSource: Double] = [:]
    private var currentWindow: [MeetingAudioSource: MeetingSTTWindowID] = [:]
    private var windowEnds: [MeetingAudioSource: Double] = [:]
    private var settledWindows: [MeetingAudioSource: Set<MeetingSTTWindowID>] = [:]
    private var activeWindows: [MeetingAudioSource: Set<MeetingSTTWindowID>] = [:]
    private var sttDisabled: Set<MeetingAudioSource> = []
    private var lastLevelAt: [MeetingAudioSource: Double] = [:]
    var labellingGeneration: UInt64 = 0
    var labellerFeeds: [MeetingAudioSource: MeetingCaptureMailbox] = [:]
    var labellerSetup: Task<[MeetingAudioSource: MeetingLaneLabeller], Error>?
    var labellers: [MeetingAudioSource: MeetingLaneLabeller] = [:]
    var labellingTasks: [MeetingAudioSource: Task<Void, Never>] = [:]
    var labellingSources: [MeetingAudioSource] = []
    var labellingStopped: Set<MeetingAudioSource> = []
    var labellingFinishedSeconds: [MeetingAudioSource: Double] = [:]
    var labelledWindows: [MeetingLabelledWindow] = []
    var labelledSpeakers: [MeetingSpeakerProfile] = []

    public init(modules: Modules, finalizationDeadline: Duration? = nil) {
        self.init(
            modules: modules,
            archiveFactory: { request in
                MeetingAudioArchive(
                    systemURL: request.systemAudioURL,
                    microphoneURL: request.microphoneAudioURL)
            },
            readerFactory: { try MeetingAudioFileReader(url: $0) },
            clock: { ProcessInfo.processInfo.systemUptime },
            finalizationDeadline: finalizationDeadline)
    }

    package init(
        modules: Modules,
        archiveFactory: @escaping ArchiveFactory,
        readerFactory: @escaping ReaderFactory = { try MeetingAudioFileReader(url: $0) },
        clock: @escaping Clock,
        finalizationDeadline: Duration? = nil,
        labellingBackend: @escaping MeetingLabellingBackend.Loader = MeetingLabellingBackend.production
    ) {
        self.modules = modules
        self.archiveFactory = archiveFactory
        self.readerFactory = readerFactory
        self.clock = clock
        self.finalizationDeadline = finalizationDeadline
        self.labellingBackend = labellingBackend
    }

    public func events() -> AsyncStream<MeetingEvent> {
        continuation?.finish()
        // Control and durable transcript events are never dropped. Audio stays sample-budgeted at
        // the mailbox boundary; this stream only carries state, failures, levels, and settled text.
        let (stream, next) = AsyncStream<MeetingEvent>.makeStream(bufferingPolicy: .unbounded)
        continuation = next
        return stream
    }

    public func start(_ request: MeetingStartRequest) async throws {
        guard !active else { throw failure(code: "meeting-already-active", message: "a meeting is already active") }
        replaying = false
        let epoch = beginTake()
        captureEndSeconds = 0
        captureRequest = request
        timelines.removeAll()
        capturingSources = Set(configuredSources)
        laneDurations.removeAll()
        currentWindow.removeAll()
        windowEnds.removeAll()
        settledWindows.removeAll()
        activeWindows.removeAll()
        sttDisabled.removeAll()
        lastLevelAt.removeAll()
        mailboxes.removeAll()
        allMailboxes.removeAll()
        resetLabelling()
        taskTracker = MeetingTaskTracker()
        emit(.stateChanged(.preparing))
        do {
            guard modules.microphoneSTT.map({ $0.engine.capabilities.streaming == !deferred }) ?? true else {
                throw failure(
                    code: "meeting-stt-mixed-modes",
                    message: "meeting lanes must share live or after-Stop transcription mode")
            }
            if deferred {
                guard request.archivesAudio else {
                    throw failure(
                        code: "meeting-deferred-requires-archive",
                        message:
                            "After-Stop transcription requires retained audio; recording cannot start without archiving"
                    )
                }
            } else {
                try await prepareLanes()
            }
            guard startIsCurrent(epoch) else { throw CancellationError() }
            let archive: any MeetingAudioArchiving
            if request.archivesAudio {
                archive = archiveFactory(request)
            } else {
                archive = MeetingNullArchive()
            }
            self.archive = archive
            if !deferred {
                startLabelling(request)
                startSTTLane(source: .system, lane: modules.systemSTT, epoch: epoch)
                if let lane = modules.microphoneSTT { startSTTLane(source: .microphone, lane: lane, epoch: epoch) }
            }
            let systemStream = try await openSystemCapture()
            guard startIsCurrent(epoch) else { throw CancellationError() }
            emit(.sourceState(.system, .waitingForSignal))
            startSystemTask(stream: systemStream, epoch: epoch)
            if let microphone = modules.microphone, let micLane = modules.microphoneSTT {
                do {
                    let stream = try await openMicrophoneCapture(microphone, device: request.microphoneDevice)
                    guard startIsCurrent(epoch) else { throw CancellationError() }
                    emit(.sourceState(.microphone, .waitingForSignal))
                    startMicrophoneTask(stream: stream, lane: micLane, epoch: epoch)
                } catch {
                    guard startIsCurrent(epoch), !Task.isCancelled else { throw error }
                    let failure = asFailure(
                        error, code: "meeting-microphone-start-failed", message: "meeting microphone could not start")
                    capturingSources.remove(.microphone)
                    failures[.microphone] = failure
                    emit(.sourceState(.microphone, .failed(failure)))
                    emit(.failure(source: .microphone, failure))
                }
            }
            if capturingSources.isEmpty { settleRecording(epoch: epoch) } else { emit(.stateChanged(.recording)) }
        } catch {
            guard startIsCurrent(epoch) else {
                throw failure(
                    code: "meeting-start-cancelled", message: "meeting start was interrupted by stop or cancel")
            }
            take.settling = true
            await cleanupActiveTake()
            settle(result(state: .failed))
            throw error
        }
    }

    private func beginTake() -> UInt64 {
        active = true
        take = MeetingTake()
        activeEpoch &+= 1
        stopping = false
        startedAt = clock()
        origin = startedAt
        capturedDuration = nil
        forcedStopTask = nil
        assembler = MeetingTranscriptAssembler()
        segments.removeAll()
        failures.removeAll()
        archiveFrames.removeAll()
        laneSawSignal.removeAll()
        windowEnergy.removeAll()
        lastSourceStates.removeAll()
        return activeEpoch
    }

    /// Whether the start with `epoch` still owns the session: no stop or cancel ran while it was
    /// suspended.
    private func startIsCurrent(_ epoch: UInt64) -> Bool {
        active && activeEpoch == epoch && !stopping
    }

    public func stopArchiving() async {
        guard active, archive != nil else { return }
        if deferred {
            recordFailure(
                EngineFailure(
                    module: .audioInput, kind: .recoverable,
                    code: "meeting-deferred-archive-stopped",
                    message: "After-Stop capture stopped because audio retention reached the critical disk policy"),
                source: .system)
            _ = await stop()
        } else {
            await closeArchive(of: take)
        }
    }

    public func stop() async -> MeetingResult {
        if active, replaying, replayTask != nil { return await terminateReplay(state: .cancelled) }
        let take = take
        guard active else { return take.result ?? result(state: .idle) }
        if stopping { return await settlement(of: take) }
        stopping = true
        let opening = opening
        opening?.cancel()
        emit(.stateChanged(.stopping))
        await modules.system.stop()
        if take.settling { return await settlement(of: take) }
        if let microphone = modules.microphone { await microphone.stopMeetingCapture() }
        if take.settling { return await settlement(of: take) }
        await opening?.settled()
        if take.settling { return await settlement(of: take) }
        for task in captureTasks { await task.value }
        if take.settling { return await settlement(of: take) }
        captureTasks.removeAll()
        capturedDuration = max(captureEndSeconds, max(0, clock() - startedAt))
        for mailbox in allMailboxes { mailbox.finish() }
        for feed in labellerFeeds.values { feed.finish() }
        emit(.stateChanged(.transcribing))
        if deferred, let request = captureRequest {
            await closeArchive(of: take)
            if take.settling { return await settlement(of: take) }
            await decodeDeferredArchives(
                systemURL: request.systemAudioURL,
                microphoneURL: modules.microphoneSTT == nil ? nil : request.microphoneAudioURL,
                epoch: activeEpoch)
            if take.settling { return await settlement(of: take) }
            if Task.isCancelled { return await cancel() }
        }
        await settleSTTTasks(of: take)
        if take.settling { return await settlement(of: take) }
        await settleLabelling()
        if take.settling { return await settlement(of: take) }
        take.settling = true
        tasks.removeAll()
        windowEnergy.removeAll()
        taskTracker = nil
        allMailboxes.removeAll()
        await closeArchive(of: take)
        failConfiguredSourcesWithoutSignal()
        return settle(result(state: failures.isEmpty ? .completed : .partial))
    }

    public func cancel() async -> MeetingResult {
        if active, replaying, replayTask != nil { return await terminateReplay(state: .cancelled) }
        let take = take
        guard active else { return take.result ?? result(state: .idle) }
        if take.settling { return await settlement(of: take) }
        take.settling = true
        stopping = true
        activeEpoch &+= 1
        if let gate = replayWindowGate { await gate.resolve(.cancelled) }
        for task in replayProviderTasks { task.cancel() }
        replayProviderTasks.removeAll()
        await cleanupActiveTake()
        return settle(result(state: .cancelled))
    }

    private func settlement(of take: MeetingTake) async -> MeetingResult {
        await withCheckedContinuation { take.join($0) }
    }

    @discardableResult
    private func settle(_ final: MeetingResult) -> MeetingResult {
        active = false
        stopping = false
        activeEpoch &+= 1
        opening = nil
        replayTask = nil
        emit(.stateChanged(final.state))
        emit(.finished(final))
        take.settle(final)
        return final
    }

    public func replay(_ request: MeetingReplayRequest) async throws -> MeetingResult {
        guard !active else { throw failure(code: "meeting-already-active", message: "a meeting is already active") }
        guard request.systemAudioURL != nil || request.microphoneAudioURL != nil else {
            throw failure(code: "meeting-replay-empty", message: "meeting replay requires at least one archive")
        }
        replaying = true
        let epoch = beginTake()
        let take = take
        replayProviderTasks.removeAll()
        replayReaderTask = nil
        replayWindowGate = nil
        replayArchiveSources = Set(
            [
                request.systemAudioURL == nil ? nil : MeetingAudioSource.system,
                request.microphoneAudioURL == nil ? nil : MeetingAudioSource.microphone,
            ].compactMap { $0 })
        for source in replayArchiveSources { archiveFrames[source] = true }
        emit(.stateChanged(.preparing))
        let task = Task { [weak self] () -> Result<MeetingResult, EngineFailure>? in
            guard let self else {
                return .failure(
                    EngineFailure(
                        module: .session, kind: .recoverable, code: "meeting-replay-session-deallocated",
                        message: "meeting replay session ended before settlement"))
            }
            return await self.runReplay(request, epoch: epoch)
        }
        replayTask = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { await self.cancelReplay(epoch) }
        }
        guard let outcome else { return await settlement(of: take) }
        return try outcome.get()
    }

    private func cancelReplay(_ epoch: UInt64) async {
        if active, activeEpoch == epoch { _ = await cancel() }
    }

    private func runReplay(
        _ request: MeetingReplayRequest, epoch: UInt64
    ) async -> Result<MeetingResult, EngineFailure>? {
        if deferred {
            await decodeDeferredArchives(
                systemURL: request.systemAudioURL, microphoneURL: request.microphoneAudioURL, epoch: epoch)
            guard active, activeEpoch == epoch else { return nil }
            return finishReplay(state: failures.isEmpty ? .completed : .partial, epoch: epoch)
        }
        do {
            try await prepareLanes()
        } catch {
            let replayFailure = asFailure(
                error, code: "meeting-replay-prepare-failed", message: "meeting replay STT preparation failed")
            guard active, activeEpoch == epoch else { return nil }
            settle(result(state: .failed, segments: []))
            return .failure(replayFailure)
        }
        guard active, activeEpoch == epoch else { return nil }
        emit(.stateChanged(.transcribing))
        var replayFailures: [MeetingAudioSource: EngineFailure] = [:]
        for (source, url) in [
            (MeetingAudioSource.system, request.systemAudioURL), (.microphone, request.microphoneAudioURL),
        ] {
            guard let url else { continue }
            guard active, activeEpoch == epoch else { return nil }
            do {
                let reader = try readerFactory(url)
                let lane = source == .system ? modules.systemSTT : modules.microphoneSTT
                guard let lane else {
                    let replayFailure = failure(
                        code: "meeting-replay-source-unavailable",
                        message: "meeting replay source=\(source.rawValue) has no configured STT lane")
                    replayFailures[source] = replayFailure
                    emit(.failure(source: source, replayFailure))
                    continue
                }
                let cursor = ReplayCursor(reader: reader)
                let windowSamples = max(1, Int((lane.windowSeconds * 16_000).rounded(.down)))
                var windowNumber = 0
                var windowStartSamples = 0
                while true {
                    guard active, activeEpoch == epoch else { return nil }
                    let readGate = ReplayWindowGate()
                    replayWindowGate = readGate
                    let readTask = Task<ReplayReadOutcome, Never> {
                        let readOutcome: ReplayReadOutcome
                        do { readOutcome = .data(try await cursor.hasData()) } catch {
                            readOutcome = .failure(
                                EngineFailure(
                                    module: .stt, kind: .recoverable, code: "meeting-replay-reader-failed",
                                    message: "meeting replay reader failed", underlying: "\(error)"))
                        }
                        await readGate.resolve(.finished)
                        return readOutcome
                    }
                    replayReaderTask = readTask
                    let readWait = await waitForReplayWindow(readGate)
                    guard active, activeEpoch == epoch else {
                        readTask.cancel()
                        return nil
                    }
                    replayReaderTask = nil
                    replayWindowGate = nil
                    switch readWait {
                    case .cancelled:
                        readTask.cancel()
                        return nil
                    case .deadline:
                        readTask.cancel()
                        return finishReplay(
                            state: .partial, epoch: epoch, source: source,
                            failure: failure(
                                code: "meeting-replay-reader-deadline",
                                message: "meeting replay reader exceeded finalization deadline"))
                    case .finished:
                        switch await readTask.value {
                        case .data(false): break
                        case .data(true): break
                        case .failure(let replayFailure): throw replayFailure
                        }
                    }
                    if case .data(false) = await readTask.value { break }
                    let windowID = MeetingSTTWindowID(rawValue: windowNumber)
                    let start = Double(windowStartSamples) / 16_000
                    // The end is corrected synchronously when the pull stream reaches EOF, before
                    // the provider can emit its final result. A short final window is never given
                    // the nominal duration.
                    assembler.beginWindow(source: source, id: windowID, range: start...start)
                    let windowCursor = ReplayWindowCursor(cursor: cursor, limit: windowSamples)
                    let audio = AsyncStream<[Float]>(unfolding: { [windowCursor, weak self] in
                        do {
                            guard let chunk = try await windowCursor.next() else {
                                let sent = await windowCursor.sentSamples()
                                await self?.updateReplayWindow(
                                    source: source, id: windowID, start: start, sentSamples: sent, epoch: epoch)
                                return nil
                            }
                            return chunk
                        } catch {
                            await cursor.recordFailure(
                                EngineFailure(
                                    module: .stt, kind: .recoverable, code: "meeting-replay-reader-failed",
                                    message: "meeting replay reader failed", underlying: "\(error)"))
                            let sent = await windowCursor.sentSamples()
                            await self?.updateReplayWindow(
                                source: source, id: windowID, start: start, sentSamples: sent, epoch: epoch)
                            return nil
                        }
                    })
                    let results = lane.engine.transcribe(.stream(audio, sampleRate: 16_000))
                    let providerGate = ReplayWindowGate()
                    replayWindowGate = providerGate
                    let providerTask = Task<EngineFailure?, Never> { [weak self] in
                        var providerFailure: EngineFailure?
                        do {
                            for try await result in results {
                                await self?.consume(result, source: source, windowID: windowID, epoch: epoch)
                            }
                        } catch {
                            providerFailure =
                                (error as? EngineFailure)
                                ?? EngineFailure(
                                    module: .stt, kind: .recoverable, code: "meeting-replay-provider-failed",
                                    message: "meeting replay provider failed", underlying: "\(error)")
                        }
                        await providerGate.resolve(.finished)
                        return providerFailure
                    }
                    replayProviderTasks.append(providerTask)
                    let providerWait = await waitForReplayWindow(providerGate)
                    guard active, activeEpoch == epoch else {
                        providerTask.cancel()
                        return nil
                    }
                    replayWindowGate = nil
                    switch providerWait {
                    case .cancelled:
                        providerTask.cancel()
                        replayProviderTasks.removeAll()
                        return nil
                    case .deadline:
                        providerTask.cancel()
                        replayProviderTasks.removeAll()
                        return finishReplay(
                            state: .partial, epoch: epoch, source: source,
                            failure: failure(
                                code: "meeting-replay-finalization-deadline",
                                message: "meeting replay finalization exceeded configured deadline"))
                    case .finished:
                        replayProviderTasks.removeAll()
                        if let providerFailure = await providerTask.value { throw providerFailure }
                    }
                    if let failure = await cursor.failure() { throw failure }
                    let sent = await windowCursor.sentSamples()
                    guard sent > 0 else { break }
                    windowStartSamples += sent
                    windowNumber += 1
                }
            } catch {
                guard active, activeEpoch == epoch else { return nil }
                let replayFailure = asFailure(
                    error, code: "meeting-replay-failed", message: "meeting replay failed for \(source.rawValue)")
                replayFailures[source] = replayFailure
                emit(.failure(source: source, replayFailure))
            }
        }
        guard active, activeEpoch == epoch else { return nil }
        failures = replayFailures
        return finishReplay(state: replayFailures.isEmpty ? .completed : .partial, epoch: epoch)
    }

    private func decodeDeferredArchives(systemURL: URL?, microphoneURL: URL?, epoch: UInt64) async {
        for (source, url) in [(MeetingAudioSource.system, systemURL), (.microphone, microphoneURL)] {
            guard let url else { continue }
            guard active, activeEpoch == epoch else { return }
            do {
                guard let lane = source == .system ? modules.systemSTT : modules.microphoneSTT else {
                    throw failure(
                        code: "meeting-replay-source-unavailable",
                        message: "No decoder is configured for \(source.rawValue)")
                }
                let reader = try readerFactory(url)
                let total = await reader.totalSamples
                guard active, activeEpoch == epoch, !Task.isCancelled else { return }
                archiveFrames[source] = total > 0
                guard total > 0 else {
                    throw EngineFailure(
                        module: .stt, kind: .recoverable, code: "meeting-deferred-empty-archive",
                        message: "After-Stop audio archive is empty for \(source.rawValue)")
                }
                if replaying { capturedDuration = max(capturedDuration ?? 0, Double(total) / 16_000) }
                let prepareGate = ReplayWindowGate()
                replayWindowGate = prepareGate
                let prepareTask = Task<EngineFailure?, Never> {
                    var failure: EngineFailure?
                    do { try await lane.engine.prepare() } catch {
                        failure = asFailure(
                            error, code: "meeting-deferred-prepare-failed",
                            message: "After-Stop STT preparation failed for \(source.rawValue)")
                    }
                    await prepareGate.resolve(.finished)
                    return failure
                }
                replayProviderTasks = [prepareTask]
                let prepared = await waitForReplayWindow(prepareGate)
                guard active, activeEpoch == epoch else {
                    prepareTask.cancel()
                    return
                }
                replayProviderTasks.removeAll()
                replayWindowGate = nil
                switch prepared {
                case .cancelled:
                    prepareTask.cancel()
                    return
                case .deadline:
                    prepareTask.cancel()
                    throw EngineFailure(
                        module: .stt, kind: .recoverable, code: "meeting-deferred-prepare-deadline",
                        message: "After-Stop model preparation exceeded its configured deadline")
                case .finished:
                    if let error = await prepareTask.value { throw error }
                }
                guard active, activeEpoch == epoch else { return }
                let windowSamples = Int(Self.labelGridSeconds * 16_000)
                var startSample: Int64 = 0
                var index = 0
                while startSample < total {
                    guard active, activeEpoch == epoch else { return }
                    let count = Int(min(Int64(windowSamples), total - startSample))
                    let samples = try await reader.samples(from: startSample, count: count)
                    guard active, activeEpoch == epoch, !Task.isCancelled else { return }
                    guard samples.count == count else {
                        throw EngineFailure(
                            module: .stt, kind: .recoverable, code: "meeting-deferred-short-read",
                            message:
                                "After-Stop archive returned \(samples.count) of \(count) requested samples for \(source.rawValue)"
                        )
                    }
                    let id = MeetingSTTWindowID(rawValue: index)
                    let start = Double(startSample) / 16_000
                    let end = Double(startSample + Int64(count)) / 16_000
                    assembler.beginWindow(source: source, id: id, range: start...end)
                    activeWindows[source, default: []].insert(id)
                    windowEnergy[source, default: [:]][id] = (
                        start, end, samples.reduce(0.0) { $0 + Double(abs($1)) }, count
                    )
                    let gate = ReplayWindowGate()
                    replayWindowGate = gate
                    let results = lane.engine.transcribe(.samples(samples, sampleRate: 16_000))
                    let windowIndex = index
                    let task = Task<EngineFailure?, Never> { [weak self] in
                        var final = false
                        var failure: EngineFailure?
                        do {
                            for try await result in results {
                                if result.state == .final { final = true }
                                await self?.consume(result, source: source, windowID: id, epoch: epoch)
                            }
                            if !final {
                                failure = EngineFailure(
                                    module: .stt, kind: .recoverable, code: "meeting-deferred-no-final",
                                    message:
                                        "After-Stop decoder produced no final result for \(source.rawValue) window \(windowIndex)"
                                )
                            }
                        } catch {
                            failure =
                                (error as? EngineFailure)
                                ?? EngineFailure(
                                    module: .stt, kind: .recoverable,
                                    code: "meeting-deferred-provider-failed",
                                    message: "After-Stop decoding failed for \(source.rawValue)",
                                    underlying: error.localizedDescription)
                        }
                        await gate.resolve(.finished)
                        return failure
                    }
                    replayProviderTasks = [task]
                    let outcome = await waitForReplayWindow(gate)
                    guard active, activeEpoch == epoch else {
                        task.cancel()
                        return
                    }
                    replayWindowGate = nil
                    replayProviderTasks.removeAll()
                    switch outcome {
                    case .cancelled:
                        task.cancel()
                        return
                    case .deadline:
                        task.cancel()
                        throw EngineFailure(
                            module: .stt, kind: .recoverable, code: "meeting-deferred-finalization-deadline",
                            message: "After-Stop decoding exceeded its configured deadline for \(source.rawValue)")
                    case .finished:
                        if let error = await task.value { throw error }
                    }
                    startSample += Int64(count)
                    index += 1
                }
            } catch {
                guard active, activeEpoch == epoch else { return }
                let error = asFailure(
                    error, code: "meeting-deferred-failed",
                    message: "After-Stop transcription failed for \(source.rawValue)")
                recordFailure(error, source: source)
                emit(.sourceState(source, .failed(error)))
                emit(.failure(source: source, error))
            }
        }
    }

    private func cleanupActiveTake() async {
        activeEpoch &+= 1
        stopping = true
        let opening = opening
        opening?.cancel()
        await modules.system.stop()
        if let microphone = modules.microphone { await microphone.stopMeetingCapture() }
        await opening?.settled()
        for task in captureTasks { await task.value }
        captureTasks.removeAll()
        for mailbox in allMailboxes { mailbox.finish() }
        for task in tasks { task.cancel() }
        tasks.removeAll()
        taskTracker = nil
        allMailboxes.removeAll()
        windowEnergy.removeAll()
        mailboxes.removeAll()
        await tearDownLabelling()
        await closeArchive(of: take)
    }

    private func settleSTTTasks(of take: MeetingTake) async {
        guard let tracker = taskTracker else { return }
        guard let deadline = finalizationDeadline else {
            await tracker.wait()
            return
        }
        let settlement = Task { await tracker.wait() }
        let gate = MeetingSettlementGate()
        let deadlineTask = Task {
            try? await Task.sleep(for: deadline)
            await gate.resolve(settled: false)
        }
        Task {
            await settlement.value
            await gate.resolve(settled: true)
        }
        let settled = await gate.wait()
        deadlineTask.cancel()
        guard !settled, !take.settling else { return }
        for task in tasks { task.cancel() }
        settlement.cancel()
        activeEpoch &+= 1
        let allowed = String(describing: deadline)
        for source in [MeetingAudioSource.system, MeetingAudioSource.microphone]
        where activeWindows[source]?.isEmpty == false {
            guard failures[source] == nil else { continue }
            let failure = failure(
                code: "meeting-stt-finalization-deadline",
                message:
                    "meeting STT finalization exceeded allowed=\(allowed), actual=at least \(allowed), asked=finalization"
            )
            failures[source] = failure
            emit(.failure(source: source, failure))
        }
    }

    private func trackedTask(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let tracker = taskTracker
        tracker?.add()
        return Task {
            defer { tracker?.completed() }
            await operation()
        }
    }

    private func prepareLanes() async throws {
        let lanes = [modules.systemSTT, modules.microphoneSTT].compactMap { $0 }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for lane in lanes { group.addTask { try await lane.engine.prepare() } }
            try await group.waitForAll()
        }
    }

    private func startSTTLane(source: MeetingAudioSource, lane: MeetingSTTLane, epoch: UInt64) {
        laneDurations[source] = lane.windowSeconds
        openWindow(source: source, lane: lane, id: MeetingSTTWindowID(rawValue: 0), start: 0, epoch: epoch)
    }

    private func openWindow(
        source: MeetingAudioSource, lane: MeetingSTTLane, id: MeetingSTTWindowID, start: Double, epoch: UInt64
    ) {
        let end = start + lane.windowSeconds
        currentWindow[source] = id
        windowEnds[source] = end
        activeWindows[source, default: []].insert(id)
        assembler.beginWindow(source: source, id: id, range: start...end)
        let mailbox = BoundedAudioMailbox()
        mailboxes[source] = mailbox
        allMailboxes.append(mailbox)
        let audio = AsyncStream<[Float]>(unfolding: { [mailbox, weak self] in
            do { return try await mailbox.next() } catch {
                await self?.sourceFailed(source, error: error, epoch: epoch)
                return nil
            }
        })
        let results = lane.engine.transcribe(.stream(audio, sampleRate: 16_000))
        let consumer = trackedTask { [weak self] in
            do {
                for try await result in results {
                    await self?.consume(result, source: source, windowID: id, epoch: epoch)
                }
            } catch { await self?.sourceFailed(source, error: error, epoch: epoch) }
        }
        tasks.append(consumer)
    }

    private func consume(_ result: STTResult, source: MeetingAudioSource, windowID: MeetingSTTWindowID, epoch: UInt64)
        async
    {
        guard active, epoch == activeEpoch else { return }
        let events = assembler.consume(result, source: source, windowID: windowID)
        if result.state == .final {
            settledWindows[source, default: []].insert(windowID)
            activeWindows[source]?.remove(windowID)
        }
        for event in events {
            switch event {
            case .transcriptSegment(let segment):
                let meanAbs = meanAbs(for: segment, source: source)
                guard MeetingHallucinationFilter.keeps(text: segment.text, meanAbs: meanAbs) else { continue }
                segments.append(segment)
            case .failure(let failedSource, let failure):
                if let failedSource, failures[failedSource] == nil {
                    failures[failedSource] = failure
                    sttDisabled.insert(failedSource)
                    windowEnergy[failedSource] = nil
                    mailboxes[failedSource]?.finish(error: failure)
                    emit(.sourceState(failedSource, .failed(failure)))
                }
            default:
                break
            }
            emit(event)
        }
        if result.state == .final { pruneReleasedWindowEnergy(source: source) }
    }

    private func meanAbs(for segment: MeetingTranscriptSegment, source: MeetingAudioSource) -> Float {
        let overlapping = (windowEnergy[source] ?? [:]).values.filter {
            $0.end > segment.startSeconds && $0.start < segment.endSeconds
        }
        let count = overlapping.reduce(0) { $0 + $1.count }
        guard count > 0 else { return .greatestFiniteMagnitude }
        let sum = overlapping.reduce(0.0) { $0 + $1.sum }
        return Float(sum / Double(count))
    }

    /// Drops the energy of every settled window the assembler has already released. Segments
    /// release in window order up to the first unsettled window, so a settled window after that
    /// frontier still has its segment staged and keeps its entry until it is released.
    private func pruneReleasedWindowEnergy(source: MeetingAudioSource) {
        let frontier = activeWindows[source]?.min()
        for id in settledWindows[source] ?? [] where frontier.map({ id < $0 }) ?? true {
            windowEnergy[source]?[id] = nil
        }
        if windowEnergy[source]?.isEmpty == true { windowEnergy[source] = nil }
    }

    /// The windows whose energy is currently held for `source`, in order.
    package func windowEnergyWindowIDs(source: MeetingAudioSource) -> [MeetingSTTWindowID] {
        (windowEnergy[source]?.keys).map { $0.sorted() } ?? []
    }

    private func startSystemTask(stream: AsyncThrowingStream<SystemAudioEvent, Error>, epoch: UInt64) {
        let task = trackedTask { [weak self] in
            do {
                for try await event in stream {
                    guard let self else { return }
                    switch event {
                    case .backend(let backend): await self.emit(.captureBackend(backend))
                    case .packet(let packet):
                        await self.consume(packet, source: .system, lane: self.modules.systemSTT, epoch: epoch)
                    }
                }
                await self?.captureEnded(
                    .system, code: "meeting-system-capture-ended",
                    message: "system audio capture stream ended before intentional stop", epoch: epoch)
            } catch { await self?.captureLost(.system, error: error, epoch: epoch) }
        }
        tasks.append(task)
        captureTasks.append(task)
    }

    private func startMicrophoneTask(
        stream: AsyncThrowingStream<MeetingCapturePacket, Error>, lane: MeetingSTTLane, epoch: UInt64
    ) {
        let task = trackedTask { [weak self] in
            do {
                for try await packet in stream {
                    await self?.consume(packet, source: .microphone, lane: lane, epoch: epoch)
                }
                await self?.captureEnded(
                    .microphone, code: "meeting-microphone-capture-ended",
                    message: "microphone capture stream ended before intentional stop", epoch: epoch)
            } catch { await self?.captureLost(.microphone, error: error, epoch: epoch) }
        }
        tasks.append(task)
        captureTasks.append(task)
    }

    private func captureEnded(_ source: MeetingAudioSource, code: String, message: String, epoch: UInt64) async {
        guard !stopping else { return }
        let failure = EngineFailure(module: .audioInput, kind: .recoverable, code: code, message: message)
        await captureLost(source, error: failure, epoch: epoch)
    }

    private func consume(
        _ packet: MeetingCapturePacket, source: MeetingAudioSource, lane: MeetingSTTLane, epoch: UInt64
    ) async {
        guard active, epoch == activeEpoch else { return }
        do {
            if timelines[source] == nil { timelines[source] = MeetingTimeline(originSeconds: origin) }
            let chunk = try timelines[source]!.map(packet, source: source)
            captureEndSeconds = max(captureEndSeconds, Double(chunk.startSample + Int64(chunk.samples.count)) / 16_000)
            if !deferred { feedLabeller(chunk, packet: packet, source: source) }
            if let archive {
                do { try await archive.append(chunk, source: source) } catch {
                    await sourceFailed(source, error: error, epoch: epoch)
                    if deferred { settleRecording(epoch: epoch) }
                    return
                }
                archiveFrames[source] = true
            }
            let sawSignal = chunk.samples.contains(where: { $0 != 0 })
            if sawSignal { laneSawSignal.insert(source) }
            let packetEnd = packet.captureEndSeconds - origin
            if lastLevelAt[source].map({ packetEnd - $0 >= SessionPolicy().levelEventInterval }) ?? true {
                lastLevelAt[source] = packetEnd
                emit(.sourceLevel(source, dbFS: levelDBFS(of: chunk.samples)))
            }
            let state: MeetingSourceState = sawSignal ? .active : .waitingForSignal
            if !deferred || failures[source] == nil { emit(.sourceState(source, state)) }
            guard !sttDisabled.contains(source), laneDurations[source] != nil else { return }
            // Windows are cut on the timeline's sample positions, the same ones the archive and the
            // labeller use, so an STT window and its labelled grid window hold the same audio.
            var offset = 0
            while offset < chunk.samples.count {
                var windowID = currentWindow[source] ?? MeetingSTTWindowID(rawValue: 0)
                let partStartSample = chunk.startSample + Int64(offset)
                let partStart = Double(partStartSample) / 16_000
                if partStart >= (windowEnds[source] ?? 0) {
                    guard advanceWindow(source: source, lane: lane, epoch: epoch, containing: partStart) else { return }
                    windowID = currentWindow[source] ?? windowID
                }
                let windowEnd = windowEnds[source] ?? (partStart + lane.windowSeconds)
                let available = max(1, Int(Int64((windowEnd * 16_000).rounded()) - partStartSample))
                let count = min(chunk.samples.count - offset, available)
                let part = Array(chunk.samples[offset..<(offset + count)])
                let partEnd = Double(partStartSample + Int64(count)) / 16_000
                assembler.updateWindowRange(source: source, id: windowID, range: partStart...partEnd)
                guard let mailbox = mailboxes[source] else { return }
                do { try mailbox.offerChecked(part) } catch {
                    sttDisabled.insert(source)
                    await sourceFailed(source, error: error, epoch: epoch)
                    return
                }
                let partSum = part.reduce(0) { $0 + Double(abs($1)) }
                if let energy = windowEnergy[source]?[windowID] {
                    windowEnergy[source]?[windowID] = (
                        start: min(energy.start, partStart), end: max(energy.end, partEnd),
                        sum: energy.sum + partSum, count: energy.count + part.count
                    )
                } else {
                    windowEnergy[source, default: [:]][windowID] = (
                        start: partStart, end: partEnd, sum: partSum, count: part.count
                    )
                }
                offset += count
                if partEnd >= windowEnd, offset < chunk.samples.count {
                    guard advanceWindow(source: source, lane: lane, epoch: epoch, containing: partEnd) else { return }
                }
            }
        } catch {
            if deferred {
                await captureLost(source, error: error, epoch: epoch)
            } else {
                await sourceFailed(source, error: error, epoch: epoch)
            }
        }
    }

    /// Opens the window on the lane's grid that contains `seconds`: the next one, or a later one
    /// when a capture gap skipped whole windows, so every window stays `[k·w, (k+1)·w)`.
    private func advanceWindow(
        source: MeetingAudioSource, lane: MeetingSTTLane, epoch: UInt64, containing seconds: Double
    ) -> Bool {
        let unsettledCount = activeWindows[source]?.count ?? 0
        if unsettledCount >= 2 {
            let failure = failure(
                code: "meeting-stt-window-backlog",
                message:
                    "meeting STT source=\(source.rawValue) has more than two unsettled windows; max_unsettled_windows=2, buffered_windows=\(unsettledCount), asked_windows=3"
            )
            failures[source] = failure
            sttDisabled.insert(source)
            windowEnergy[source] = nil
            mailboxes[source]?.finish(error: failure)
            emit(.failure(source: source, failure))
            return false
        }
        let current = currentWindow[source] ?? MeetingSTTWindowID(rawValue: 0)
        if let mailbox = mailboxes[source] { mailbox.finish() }
        let index = max(current.rawValue + 1, Int((seconds / lane.windowSeconds).rounded(.down)))
        openWindow(
            source: source, lane: lane, id: MeetingSTTWindowID(rawValue: index),
            start: Double(index) * lane.windowSeconds, epoch: epoch)
        return true
    }

    private func sourceFailed(_ source: MeetingAudioSource, error: Error, epoch: UInt64) async {
        guard active, epoch == activeEpoch else { return }
        let failure = asFailure(
            error, code: "meeting-source-failed", message: "meeting \(source.rawValue) source failed")
        recordFailure(failure, source: source)
        sttDisabled.insert(source)
        windowEnergy[source] = nil
        mailboxes[source]?.finish(error: failure)
        emit(.sourceState(source, .failed(failure)))
        emit(.failure(source: source, failure))
    }

    private func captureLost(_ source: MeetingAudioSource, error: Error, epoch: UInt64) async {
        guard active, epoch == activeEpoch, capturingSources.remove(source) != nil else { return }
        await sourceFailed(source, error: error, epoch: epoch)
        if capturingSources.isEmpty { settleRecording(epoch: epoch) }
    }

    private func settleRecording(epoch: UInt64) {
        guard startIsCurrent(epoch), forcedStopTask == nil else { return }
        forcedStopTask = Task { [weak self] in await self?.stopIfCurrent(epoch) }
    }

    private func stopIfCurrent(_ epoch: UInt64) async {
        if startIsCurrent(epoch) { _ = await stop() }
    }

    private func waitForReplayWindow(_ gate: ReplayWindowGate) async -> ReplayWindowOutcome {
        let sleeper: Task<Void, Never>?
        if let deadline = finalizationDeadline {
            sleeper = Task {
                try? await Task.sleep(for: deadline)
                await gate.resolve(.deadline)
            }
        } else {
            sleeper = nil
        }
        let outcome = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            Task { await gate.resolve(.cancelled) }
        }
        sleeper?.cancel()
        return outcome
    }

    private func terminateReplay(state: MeetingState) async -> MeetingResult {
        let take = take
        if take.settling { return await settlement(of: take) }
        take.settling = true
        replayTask?.cancel()
        activeEpoch &+= 1
        if let gate = replayWindowGate { await gate.resolve(.cancelled) }
        replayReaderTask?.cancel()
        replayReaderTask = nil
        for task in replayProviderTasks { task.cancel() }
        replayProviderTasks.removeAll()
        replayWindowGate = nil
        return settle(result(state: state, segments: []))
    }

    private func finishReplay(
        state: MeetingState, epoch: UInt64, source: MeetingAudioSource? = nil, failure: EngineFailure? = nil
    ) -> Result<MeetingResult, EngineFailure>? {
        guard active, activeEpoch == epoch else { return nil }
        if let source, let failure {
            failures[source] = failure
            emit(.sourceState(source, .failed(failure)))
            emit(.failure(source: source, failure))
        }
        replayWindowGate = nil
        replayReaderTask = nil
        replayProviderTasks.removeAll()
        return .success(settle(result(state: state, segments: state == .cancelled ? [] : nil)))
    }

    private func updateReplayWindow(
        source: MeetingAudioSource, id: MeetingSTTWindowID, start: Double, sentSamples: Int, epoch: UInt64
    ) {
        guard active, activeEpoch == epoch else { return }
        assembler.updateWindowRange(source: source, id: id, range: start...(start + Double(sentSamples) / 16_000))
    }

    private func closeArchive(of take: MeetingTake) async {
        let archive = self.archive
        self.archive = nil
        let summary = await archive?.finish()
        if take.result == nil { applyArchiveSummary(summary) }
    }

    private func applyArchiveSummary(_ summary: MeetingArchiveSummary?) {
        for (source, count) in summary?.frameCounts ?? [:] { archiveFrames[source] = count > 0 }
        for (source, failure) in summary?.errors ?? [:] {
            recordFailure(failure, source: source)
            emit(.sourceState(source, .failed(failure)))
            emit(.failure(source: source, failure))
        }
    }

    private func recordFailure(_ failure: EngineFailure, source: MeetingAudioSource) {
        guard let previous = failures[source] else {
            failures[source] = failure
            return
        }
        guard previous.code != failure.code || previous.message != failure.message else { return }
        let primary = { (value: EngineFailure) in value.module == .stt || value.module == .session }
        var retained = primary(failure) && !primary(previous) ? failure : previous
        let additional = retained.code == previous.code ? failure : previous
        let detail = "\(additional.code): \(additional.message)" + (additional.underlying.map { "; \($0)" } ?? "")
        retained.underlying = [retained.underlying, detail].compactMap { $0 }.joined(separator: "; ")
        failures[source] = retained
    }

    var configuredSources: [MeetingAudioSource] {
        var sources: [MeetingAudioSource] = [.system]
        if modules.microphone != nil, modules.microphoneSTT != nil { sources.append(.microphone) }
        return sources
    }

    private func laneOutcome(_ source: MeetingAudioSource) -> MeetingLaneOutcome {
        guard configuredSources.contains(source) else { return .off }
        guard laneSawSignal.contains(source) else { return .empty }
        return failures[source] == nil ? .captured : .truncated
    }

    private func failConfiguredSourcesWithoutSignal() {
        for source in configuredSources where laneOutcome(source) == .empty && failures[source] == nil {
            let sawFrames = archiveFrames[source] == true
            let failure = failure(
                code: sawFrames ? "meeting-source-silent" : "meeting-source-no-audio-frames",
                message: sawFrames
                    ? "meeting audio source=\(source.rawValue) delivered buffers but every sample was zero"
                        + " — check the device is not muted and no other app holds it exclusively"
                    : "meeting audio source=\(source.rawValue) captured_frames=0, asked_frames=at_least_1")
            failures[source] = failure
            emit(.sourceState(source, .failed(failure)))
            emit(.failure(source: source, failure))
        }
    }

    /// Emits `event`; a `.sourceState` equal to the last one emitted for its lane is dropped, so
    /// the unbounded event stream carries lane transitions rather than one state per packet.
    func emit(_ event: MeetingEvent) {
        if case .sourceState(let source, let state) = event {
            guard lastSourceStates[source] != state else { return }
            lastSourceStates[source] = state
        }
        continuation?.yield(event)
    }

    private func result(state: MeetingState, segments overrideSegments: [MeetingTranscriptSegment]? = nil)
        -> MeetingResult
    {
        let ordered = (overrideSegments ?? segments).sorted { left, right in
            if left.startSeconds != right.startSeconds { return left.startSeconds < right.startSeconds }
            if left.endSeconds != right.endSeconds { return left.endSeconds < right.endSeconds }
            if left.source.rawValue != right.source.rawValue { return left.source.rawValue < right.source.rawValue }
            return left.id.uuidString < right.id.uuidString
        }
        let laneOutcomes: [MeetingAudioSource: MeetingLaneOutcome]
        if replaying {
            // A replay observes no capture, so it has no lane outcome to report.
            laneOutcomes = [:]
        } else {
            laneOutcomes = MeetingAudioSource.allCases.reduce(
                into: [MeetingAudioSource: MeetingLaneOutcome]()
            ) { outcomes, source in
                outcomes[source] = laneOutcome(source)
            }
        }
        return MeetingResult(
            state: state,
            durationSeconds: capturedDuration ?? max(0, clock() - startedAt),
            segments: ordered,
            sourceFailures: failures,
            archiveContainsFrames: archiveFrames,
            laneOutcomes: laneOutcomes,
            labelledWindows: replaying
                ? []
                : labelledWindows.sorted {
                    $0.source.rawValue != $1.source.rawValue
                        ? $0.source.rawValue < $1.source.rawValue : $0.index < $1.index
                },
            labellingComplete: replaying ? [:] : labellingCompleteness(),
            speakers: replaying ? [] : labelledSpeakers)
    }

    func failure(code: String, message: String) -> EngineFailure {
        EngineFailure(module: .session, kind: .recoverable, code: code, message: message)
    }
    private func asFailure(_ error: Error, code: String, message: String) -> EngineFailure {
        (error as? EngineFailure)
            ?? EngineFailure(module: .session, kind: .recoverable, code: code, message: message, underlying: "\(error)")
    }
}
