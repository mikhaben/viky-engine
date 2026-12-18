import Foundation
import Synchronization
import VikyEngineAppleSupport
import VikyEngineCore

public struct ManagedModel: Sendable {
    public let provisioner: any ModelProvisioner
    public let model: String
    public let module: ModuleKind
    public let directory: URL
    let receipt: ModelReceiptLocation

    public init(
        provisioner: any ModelProvisioner, model: String, module: ModuleKind, directory: URL, receiptRoot: URL,
        receiptID: String? = nil
    ) {
        self.provisioner = provisioner
        self.model = model
        self.module = module
        self.directory = directory.standardizedFileURL
        self.receipt = ModelReceiptLocation(
            family: provisioner.family, model: receiptID ?? model, primaryRoot: receiptRoot)
    }
}

public final class ModelLease: Sendable {
    private let bridge: ModelsBridge
    private let claim: Mutex<UInt64?>

    init(bridge: ModelsBridge, claim: UInt64) {
        self.bridge = bridge
        self.claim = Mutex(claim)
    }

    deinit { release() }

    public func release() {
        let held = claim.withLock { claim -> UInt64? in
            defer { claim = nil }
            return claim
        }
        if let held { bridge.finish(held) }
    }
}

public actor RustModelCoordinator {
    private typealias Subscriber = AsyncThrowingStream<ModelInstallProgress, Error>.Continuation

    private struct Transfer {
        let task: Task<Void, Never>
        var subscribers: [Subscriber]
        var latest: ModelInstallProgress?
    }

    private let bridge: ModelsBridge
    private var transfers: [UInt64: Transfer] = [:]
    private var waiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]

    public init() throws(EngineFailure) {
        bridge = try ModelsBridge()
    }

    public func isInstalled(_ model: ManagedModel) async -> Bool {
        guard await model.provisioner.isInstalled(model: model.model) else { return false }
        return model.receipt.marksUnfinishedInstall == false
    }

    public func acquire(_ model: ManagedModel) async throws(EngineFailure) -> ModelLease {
        let lease = ModelLease(bridge: bridge, claim: try await claim(.lease, model))
        if model.receipt.marksUnfinishedInstall {
            lease.release()
            throw EngineFailure(
                module: model.module, kind: .recoverable, code: "model-install-unfinished",
                message: "The download of \(model.model) did not finish; download it again")
        }
        return lease
    }

    public func withModel<Output: Sendable>(
        _ model: ManagedModel, _ use: @Sendable () async throws -> Output
    ) async throws -> Output {
        let lease = try await acquire(model)
        defer { lease.release() }
        return try await use()
    }

    public func remove(_ model: ManagedModel) async throws(EngineFailure) {
        let claim = try await claim(.remove, model)
        defer { settle(claim) }
        try await model.provisioner.remove(model: model.model)
        try model.receipt.clearUnfinishedInstallMark(module: model.module)
    }

    public func unload(
        _ model: ManagedModel, evict: @Sendable () async -> Void
    ) async throws(EngineFailure) {
        let claim = try await claim(.unload, model)
        defer { settle(claim) }
        await evict()
    }

    public nonisolated func install(_ model: ManagedModel) -> AsyncThrowingStream<ModelInstallProgress, Error> {
        AsyncThrowingStream(ModelInstallProgress.self, bufferingPolicy: .unbounded) { continuation in
            let subscription = ModelsSubscription(bridge: bridge)
            let admission = Task { await self.subscribe(subscription, to: model, continuation) }
            continuation.onTermination = { _ in
                admission.cancel()
                subscription.end()
            }
        }
    }

    private func claim(
        _ operation: ModelsBridge.Operation, _ model: ManagedModel
    ) async throws(EngineFailure) -> UInt64 {
        while true {
            switch bridge.begin(operation, model) {
            case .granted(let claim), .joined(let claim):
                return claim
            case .refused(_, waitFor: let blocker?):
                await waitUntilSettled(blocker)
            case .refused(let failure, waitFor: nil):
                throw failure
            }
        }
    }

    private func subscribe(
        _ subscription: ModelsSubscription, to model: ManagedModel, _ subscriber: Subscriber
    ) async {
        while Task.isCancelled == false {
            switch bridge.begin(.install, model) {
            case .granted(let claim):
                let task = Task { await self.runInstall(of: model, claim) }
                transfers[claim] = Transfer(task: task, subscribers: [subscriber])
                subscription.join(claim, transfer: task)
                return
            case .joined(let claim):
                guard let transfer = transfers[claim] else {
                    preconditionFailure("the Rust bridge joined install \(claim) without a running transfer")
                }
                transfers[claim]?.subscribers.append(subscriber)
                subscription.join(claim, transfer: transfer.task)
                if let latest = transfer.latest { subscriber.yield(latest) }
                return
            case .refused(_, waitFor: let blocker?):
                await waitUntilSettled(blocker)
            case .refused(let failure, waitFor: nil):
                subscriber.finish(throwing: failure)
                return
            }
        }
        subscriber.finish(throwing: Self.cancelled(model))
    }

    private func runInstall(of model: ManagedModel, _ claim: UInt64) async {
        let failure = await installFailure(of: model, claim)
        let subscribers = transfers.removeValue(forKey: claim)?.subscribers ?? []
        settle(claim)
        for subscriber in subscribers { subscriber.finish(throwing: failure) }
    }

    private func installFailure(of model: ManagedModel, _ claim: UInt64) async -> EngineFailure? {
        do {
            if await isInstalled(model) {
                if model.receipt.isVerified {
                    publish(ModelInstallProgress(receivedBytes: 0, fraction: 1), to: claim)
                    return nil
                }
                try await transfer(model, claim)
            } else {
                try await transferFresh(model, claim)
            }
            return nil
        } catch {
            return error
        }
    }

    private func transferFresh(_ model: ManagedModel, _ claim: UInt64) async throws(EngineFailure) {
        if await model.receipt.loaderAcceptsUnfinishedInstall(of: model.provisioner, model: model.model) {
            try await model.provisioner.remove(model: model.model)
        }
        try model.receipt.markUnfinishedInstall(module: model.module)
        do {
            try await transfer(model, claim)
            try model.receipt.clearUnfinishedInstallMark(module: model.module)
        } catch {
            if FileManager.default.fileExists(atPath: model.directory.path) == false {
                try model.receipt.clearUnfinishedInstallMark(module: model.module)
            }
            throw error
        }
    }

    private func transfer(_ model: ManagedModel, _ claim: UInt64) async throws(EngineFailure) {
        let drain = ModelInstallDrain()
        var failure: EngineFailure?
        do {
            for try await progress in drain.observe({ model.provisioner.install(model: model.model) }) {
                publish(progress, to: claim)
            }
        } catch {
            failure =
                error as? EngineFailure
                ?? EngineFailure(
                    module: model.module, kind: .recoverable, code: "model-download-failed",
                    message: "\(model.model) did not install", underlying: "\(error)")
        }
        await drain.wait()
        if let failure { throw failure }
        if Task.isCancelled { throw Self.cancelled(model) }
        guard await model.provisioner.isInstalled(model: model.model) else {
            throw EngineFailure(
                module: model.module, kind: .recoverable, code: "model-install-unverified",
                message: "The download of \(model.model) finished, but its files did not verify")
        }
    }

    private func publish(_ progress: ModelInstallProgress, to claim: UInt64) {
        transfers[claim]?.latest = progress
        for subscriber in transfers[claim]?.subscribers ?? [] { subscriber.yield(progress) }
    }

    private func waitUntilSettled(_ claim: UInt64) async {
        await withCheckedContinuation { waiters[claim, default: []].append($0) }
    }

    private func settle(_ claim: UInt64) {
        bridge.finish(claim)
        for waiter in waiters.removeValue(forKey: claim) ?? [] { waiter.resume() }
    }

    private static func cancelled(_ model: ManagedModel) -> EngineFailure {
        EngineFailure(
            module: model.module, kind: .recoverable, code: "model-download-cancelled",
            message: "\(model.model) install was cancelled")
    }
}
