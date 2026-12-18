import Synchronization

final class SessionSampleQueue: Sendable {
    private typealias Reader = CheckedContinuation<[Float]?, Never>

    private struct Chunk {
        let samples: [Float]
        let charge: SampleCharge
    }

    private struct State {
        var arriving: [Chunk] = []
        var leaving: [Chunk] = []
        var readers: [Reader] = []
        var isFinished = false

        var isEmpty: Bool { arriving.isEmpty && leaving.isEmpty }

        mutating func popFirst() -> Chunk? {
            if leaving.isEmpty {
                leaving = arriving.reversed()
                arriving = []
            }
            return leaving.popLast()
        }
    }

    private enum Read {
        case samples([Float])
        case end
        case waiting
    }

    private let state = Mutex(State())

    var stream: AsyncStream<[Float]> {
        AsyncStream(unfolding: { await self.next() }, onCancel: { self.discard() })
    }

    var hasBacklog: Bool { state.withLock { !$0.isEmpty } }

    func push(_ samples: [Float], charge: SampleCharge) {
        let reader = state.withLock { state -> Reader? in
            guard !state.isFinished else { return nil }
            guard state.readers.isEmpty else { return state.readers.removeFirst() }
            state.arriving.append(Chunk(samples: samples, charge: charge))
            return nil
        }
        reader?.resume(returning: samples)
    }

    func finish() {
        end(keepingBacklog: true)
    }

    func discard() {
        end(keepingBacklog: false)
    }

    private func end(keepingBacklog: Bool) {
        let readers = state.withLock { state -> [Reader] in
            state.isFinished = true
            if !keepingBacklog {
                state.arriving = []
                state.leaving = []
            }
            let readers = state.readers
            state.readers = []
            return readers
        }
        for reader in readers { reader.resume(returning: nil) }
    }

    private func next() async -> [Float]? {
        await withCheckedContinuation { reader in
            let read = state.withLock { state -> Read in
                if let chunk = state.popFirst() { return .samples(chunk.samples) }
                if state.isFinished { return .end }
                state.readers.append(reader)
                return .waiting
            }
            switch read {
            case .samples(let samples): reader.resume(returning: samples)
            case .end: reader.resume(returning: nil)
            case .waiting: break
            }
        }
    }
}
