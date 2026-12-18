import Foundation
import VikyEngineCore

extension MeetingSession {
    // MARK: - Live labelling

    func resetLabelling() {
        labellingGeneration &+= 1
        labellerFeeds.removeAll()
        labellerSetup = nil
        labellers.removeAll()
        labellingTasks.removeAll()
        labellingSources.removeAll()
        labellingStopped.removeAll()
        labellingFinishedSeconds.removeAll()
        labelledWindows.removeAll()
        labelledSpeakers.removeAll()
    }

    /// Builds one labeller per configured lane on one shared backend and decoder, loading the
    /// models off the start path: capture begins at once and each lane's feed holds its audio
    /// until its labeller is ready. A load failure stops labelling on every lane; the meeting
    /// records raw text.
    func startLabelling(_ request: MeetingStartRequest) {
        guard let labelling = modules.labelling else { return }
        let generation = labellingGeneration
        let sources = configuredSources
        let loader = labellingBackend
        let knownSpeakers = request.knownSpeakers
        let setup = Task { () async throws -> [MeetingAudioSource: MeetingLaneLabeller] in
            let backend = try await loader(labelling.diarizerRootDirectory, labelling.embedderModelsDirectory)
            let decoder = MeetingTurnDecoder(makeDecoder: labelling.makeDecoder, vocabulary: labelling.vocabulary)
            var labellers: [MeetingAudioSource: MeetingLaneLabeller] = [:]
            for source in sources {
                let embedder = source == .system ? try? await backend.makeEmbedder?() : nil
                labellers[source] = MeetingLaneLabeller(
                    source: source, mode: .live(gridSeconds: Self.labelGridSeconds),
                    diarizer: try await backend.makeDiarizer(), embedder: embedder, decoder: decoder,
                    knownSpeakers: source == .system ? knownSpeakers : [])
            }
            return labellers
        }
        labellerSetup = setup
        labellingSources = sources
        for source in sources {
            let feed = MeetingCaptureMailbox(capacitySamples: Self.labellerFeedCapacitySamples)
            labellerFeeds[source] = feed
            labellingTasks[source] = Task { [weak self] in
                await self?.runLabelling(source: source, feed: feed, setup: setup, generation: generation)
            }
        }
    }

    func feedLabeller(_ chunk: AudioChunk, packet: MeetingCapturePacket, source: MeetingAudioSource) {
        guard let feed = labellerFeeds[source], !labellingStopped.contains(source) else { return }
        let fed = feed.offer(
            MeetingCapturePacket(
                chunk: chunk, captureStartSeconds: packet.captureStartSeconds,
                captureEndSeconds: packet.captureEndSeconds))
        if !fed, let overflow = feed.lastFailure {
            stopLabelling(source, error: overflow, generation: labellingGeneration)
        }
    }

    /// One lane's drain: zero-fills timeline gaps exactly as `MeetingAudioArchive` does, so the
    /// labeller's sample 0 is meeting sample 0, and forwards what the labeller emits.
    func runLabelling(
        source: MeetingAudioSource, feed: MeetingCaptureMailbox,
        setup: Task<[MeetingAudioSource: MeetingLaneLabeller], Error>, generation: UInt64
    ) async {
        let labeller: MeetingLaneLabeller
        do {
            guard let ready = try await setup.value[source] else { return }
            labeller = ready
        } catch {
            stopLabelling(source, error: error, generation: generation)
            return
        }
        guard generation == labellingGeneration, !labellingStopped.contains(source) else {
            await labeller.cancel()
            return
        }
        labellers[source] = labeller
        var cursor: Int64 = 0
        do {
            while let packet = try await feed.next() {
                let start = packet.chunk.startSample
                while cursor < start {
                    let count = Int(min(start - cursor, Int64(Self.labellerFeedCapacitySamples)))
                    forward(
                        try await labeller.append([Float](repeating: 0, count: count)), source: source,
                        generation: generation)
                    cursor += Int64(count)
                }
                forward(try await labeller.append(packet.chunk.samples), source: source, generation: generation)
                cursor = start + Int64(packet.chunk.samples.count)
            }
            forward(try await labeller.finish(), source: source, generation: generation)
            let speakers = source == .system ? await labeller.speakers() : []
            guard generation == labellingGeneration else { return }
            if source == .system { labelledSpeakers = speakers }
            labellingFinishedSeconds[source] = Double(cursor) / 16_000
        } catch {
            await labeller.cancel()
            stopLabelling(source, error: error, generation: generation)
        }
    }

