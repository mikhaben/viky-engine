import Foundation
import VikyEngineCore
import os

private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "meeting-labelling")

/// Runs the bounded post-meeting passes: labelling a meeting that was not labelled live by
/// replaying its archives through offline-mode lane labellers, and repairing turns the live grid
/// cut at its edges.
public actor MeetingEnhancer {
    public typealias DecoderFactory = @Sendable () throws -> any STTEngine

    /// The archive and every model here use 16,000 samples per second.
    private static let sampleRate = 16_000

    private let makeDecoder: DecoderFactory
    private let blockSeconds: Double
    private let maxTurnSeconds: Double
    private let loadBackend: MeetingLabellingBackend.Loader

    /// `blockSeconds` defaults to 300: 300 s × 16,000 samples/s × 4 bytes/sample = 19.2 MB,
    /// while a two-hour lane read whole is 460.8 MB. The bounded block avoids that whole-file read.
    public init(
        makeDecoder: @escaping DecoderFactory,
        blockSeconds: Double = 300,
        maxTurnSeconds: Double
    ) {
        self.init(
            makeDecoder: makeDecoder, blockSeconds: blockSeconds, maxTurnSeconds: maxTurnSeconds,
            backend: MeetingLabellingBackend.production)
    }

    /// Package-internal constructor that replaces the model-backed diarizer and embedder.
    package init(
        makeDecoder: @escaping DecoderFactory,
        blockSeconds: Double = 300,
        maxTurnSeconds: Double,
        backend: @escaping MeetingLabellingBackend.Loader
    ) {
        precondition(blockSeconds.isFinite && blockSeconds > 0)
        precondition(maxTurnSeconds.isFinite && maxTurnSeconds > 0)
        self.makeDecoder = makeDecoder
        self.blockSeconds = blockSeconds
        self.maxTurnSeconds = maxTurnSeconds
        self.loadBackend = backend
    }

    /// Labels every archived lane from its archive: one offline labeller per lane, fed in bounded
    /// blocks, so speaker ids stay stable across block edges. Microphone turns are "self".
    public func run(
        _ request: MeetingEnhancementRequest,
        progress: @escaping @Sendable (MeetingEnhancementStage, Double) -> Void
    ) async throws -> MeetingEnhancementResult {
        let inputs = try await makeInputs(from: request.archives)
        guard !inputs.isEmpty else { return MeetingEnhancementResult(segments: []) }

        let backend: MeetingLabellingBackend
        do {
            backend = try await loadBackend(request.diarizerRootDirectory, request.embedderModelsDirectory)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw enhancementFailure(for: nil, error: error)
        }

        let decoder = MeetingTurnDecoder(makeDecoder: makeDecoder, vocabulary: request.vocabulary)
        let totalSamples = inputs.reduce(Int64(0)) { $0 + $1.totalSamples }
        var samplesRead: Int64 = 0
        var segments: [MeetingTranscriptSegment] = []
        var speakers: [MeetingSpeakerProfile] = []
        for input in inputs {
            try Task.checkCancellation()
            do {
                let lane = try await label(
                    input, backend: backend, decoder: decoder, knownSpeakers: request.knownSpeakers
                ) { laneSamples in
                    progress(
                        .diarizing,
                        totalSamples == 0 ? 1 : Double(samplesRead + laneSamples) / Double(totalSamples))
                }
                segments += lane.segments
                if input.source == .system { speakers = lane.speakers }
            } catch  where error is CancellationError || Task.isCancelled {
                throw CancellationError()
            } catch let failure as EngineFailure where failure.code == "meeting-enhancement-failed" {
                throw failure
            } catch {
                throw enhancementFailure(for: input.source, error: error)
            }
            samplesRead += input.totalSamples
        }
        progress(.transcribing, 1)
        return MeetingEnhancementResult(segments: segments.sorted(by: Self.segmentOrder), speakers: speakers)
    }

    private struct LaneInput: Sendable {
        let source: MeetingAudioSource
        let reader: MeetingAudioFileReader
        let totalSamples: Int64
    }

    private enum ReaderError: Error, LocalizedError {
        case emptyBlock(startSample: Int64, count: Int64)

        var errorDescription: String? {
            switch self {
            case .emptyBlock(let startSample, let count):
                return "archive range was empty start_sample=\(startSample), asked_samples=\(count)"
            }
        }
    }

    private func makeInputs(
        from archives: [MeetingAudioSource: URL]
    ) async throws -> [LaneInput] {
        var inputs: [LaneInput] = []
        for source in [MeetingAudioSource.system, .microphone] {
            guard let url = archives[source] else { continue }
            do {
                let reader = try MeetingAudioFileReader(url: url)
                let total = await reader.totalSamples
                guard total > 0 else { continue }
                inputs.append(LaneInput(source: source, reader: reader, totalSamples: total))
            } catch {
                throw enhancementFailure(for: source, error: error)
            }
        }
        return inputs
    }

    private func label(
        _ input: LaneInput, backend: MeetingLabellingBackend, decoder: MeetingTurnDecoder,
        knownSpeakers: [MeetingSpeakerProfile], progress: (Int64) -> Void
    ) async throws -> (segments: [MeetingTranscriptSegment], speakers: [MeetingSpeakerProfile]) {
        let embedder = input.source == .system ? try? await backend.makeEmbedder?() : nil
        let labeller = MeetingLaneLabeller(
            source: input.source, mode: .offline(maxTurnSeconds: maxTurnSeconds),
            diarizer: try await backend.makeDiarizer(), embedder: embedder, decoder: decoder,
            knownSpeakers: input.source == .system ? knownSpeakers : [])

        var segments: [MeetingTranscriptSegment] = []
        func collect(_ outputs: [MeetingLabellerOutput]) {
            for output in outputs {
                switch output {
                case .segments(let batch): segments += batch
                case .remap(let from, let to, _): segments = segments.map { $0.replacingSpeaker(from, with: to) }
                case .window: break
                }
            }
        }

        let blockSamples = Int((blockSeconds * Double(Self.sampleRate)).rounded())
        // The labeller decodes on its own task, which this task's cancellation does not reach.
        return try await withTaskCancellationHandler {
            var cursor: Int64 = 0
            while cursor < input.totalSamples {
                try Task.checkCancellation()
                let count = min(Int64(blockSamples), input.totalSamples - cursor)
                let block = try await input.reader.samples(from: cursor, count: Int(count))
                guard !block.isEmpty else { throw ReaderError.emptyBlock(startSample: cursor, count: count) }
                collect(try await labeller.append(block))
                cursor += Int64(block.count)
                progress(min(cursor, input.totalSamples))
            }
            collect(try await labeller.finish())
            return (segments, await labeller.speakers())
        } onCancel: {
            Task { await labeller.cancel() }
        }
    }

    private static func segmentOrder(
        _ left: MeetingTranscriptSegment, _ right: MeetingTranscriptSegment
    ) -> Bool {
        if left.startSeconds != right.startSeconds { return left.startSeconds < right.startSeconds }
        if left.endSeconds != right.endSeconds { return left.endSeconds < right.endSeconds }
        if left.source.rawValue != right.source.rawValue { return left.source.rawValue < right.source.rawValue }
        return left.id.uuidString < right.id.uuidString
    }

    private func enhancementFailure(for source: MeetingAudioSource?, error: any Error) -> EngineFailure {
        EngineFailure(
            module: .stt,
            kind: .recoverable,
            code: "meeting-enhancement-failed",
            message: source.map {
                "meeting enhancement failed for \($0.rawValue) lane: \(error.localizedDescription)"
            } ?? "meeting enhancement failed: \(error.localizedDescription)",
            underlying: "\(error)")
    }
}

