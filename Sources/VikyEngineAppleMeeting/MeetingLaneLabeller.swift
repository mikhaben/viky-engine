import Foundation
import VikyEngineCore
import os

private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "meeting-labelling")

public enum MeetingLabellerOutput: Sendable, Equatable {
    /// Live mode: one grid window, labelled and decoded.
    case window(MeetingLabelledWindow)
    /// Offline mode: the turns that became final, decoded.
    case segments([MeetingTranscriptSegment])
    /// System lane: a new voice matched a stored profile; `from` is replaced by `to` from now on.
    case remap(from: String, to: String, name: String?)
}

/// Labels one lane: streams its audio through a diarizer, cuts the finalized output into speaker
/// turns and decodes each turn. Live mode emits one ``MeetingLabelledWindow`` per grid window;
/// offline mode emits turns as they become final.
///
/// Calls to ``append(_:)`` and ``finish()`` must not overlap; each lane has one caller. In live
/// mode decoding runs behind `append`, so a slow decoder does not hold up the diarizer; its results
/// come back from a later `append` or from `finish`.
public actor MeetingLaneLabeller {
    public enum Mode: Sendable, Equatable {
        case live(gridSeconds: Double)
        case offline(maxTurnSeconds: Double)
    }

    /// Most windows that may wait for decode on one lane: MeetingSession's
    /// `meeting-stt-window-backlog` receipt (two unsettled windows).
    package static let maximumPendingWindows = 2
    /// WeSpeaker's input window: `EmbeddingExtractor` takes `[3, 160000]`, 10 s at 16 kHz.
    package static let embeddingSamples = 160_000
    /// A voice with less solo speech than 3 s gets no embedding; daisy skips blocks under 3 s
    /// (`daisy-app/Daisy/Transcriber.swift:1128-1207`).
    package static let minimumEmbeddingSamples = 48_000
    private static let sampleRate = 16_000.0
    private static let minimumDecodeSamples = Int((MeetingSpeakerTurns.minimumTurnSeconds * sampleRate).rounded(.up))

    private struct Job {
        let window: (index: Int, start: Double, end: Double)?
        /// `speakerID` holds the diarizer slot; ids are resolved when the job is emitted, so a
        /// remap that lands while the job waits applies to it.
        let turns: [MeetingSpeakerTurn]
        var start: Double { window?.start ?? turns.first?.startSeconds ?? 0 }
    }

    private let source: MeetingAudioSource
    private let mode: Mode
    private let diarizer: any MeetingStreamingDiarizer
    private let embedder: (any MeetingSpeakerEmbedder)?
    private let decoder: MeetingTurnDecoder
    private let knownSpeakers: [MeetingSpeakerProfile]
    private let makeID: @Sendable () -> String

    private var tracker: MeetingActivityTracker
    private var retained: [Float] = []
    private var retainedStart = 0
    private var totalSamples = 0
    private var closedRuns: [MeetingSlotRun] = []
    private var nextWindow = 0
    private var emittedThrough = 0.0
    private var jobs: [Job] = []
    private var worker: Task<Void, Never>?
    private var outputs: [MeetingLabellerOutput] = []
    private var failure: (any Error)?
    private var finished = false

    private var slotIDs: [Int: String] = [:]
    private var solo: [Int: [Float]] = [:]
    private var embedded: Set<Int> = []
    private var claimed: Set<String> = []
    private var profiles: [Int: MeetingSpeakerProfile] = [:]
    private var matchingDisabled = false

    package init(
        source: MeetingAudioSource, mode: Mode, diarizer: any MeetingStreamingDiarizer,
        embedder: (any MeetingSpeakerEmbedder)?, decoder: MeetingTurnDecoder,
        knownSpeakers: [MeetingSpeakerProfile], makeID: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        switch mode {
        case .live(let grid): precondition(grid.isFinite && grid > 0)
        case .offline(let maxTurn): precondition(maxTurn.isFinite && maxTurn > 0)
        }
        self.source = source
        self.mode = mode
        self.diarizer = diarizer
        self.embedder = source == .system ? embedder : nil
        self.decoder = decoder
        self.knownSpeakers = knownSpeakers
        self.makeID = makeID
        self.tracker = MeetingActivityTracker(slotCount: diarizer.slotCount, frameSeconds: diarizer.frameSeconds)
    }

    /// Samples must be contiguous on the meeting timeline starting at sample 0 (the caller
    /// zero-fills gaps, exactly as `MeetingAudioArchive` does). Returns everything that became ready.
    public func append(_ samples: [Float]) async throws -> [MeetingLabellerOutput] {
        try throwIfFailed()
        guard !finished else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "meeting-labeller-finished",
                message: "labeller source=\(source.rawValue) received audio after finish")
        }
        retained.append(contentsOf: samples)
        totalSamples += samples.count
        try await absorb(try await diarizer.append(samples))
        try schedule(final: false)
        startWorker()
        if case .offline = mode { await waitForWorker() }
        try throwIfFailed()
        trimRetained()
        return takeOutputs()
    }

    /// Ends the lane: flushes the diarizer, embeds voices with enough solo speech, and decodes the
    /// rest. In live mode the last window ends at the lane's last sample.
    public func finish() async throws -> [MeetingLabellerOutput] {
        try throwIfFailed()
        guard !finished else { return takeOutputs() }
        finished = true
        try await absorb(try await diarizer.finish())
        closedRuns += tracker.finish()
        for slot in solo.keys.sorted()
        where !embedded.contains(slot) && (solo[slot]?.count ?? 0) >= Self.minimumEmbeddingSamples {
            try await embed(slot)
        }
        try schedule(final: true)
        startWorker()
        await waitForWorker()
        try throwIfFailed()
        return takeOutputs()
    }

    /// System lane: one profile per voice that got an embedding, under its final id, named when
    /// it matched a stored profile. Empty for the microphone lane.
    public func speakers() -> [MeetingSpeakerProfile] {
        profiles.keys.sorted().compactMap { profiles[$0] }
    }

    /// Stops decoding and drops queued work without finishing the lane.
    package func cancel() {
        finished = true
        jobs.removeAll()
        worker?.cancel()
    }

    /// Audio samples currently held for undecoded windows and the diarizer's lag.
    package var retainedSampleCount: Int { retained.count }

    /// Windows cut and not yet emitted, empty ones included.
    package var pendingWindowCount: Int { jobs.count }

    /// The first grid window not yet cut (live mode).
    package var nextWindowIndex: Int { nextWindow }

    // MARK: - Diarizer output

    private func absorb(_ probabilities: [Float]) async throws {
        closedRuns += tracker.consume(probabilities: probabilities)
        for run in closedRuns { ensureID(run.slot) }
        if let open = tracker.openRun { ensureID(open.slot) }
        guard embedder != nil, !matchingDisabled else { return }
        for range in tracker.lastSoloRanges where !embedded.contains(range.slot) {
            let held = solo[range.slot]?.count ?? 0
            let needed = Self.embeddingSamples - held
            guard needed > 0 else { continue }
            let lower = max(sampleIndex(range.startSeconds) - retainedStart, 0)
            let upper = min(sampleIndex(range.endSeconds) - retainedStart, retained.count, lower + needed)
            guard upper > lower else { continue }
            solo[range.slot, default: []].append(contentsOf: retained[lower..<upper])
        }
        for slot in solo.keys.sorted()
        where !embedded.contains(slot) && (solo[slot]?.count ?? 0) >= Self.embeddingSamples {
            try await embed(slot)
        }
    }

    /// A system-lane voice takes a fresh id at its first appearance; the microphone lane is "self".
    private func ensureID(_ slot: Int) {
        guard source == .system else { return }
        if slotIDs[slot] == nil { slotIDs[slot] = makeID() }
    }

    private func embed(_ slot: Int) async throws {
        guard let embedder, !matchingDisabled else { return }
        embedded.insert(slot)
        let samples = solo.removeValue(forKey: slot) ?? []
        let vector: [Float]
        do {
            vector = try await embedder.embedding(for: samples)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            matchingDisabled = true
            solo.removeAll()
            log.error("meeting.labelling embedder=disabled reason=embedding-failed")
            return
        }
        ensureID(slot)
        let current = slotIDs[slot] ?? makeID()
        if let match = MeetingSpeakerMatcher.bestMatch(for: vector, among: knownSpeakers, excluding: claimed) {
            claimed.insert(match.id)
            slotIDs[slot] = match.id
            profiles[slot] = MeetingSpeakerProfile(id: match.id, name: match.name, embedding: vector)
            outputs.append(.remap(from: current, to: match.id, name: match.name))
        } else {
            profiles[slot] = MeetingSpeakerProfile(id: current, embedding: vector)
        }
    }

    // MARK: - Turns

    private func schedule(final: Bool) throws {
        switch mode {
        case .live(let grid): try scheduleWindows(grid: grid, final: final)
        case .offline(let maxTurn): scheduleTurns(maxTurnSeconds: maxTurn, final: final)
        }
    }

    /// Cuts every grid window the finalized output has passed; at `final`, every window up to the
    /// lane's last sample.
    private func scheduleWindows(grid: Double, final: Bool) throws {
        let audioEnd = Double(totalSamples) / Self.sampleRate
        while true {
            let start = Double(nextWindow) * grid
            let edge = Double(nextWindow + 1) * grid
            let end: Double
            if final {
                guard start < audioEnd else { return }
                end = min(edge, audioEnd)
            } else {
                guard edge <= tracker.finalizedThroughSeconds else { return }
                end = edge
            }
            let open = tracker.openRun
            var runs = closedRuns
            if let open { runs.append(open) }
            // A run the grid cuts leaves a piece on each side of the edge, however short; seam repair
            // needs both. The open run counts as crossing an edge it has reached. A final window cut
            // at the audio end has no seam there.
            let seams = (end == edge ? [start, edge] : [start]).filter { cut in
                runs.contains { $0.startSeconds < cut && ($0.endSeconds > cut || ($0 == open && $0.endSeconds >= cut)) }
            }
            let clipped = runs.compactMap { run -> MeetingSpeakerRun? in
                let lower = max(run.startSeconds, start)
                let upper = min(run.endSeconds, end)
                guard upper > lower else { return nil }
                return MeetingSpeakerRun(speakerID: String(run.slot), startSeconds: lower, endSeconds: upper)
            }
            let turns = MeetingSpeakerTurns.turns(from: clipped, maxTurnSeconds: nil, seamEdges: seams)
            // An empty window needs no decode, so only windows with turns count toward the cap; it
            // still queues so that windows are emitted in order.
            let decoding = jobs.filter { !$0.turns.isEmpty }.count
            if !final, !turns.isEmpty, decoding >= Self.maximumPendingWindows {
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "meeting-labeller-backlog",
                    message: "labeller backlog cap=\(Self.maximumPendingWindows) windows, pending=\(decoding + 1)")
            }
            jobs.append(Job(window: (nextWindow, start, end), turns: turns))
            closedRuns.removeAll { $0.endSeconds <= end }
            nextWindow += 1
        }
    }

    /// Emits every turn that later audio can no longer change: all but the last, plus the leading
    /// `maxTurnSeconds` pieces of a last turn that has already run long. While nobody speaks, the
    /// last turn too once the finalized output is more than ``MeetingSpeakerTurns/mergeGapSeconds``
    /// past its end: a later run starts at or after the finalized edge, too far to join or be
    /// absorbed into it. At `final`, everything.
    private func scheduleTurns(maxTurnSeconds: Double, final: Bool) {
        var runs = closedRuns
        if !final, let open = tracker.openRun { runs.append(open) }
        // The diarizer's flush can report a frame or two past the last sample; a turn is clipped to
        // the audio so its slice is as long as the turn says.
        let audioEnd = Double(totalSamples) / Self.sampleRate
        var turns = MeetingSpeakerTurns.turns(
            from: runs.compactMap { run -> MeetingSpeakerRun? in
                let lower = max(run.startSeconds, emittedThrough)
                let upper = min(run.endSeconds, audioEnd)
                guard upper > lower else { return nil }
                return MeetingSpeakerRun(speakerID: String(run.slot), startSeconds: lower, endSeconds: upper)
            },
            maxTurnSeconds: nil)
        var ready: [MeetingSpeakerTurn]
        let settledEdge =
            tracker.openRun == nil
            ? tracker.finalizedThroughSeconds - MeetingSpeakerTurns.mergeGapSeconds : nil
        if final {
            ready = turns
            emittedThrough = turns.last?.endSeconds ?? emittedThrough
        } else if let settledEdge, turns.allSatisfy({ $0.endSeconds < settledEdge }) {
            ready = turns
            emittedThrough = turns.last?.endSeconds ?? emittedThrough
            // Runs no turn took (a blip too far from any neighbour) that no later run can reach.
            closedRuns.removeAll { $0.endSeconds < settledEdge }
        } else {
            guard let last = turns.popLast() else { return }
            ready = turns
            var heldStart = last.startSeconds
            while last.endSeconds - heldStart > maxTurnSeconds + MeetingSpeakerTurns.minimumTurnSeconds {
                ready.append(
                    MeetingSpeakerTurn(
                        speakerID: last.speakerID, startSeconds: heldStart, endSeconds: heldStart + maxTurnSeconds))
                heldStart += maxTurnSeconds
            }
            emittedThrough = heldStart
        }
        closedRuns.removeAll { $0.endSeconds <= emittedThrough }
        let pieces = ready.flatMap { turn in
            MeetingSpeakerTurns.turns(
                from: [
                    MeetingSpeakerRun(
                        speakerID: turn.speakerID, startSeconds: turn.startSeconds, endSeconds: turn.endSeconds)
                ],
                maxTurnSeconds: maxTurnSeconds)
        }
        guard !pieces.isEmpty else { return }
        jobs.append(Job(window: nil, turns: pieces))
    }

    // MARK: - Decoding

    private func startWorker() {
        guard worker == nil, !jobs.isEmpty, failure == nil else { return }
        worker = Task { await self.runJobs() }
    }

    private func waitForWorker() async {
        while let current = worker { await current.value }
    }

    private func runJobs() async {
        while failure == nil, let job = jobs.first {
            do {
                var decoded: [(turn: MeetingSpeakerTurn, text: String)] = []
                for turn in job.turns {
                    var audio = samples(from: turn.startSeconds, to: turn.endSeconds)
                    // A live seam piece may be shorter than the decoder accepts; silence pads it.
                    if audio.count < Self.minimumDecodeSamples {
                        audio += [Float](repeating: 0, count: Self.minimumDecodeSamples - audio.count)
                    }
                    let text = try await decoder.decode(audio)
                    decoded.append((turn, text))
                }
                guard !jobs.isEmpty else { break }
                jobs.removeFirst()
                let segments = decoded.compactMap { turn, text in
                    MeetingTranscriptSegment(
                        source: source, startSeconds: turn.startSeconds, endSeconds: turn.endSeconds,
                        text: text, speakerID: speakerID(forSlot: turn.speakerID))
                }
                if let window = job.window {
                    outputs.append(
                        .window(
                            MeetingLabelledWindow(
                                source: source, index: window.index, startSeconds: window.start,
                                endSeconds: window.end, segments: segments)))
                } else {
                    outputs.append(.segments(segments))
                }
                trimRetained()
            } catch {
                failure = error
            }
        }
        worker = nil
    }

    private func speakerID(forSlot slot: String) -> String {
        guard source == .system, let slot = Int(slot) else { return MeetingSpeakerProfile.selfID }
        ensureID(slot)
        return slotIDs[slot] ?? MeetingSpeakerProfile.selfID
    }

    private func samples(from start: Double, to end: Double) -> [Float] {
        let lower = min(max(sampleIndex(start) - retainedStart, 0), retained.count)
        let upper = min(max(sampleIndex(end) - retainedStart, lower), retained.count)
        return Array(retained[lower..<upper])
    }

    /// Drops audio no future turn or embedding can reach: everything before the earliest queued
    /// job and, in live mode, the first uncut window; in offline mode, the earliest held run (or
    /// the finalized edge when nobody is speaking).
    private func trimRetained() {
        var keepFrom: Double
        switch mode {
        case .live(let grid):
            keepFrom = Double(nextWindow) * grid
        case .offline:
            keepFrom = min(
                closedRuns.first.map { max($0.startSeconds, emittedThrough) } ?? .infinity,
                tracker.openRun.map { max($0.startSeconds, emittedThrough) } ?? .infinity,
                tracker.finalizedThroughSeconds)
        }
        if let first = jobs.first { keepFrom = min(keepFrom, first.start) }
        let drop = min(sampleIndex(keepFrom) - retainedStart, retained.count)
        guard drop > 0 else { return }
        retained.removeFirst(drop)
        retainedStart += drop
    }

    private func takeOutputs() -> [MeetingLabellerOutput] {
        defer { outputs.removeAll() }
        return outputs
    }

    private func throwIfFailed() throws {
        if let failure { throw failure }
    }

    private func sampleIndex(_ seconds: Double) -> Int {
        Int((seconds * Self.sampleRate).rounded())
    }
}

extension MeetingTranscriptSegment {
    /// The same segment with speaker `from` renamed to `to`; any other speaker is unchanged.
    package func replacingSpeaker(_ from: String, with to: String) -> MeetingTranscriptSegment {
        guard speakerID == from,
            let renamed = MeetingTranscriptSegment(
                id: id, source: source, startSeconds: startSeconds, endSeconds: endSeconds,
                text: text, speakerID: to)
        else { return self }
        return renamed
    }
}

extension MeetingLabelledWindow {
    package func replacingSpeaker(_ from: String, with to: String) -> MeetingLabelledWindow {
        MeetingLabelledWindow(
            source: source, index: index, startSeconds: startSeconds, endSeconds: endSeconds,
            segments: segments.map { $0.replacingSpeaker(from, with: to) })
    }
}
