import VikyEngineCore

public struct ModelUse: Sendable {
    public typealias Acquire = @Sendable () async throws(EngineFailure) -> ModelLease?

    @TaskLocal private static var leases: [ModelLease] = []

    private let acquire: [Acquire]

    public init(acquire: [Acquire]) {
        self.acquire = acquire
    }

    public init(_ models: [ManagedModel], coordinator: RustModelCoordinator) {
        acquire = models.map { model in Self.acquire(model, from: coordinator) }
    }

    private static func acquire(_ model: ManagedModel, from coordinator: RustModelCoordinator) -> Acquire {
        { () async throws(EngineFailure) -> ModelLease? in
            let lease = try await coordinator.acquire(model)
            return lease
        }
    }

    public nonisolated(nonsending) static func withLeases<Value>(
        _ leases: [ModelLease], _ use: () async throws -> Value
    ) async rethrows -> Value {
        try await $leases.withValue(leases) { try await use() }
    }

    public func holding<Value>(_ use: @Sendable () async throws -> Value) async throws -> Value {
        try await Self.withLeases(try await leases()) { try await use() }
    }

    public func prepare(
        _ load: @Sendable () async throws(EngineFailure) -> Void
    ) async throws(EngineFailure) {
        let outcome = await Self.withLeases(try await leases()) { () async -> Result<Void, EngineFailure> in
            do throws(EngineFailure) {
                return .success(try await load())
            } catch {
                return .failure(error)
            }
        }
        try outcome.get()
    }

    public func relay<Element: Sendable>(
        _ open: @escaping @Sendable () -> AsyncThrowingStream<Element, Error>,
        into output: AsyncThrowingStream<Element, Error>.Continuation
    ) async {
        do {
            try await holding {
                try Task.checkCancellation()
                for try await element in open() { output.yield(element) }
            }
            output.finish()
        } catch {
            output.finish(throwing: error)
        }
    }

    private func leases() async throws(EngineFailure) -> [ModelLease] {
        var leases = Self.leases
        for acquire in acquire {
            if let lease = try await acquire() { leases.append(lease) }
        }
        return leases
    }
}
