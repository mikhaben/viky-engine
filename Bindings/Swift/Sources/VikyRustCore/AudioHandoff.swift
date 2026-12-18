import Synchronization
import VikyEngineCore

private struct CaptureTimeline {
    private struct Origin {
        let sample: Int64
        let nanoseconds: UInt64

        func offset(of captured: CapturedChunk) -> UInt64? {
            let (distance, isTooFar) = captured.chunk.startSample.subtractingReportingOverflow(sample)
            guard !isTooFar, let samples = UInt64(exactly: distance),
                let capturedAt = captured.capturedAtNanoseconds,
                let expected = CapturedChunk.captureTime(of: samples, after: nanoseconds)
            else { return nil }
            return max(expected, capturedAt) - min(expected, capturedAt)
        }
    }

    private(set) var timing = CaptureTiming()
    private var origin: Origin?
    private var nextSample: Int64?

    mutating func append(_ captured: CapturedChunk) {
        let chunk = captured.chunk
        defer { nextSample = chunk.startSample + Int64(chunk.samples.count) }
        guard let nextSample else {
            timing.firstSampleNanoseconds = captured.capturedAtNanoseconds
            origin = captured.capturedAtNanoseconds.map { Origin(sample: chunk.startSample, nanoseconds: $0) }
            timing.maximumObservedOffsetNanoseconds = captured.endNanoseconds == nil ? nil : 0
            return
        }
        guard let observed = timing.maximumObservedOffsetNanoseconds, chunk.startSample == nextSample,
            captured.endNanoseconds != nil, let offset = origin?.offset(of: captured)
        else {
            timing.maximumObservedOffsetNanoseconds = nil
            return
        }
        timing.maximumObservedOffsetNanoseconds = max(observed, offset)
    }
}

final class AudioHandoff: Sendable {
    private struct Entry {
        let chunk: AudioChunk
        let reservation: AudioReservation
    }

    private struct State {
        var arriving: [Entry] = []
        var leaving: [Entry] = []
        var timeline = CaptureTimeline()
        var isRefusing = false
        var isFinished = false
        var readers: [CheckedContinuation<Void, Never>] = []

        mutating func takeFirst() -> AudioChunk? {
            if leaving.isEmpty {
                leaving = arriving.reversed()
                arriving = []
            }
            return leaving.popLast()?.chunk
        }

        mutating func takeReaders() -> [CheckedContinuation<Void, Never>] {
            defer { readers = [] }
            return readers
        }
    }

    private enum Head {
        case chunk(AudioChunk)
        case finished
        case empty
    }

    private let budget: AudioSampleBudget
    private let state = Mutex(State())

    init(budget: AudioSampleBudget) {
        self.budget = budget
    }

    var timing: CaptureTiming { state.withLock { $0.timeline.timing } }

    func push(_ chunks: [AudioChunk]) -> EngineFailure? {
        push(chunks.map { CapturedChunk(chunk: $0, capturedAtNanoseconds: nil) })
    }

    func push(_ chunks: [CapturedChunk]) -> EngineFailure? {
        let (failure, readers) = state.withLock { state -> (EngineFailure?, [CheckedContinuation<Void, Never>]) in
            for captured in chunks {
                guard !state.isRefusing else { break }
                let chunk = captured.chunk
                do throws(AudioRefusal) {
                    state.arriving.append(Entry(chunk: chunk, reservation: try budget.reserve(chunk.samples.count)))
                    state.timeline.append(captured)
                } catch {
                    state.isRefusing = true
                    return (error.failure, state.takeReaders())
                }
            }
            return (nil, state.takeReaders())
        }
        for reader in readers { reader.resume() }
        return failure
    }

    func finish() {
        close(discarding: false)
    }

    func discard() {
        close(discarding: true)
    }

    func next() async -> AudioChunk? {
        while true {
            switch head() {
            case .chunk(let chunk): return chunk
            case .finished: return nil
            case .empty: await waitForChange()
            }
        }
    }

    private func close(discarding: Bool) {
        let readers = state.withLock { state in
            state.isRefusing = true
            state.isFinished = true
            if discarding {
                state.arriving = []
                state.leaving = []
            }
            return state.takeReaders()
        }
        for reader in readers { reader.resume() }
    }

    private func head() -> Head {
        state.withLock { state in
            if let chunk = state.takeFirst() { return .chunk(chunk) }
            return state.isFinished ? .finished : .empty
        }
    }

    private func waitForChange() async {
        await withCheckedContinuation { reader in
            let isReady = state.withLock { state in
                guard state.arriving.isEmpty, state.leaving.isEmpty, !state.isFinished else { return true }
                state.readers.append(reader)
                return false
            }
            if isReady { reader.resume() }
        }
    }
}