    func forward(_ outputs: [MeetingLabellerOutput], source: MeetingAudioSource, generation: UInt64) {
        guard generation == labellingGeneration, !labellingStopped.contains(source) else { return }
        for output in outputs {
            switch output {
            case .window(let window):
                labelledWindows.append(window)
                emit(.windowLabelled(window))
            case .remap(let from, let to, let name):
                labelledWindows = labelledWindows.map { $0.replacingSpeaker(from, with: to) }
                emit(.speakerRemapped(from: from, to: to, name: name))
            case .segments:
                break
            }
        }
    }

    /// Ends live labelling for one lane. Non-fatal: the lane keeps its raw text and the meeting's
    /// state is unaffected.
    func stopLabelling(_ source: MeetingAudioSource, error: any Error, generation: UInt64) {
        guard generation == labellingGeneration, !labellingStopped.contains(source) else { return }
        let failure =
            (error as? EngineFailure)
            ?? EngineFailure(
                module: .stt, kind: .recoverable, code: "meeting-labelling-failed",
                message: "meeting labelling failed for \(source.rawValue) lane", underlying: "\(error)")
        labellingStopped.insert(source)
        labellerFeeds[source]?.finish(error: failure)
        emit(.labellingStopped(source: source, failure))
    }

    /// Waits for every lane's drain and `finish()`, bounded by the finalization deadline when the
    /// provider has one; a lane still running at the deadline stops.
    func settleLabelling() async {
        let generation = labellingGeneration
        let running = Array(labellingTasks.values)
        guard !running.isEmpty else { return }
        guard let deadline = finalizationDeadline else {
            for task in running { await task.value }
            return
        }
        let gate = MeetingSettlementGate()
        let deadlineTask = Task {
            try? await Task.sleep(for: deadline)
            await gate.resolve(settled: false)
        }
        Task {
            for task in running { await task.value }
            await gate.resolve(settled: true)
        }
        let settled = await gate.wait()
        deadlineTask.cancel()
        guard !settled, generation == labellingGeneration else { return }
        let allowed = String(describing: deadline)
        for source in labellingSources where labellingFinishedSeconds[source] == nil {
            stopLabelling(
                source,
                error: failure(
                    code: "meeting-labelling-finalization-deadline",
                    message: "meeting labelling finalization exceeded allowed=\(allowed), asked=finalization"),
                generation: labellingGeneration)
        }
        await tearDownLabelling()
    }

    /// Stops every labeller without finishing it. What was already emitted stays for the result.
    func tearDownLabelling() async {
        labellingGeneration &+= 1
        for feed in labellerFeeds.values { feed.finish() }
        labellerSetup?.cancel()
        for task in labellingTasks.values { task.cancel() }
        let running = Array(labellers.values)
        labellerFeeds.removeAll()
        labellerSetup = nil
        labellers.removeAll()
        labellingTasks.removeAll()
        for labeller in running { await labeller.cancel() }
    }

    func labellingCompleteness() -> [MeetingAudioSource: Bool] {
        var complete: [MeetingAudioSource: Bool] = [:]
        for source in labellingSources {
            guard !labellingStopped.contains(source), let end = labellingFinishedSeconds[source] else {
                complete[source] = false
                continue
            }
            let windows = labelledWindows.filter { $0.source == source }.sorted { $0.index < $1.index }
            let contiguous = windows.enumerated().allSatisfy { $0.offset == $0.element.index }
            complete[source] = contiguous && (windows.last?.endSeconds ?? 0) >= end
        }
        return complete
    }

}