extension MeetingEnhancer {
    /// A seam is two segments meeting within one 10 ms output frame plus rounding.
    static let seamToleranceSeconds = 0.011

    /// Re-decodes each pair of same-source, same-speaker segments that touch at a grid edge
    /// (a.end and b.start within 0.011 s of each other and of a multiple of gridSeconds — one 10 ms
    /// frame plus rounding) as one span read from that lane's archive, replacing both with one
    /// segment that keeps a's id. Chains (a|b|c across two edges) collapse into one, in spans of at
    /// most `maxTurnSeconds`. A failed decode keeps the original pieces (logged, non-fatal).
    /// `vocabulary` is applied to the re-decoded text as the live decode applied it.
    public func repairSeams(
        _ segments: [MeetingTranscriptSegment], archives: [MeetingAudioSource: URL], gridSeconds: Double,
        vocabulary: [String] = []
    ) async -> [MeetingTranscriptSegment] {
        let decoder = MeetingTurnDecoder(makeDecoder: makeDecoder, vocabulary: vocabulary)
        var repaired: [MeetingTranscriptSegment] = []
        for source in MeetingAudioSource.allCases {
            let ordered = segments.filter { $0.source == source }.sorted(by: Self.segmentOrder)
            guard !ordered.isEmpty else { continue }
            guard let url = archives[source], let reader = try? MeetingAudioFileReader(url: url) else {
                repaired += ordered
                continue
            }
            var index = 0
            while index < ordered.count {
                var chain = [ordered[index]]
                while index + chain.count < ordered.count,
                    let last = chain.last,
                    Self.touchesAtSeam(last, ordered[index + chain.count], gridSeconds: gridSeconds)
                {
                    chain.append(ordered[index + chain.count])
                }
                index += chain.count
                for span in spans(of: chain) {
                    repaired += await redecode(span, reader: reader, decoder: decoder)
                }
            }
        }
        return repaired.sorted(by: Self.segmentOrder)
    }

