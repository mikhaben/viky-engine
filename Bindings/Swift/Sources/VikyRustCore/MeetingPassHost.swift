import Foundation
import VikyEngineCore
import os

private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "meeting-labelling")

package struct MeetingPassHost: Sendable {
    private struct LaneFailure: Error {
        let source: MeetingAudioSource
        let failure: EngineFailure
    }

    private static let enhancementFailed = "meeting-enhancement-failed"

    private let archives: any RustMeetingArchives
    private let blockSeconds: Double
    private let maxTurnSeconds: Double

    package init(archives: any RustMeetingArchives, blockSeconds: Double, maxTurnSeconds: Double) {
        self.archives = archives
        self.blockSeconds = blockSeconds
        self.maxTurnSeconds = maxTurnSeconds
    }

    package func label(
        _ urls: [MeetingAudioSource: URL], knownSpeakers: [MeetingSpeakerProfile],
        labelling: any RustMeetingLabelling, progress: @Sendable (MeetingEnhancementStage, Double) -> Void
    ) async throws -> MeetingEnhancementResult {
        let (readers, laneSamples) = try await openLanes(urls)
        guard !readers.isEmpty else { return MeetingEnhancementResult(segments: []) }
        let labeller: any RustMeetingLabeller
        do {
            labeller = try await labelling.load()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.enhancementFailure(for: nil, error: error)
        }

        var diarizer: (any RustMeetingDiarizer)?
        var nativeError: (any Error)?
        do {
            let bridge = try MeetingPassBridge(
                labelling: laneSamples, knownSpeakers: knownSpeakers, blockSeconds: blockSeconds,
                maxTurnSeconds: maxTurnSeconds)
            let result = try await run(bridge) {
                progress(.diarizing, $0)
            } perform: { request in
                try Task.checkCancellation()
                nativeError = nil
                do {
                    if case .openDiarizer(let source) = request {
                        let opened = try await labeller.makeDiarizer(for: source)
                        diarizer = opened
                        return .diarizerOpened(source, .success(MeetingDiarizerShape(opened)))
                    }
                    return try await Self.perform(request, readers: readers, diarizer: diarizer) {
                        try await labeller.decodeTurn($0)
                    }
                } catch  where error is CancellationError || Task.isCancelled {
                    throw CancellationError()
                } catch {
                    nativeError = error
                    return request.failed(with: error)
                }
            }
            progress(.transcribing, 1)
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let lane as LaneFailure {
            let reason: any Error = nativeError ?? lane.failure
            if let failure = reason as? EngineFailure, failure.code == Self.enhancementFailed { throw failure }
            throw Self.enhancementFailure(for: lane.source, error: reason)
        } catch {
            throw Self.enhancementFailure(for: nil, error: error)
        }
    }

    package func repairSeams(
        _ segments: [MeetingTranscriptSegment], archives urls: [MeetingAudioSource: URL], gridSeconds: Double,
        decodeTurn: @Sendable ([Float]) async throws -> String
    ) async -> [MeetingTranscriptSegment] {
        var readers: [MeetingAudioSource: any RustMeetingArchiveReader] = [:]
        for (source, url) in urls { readers[source] = try? archives.openReader(at: url) }
        var repaired = segments.filter { !$0.isWellFormed }
        if !repaired.isEmpty {
            log.error("meeting.enhancement segments=kept reason=malformed count=\(repaired.count)")
        }
        do {
            for source in MeetingAudioSource.allCases {
                let lane = segments.filter { $0.source == source }.sorted { $0.precedes($1) }
                for stretch in lane.split(whereSeparator: { !$0.isWellFormed }) {
                    repaired += try await repairStretch(
                        Array(stretch), readers: readers, gridSeconds: gridSeconds, decodeTurn: decodeTurn)
                }
            }
        } catch {
            log.error("meeting.enhancement seams=kept reason=repair-failed")
            return segments
        }
        return repaired.sorted { $0.precedes($1) }
    }

    private func repairStretch(
        _ segments: [MeetingTranscriptSegment], readers: [MeetingAudioSource: any RustMeetingArchiveReader],
        gridSeconds: Double, decodeTurn: @Sendable ([Float]) async throws -> String
    ) async throws -> [MeetingTranscriptSegment] {
        let bridge = try MeetingPassBridge(
            repairing: segments, archived: Set(readers.keys), gridSeconds: gridSeconds,
            maxTurnSeconds: maxTurnSeconds)
        return try await run(bridge) { _ in
        } perform: { request in
            do {
                let completion = try await Self.perform(
                    request, readers: readers, diarizer: nil, decodeTurn: decodeTurn)
                if case .readArchive(_, _, let requested) = request,
                    case .archiveRead(_, _, .success(let samples)) = completion, samples.count != requested
                {
                    Self.logShortRead(samples.count, requested: requested)
                }
                return completion
            } catch {
                log.error("meeting.enhancement seam=kept reason=decode-failed")
                return request.failed(with: error)
            }
        }.segments
    }

    private func openLanes(
        _ urls: [MeetingAudioSource: URL]
    ) async throws -> ([MeetingAudioSource: any RustMeetingArchiveReader], [MeetingAudioSource: Int64]) {
        var readers: [MeetingAudioSource: any RustMeetingArchiveReader] = [:]
        var laneSamples: [MeetingAudioSource: Int64] = [:]
        for source in [MeetingAudioSource.system, .microphone] {
            guard let url = urls[source] else { continue }
            do {
                let reader = try archives.openReader(at: url)
                let total = await reader.totalSamples
                guard total > 0 else { continue }
                readers[source] = reader
                laneSamples[source] = total
            } catch {
                throw Self.enhancementFailure(for: source, error: error)
            }
        }
        return (readers, laneSamples)
    }

    private func run(
        _ bridge: MeetingPassBridge, progress: (Double) -> Void,
        perform: (MeetingRequest) async throws -> MeetingCompletion
    ) async throws -> MeetingEnhancementResult {
        var effects = bridge.opening
        while true {
            var completion: MeetingCompletion?
            for effect in effects {
                switch effect {
                case .progress(let fraction): progress(fraction)
                case .request(let request): completion = try await perform(request)
                case .failed(let source, let failure): throw LaneFailure(source: source, failure: failure)
                case .finished(let result): return result
                }
            }
            guard let completion else {
                preconditionFailure("the Rust bridge paused a meeting pass without asking for anything")
            }
            effects = try bridge.step(completion)
        }
    }

    private static func perform(
        _ request: MeetingRequest, readers: [MeetingAudioSource: any RustMeetingArchiveReader],
        diarizer: (any RustMeetingDiarizer)?, decodeTurn: ([Float]) async throws -> String
    ) async throws -> MeetingCompletion {
        if case .readArchive(let source, let startSample, let count) = request {
            guard let reader = readers[source] else {
                preconditionFailure("the Rust bridge read an archive the meeting pass was not given")
            }
            return .archiveRead(
                source, startSample: startSample,
                .success(try await reader.samples(from: startSample, count: count)))
        }
        if case .decodeTurn(let source, let operation, let samples) = request {
            return .labelled(source, operation: operation, .success(.text(try await decodeTurn(samples))))
        }
        guard let diarizer else {
            preconditionFailure("the Rust bridge labelled a lane whose diarizer never opened")
        }
        switch request {
        case .diarize(let source, let operation, let samples):
            return .labelled(
                source, operation: operation, .success(.probabilities(try await diarizer.append(samples))))
        case .finishDiarizer(let source, let operation):
            return .labelled(source, operation: operation, .success(.probabilities(try await diarizer.finish())))
        case .embed(let source, let operation, let samples):
            return .labelled(
                source, operation: operation, .success(.embedding(try await diarizer.embedding(for: samples))))
        default: request.isNotPassWork()
        }
    }

    private static func logShortRead(_ read: Int, requested: Int) {
        log.error("meeting.enhancement seam=kept reason=archive-short requested=\(requested) read=\(read)")
    }

    private static func enhancementFailure(for source: MeetingAudioSource?, error: any Error) -> EngineFailure {
        EngineFailure(
            module: .stt, kind: .recoverable, code: enhancementFailed,
            message: source.map {
                "meeting enhancement failed for \($0.rawValue) lane: \(error.localizedDescription)"
            } ?? "meeting enhancement failed: \(error.localizedDescription)",
            underlying: "\(error)")
    }
}

extension MeetingTranscriptSegment {
    fileprivate var isWellFormed: Bool {
        self
            == MeetingTranscriptSegment(
                id: id, source: source, startSeconds: startSeconds, endSeconds: endSeconds, text: text,
                speakerID: speakerID)
    }

    fileprivate func precedes(_ other: MeetingTranscriptSegment) -> Bool {
        if startSeconds != other.startSeconds { return startSeconds < other.startSeconds }
        if endSeconds != other.endSeconds { return endSeconds < other.endSeconds }
        if source != other.source { return source.rawValue < other.source.rawValue }
        return id.uuidString < other.id.uuidString
    }
}

extension MeetingRequest {
    fileprivate func failed(with error: any Error) -> MeetingCompletion {
        switch self {
        case .openDiarizer(let source):
            return .diarizerOpened(source, .failure(MeetingHostFailure.labelling(source).wrapping(error)))
        case .readArchive(let source, let startSample, _):
            return .archiveRead(
                source, startSample: startSample, .failure(MeetingHostFailure.labelling(source).wrapping(error)))
        case .diarize(let source, let operation, _), .finishDiarizer(let source, let operation),
            .embed(let source, let operation, _), .decodeTurn(let source, let operation, _):
            return .labelled(
                source, operation: operation, .failure(MeetingHostFailure.labelling(source).wrapping(error)))
        default: isNotPassWork()
        }
    }

    fileprivate func isNotPassWork() -> Never {
        preconditionFailure("the Rust bridge asked a meeting pass for live meeting work")
    }
}

extension MeetingDiarizerShape {
    fileprivate init(_ diarizer: any RustMeetingDiarizer) {
        self.init(
            slotCount: diarizer.slotCount, frameSeconds: diarizer.frameSeconds, embedsVoices: diarizer.embedsVoices)
    }
}
