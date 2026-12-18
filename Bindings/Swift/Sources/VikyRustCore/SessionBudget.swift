import Synchronization
import VikyEngineCore

public struct SessionBudget: Sendable {
    public let samples: SampleBudget?
    public let eventsPerSubscriber: Int?

    public init(samples: SampleBudget? = nil, eventsPerSubscriber: Int? = nil) {
        if let eventsPerSubscriber {
            precondition(
                eventsPerSubscriber > 0,
                "eventsPerSubscriber=\(eventsPerSubscriber) must be positive; omit it for no limit")
        }
        self.samples = samples
        self.eventsPerSubscriber = eventsPerSubscriber
    }
}

public final class SampleBudget: Sendable {
    public let limit: Int
    private let parent: SampleBudget?
    private let held = Mutex(0)

    public convenience init(limit: Int) {
        self.init(limit: limit, parent: nil)
    }

    private init(limit: Int, parent: SampleBudget?) {
        precondition(limit > 0, "a sample budget of \(limit) samples cannot admit audio")
        self.limit = limit
        self.parent = parent
    }

    public func within(limit: Int) -> SampleBudget {
        SampleBudget(limit: limit, parent: self)
    }

    public var used: Int { held.withLock { $0 } }

    func charge(_ samples: Int) throws(SampleOverflow) -> SampleCharge {
        try reserve(samples)
        return SampleCharge(budget: self, samples: samples)
    }

    private func reserve(_ samples: Int) throws(SampleOverflow) {
        try parent?.reserve(samples)
        let overflow = held.withLock { held -> SampleOverflow? in
            let (total, isTooLarge) = held.addingReportingOverflow(samples)
            guard !isTooLarge, total <= limit else {
                return SampleOverflow(limit: limit, used: held, requested: samples)
            }
            held = total
            return nil
        }
        if let overflow {
            parent?.release(samples)
            throw overflow
        }
    }

    fileprivate func release(_ samples: Int) {
        held.withLock { $0 -= samples }
        parent?.release(samples)
    }
}

final class SampleCharge: Sendable {
    private let budget: SampleBudget
    private let samples: Mutex<Int>

    fileprivate init(budget: SampleBudget, samples: Int) {
        self.budget = budget
        self.samples = Mutex(samples)
    }

    deinit {
        budget.release(samples.withLock { $0 })
    }

    func absorb(_ other: SampleCharge) {
        precondition(other.budget === budget, "a charge moves only within its own budget")
        let moved = other.samples.withLock { held in
            let moved = held
            held = 0
            return moved
        }
        samples.withLock { $0 += moved }
    }
}

struct SampleOverflow: Error, Equatable {
    let limit: Int
    let used: Int
    let requested: Int

    var captureFailure: EngineFailure { failure(module: .audioInput, code: "input-audio-overflow") }

    var recognitionFailure: EngineFailure { failure(module: .stt, code: "stt-audio-overflow") }

    private func failure(module: ModuleKind, code: String) -> EngineFailure {
        EngineFailure(
            module: module,
            kind: .recoverable,
            code: code,
            message: "max_buffered_samples=\(limit), buffered_samples=\(used), asked_samples=\(requested)")
    }
}