    private static func touchesAtSeam(
        _ left: MeetingTranscriptSegment, _ right: MeetingTranscriptSegment, gridSeconds: Double
    ) -> Bool {
        guard let speaker = left.speakerID, speaker == right.speakerID, gridSeconds > 0 else { return false }
        let edge = (left.endSeconds / gridSeconds).rounded() * gridSeconds
        return edge > 0
            && abs(right.startSeconds - left.endSeconds) <= seamToleranceSeconds
            && abs(left.endSeconds - edge) <= seamToleranceSeconds
            && abs(right.startSeconds - edge) <= seamToleranceSeconds
    }

    /// Consecutive groups of the chain, each spanning at most `maxTurnSeconds`.
    private func spans(of chain: [MeetingTranscriptSegment]) -> [[MeetingTranscriptSegment]] {
        var spans: [[MeetingTranscriptSegment]] = []
        for segment in chain {
            if let first = spans.last?.first, segment.endSeconds - first.startSeconds <= maxTurnSeconds {
                spans[spans.count - 1].append(segment)
            } else {
                spans.append([segment])
            }
        }
        return spans
    }

    private func redecode(
        _ span: [MeetingTranscriptSegment], reader: MeetingAudioFileReader, decoder: MeetingTurnDecoder
    ) async -> [MeetingTranscriptSegment] {
        guard span.count > 1, let first = span.first, let last = span.last else { return span }
        let startSample = Int64((first.startSeconds * Double(Self.sampleRate)).rounded())
        let endSample = Int64((last.endSeconds * Double(Self.sampleRate)).rounded())
        let requested = Int(endSample - startSample)
        do {
            let samples = try await reader.samples(from: startSample, count: requested)
            guard samples.count == requested else {
                log.error(
                    "meeting.enhancement seam=kept reason=archive-short requested=\(requested) read=\(samples.count)")
                return span
            }
            let text = try await decoder.decode(samples)
            guard
                let merged = MeetingTranscriptSegment(
                    id: first.id, source: first.source, startSeconds: first.startSeconds,
                    endSeconds: last.endSeconds, text: text, speakerID: first.speakerID)
            else { return span }
            return [merged]
        } catch {
            log.error("meeting.enhancement seam=kept reason=decode-failed")
            return span
        }
    }
}
