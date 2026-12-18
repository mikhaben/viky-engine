internal import VikyBridge
import VikyEngineCore

final class ModelsBridge: Sendable {
    enum Operation {
        case lease
        case install
        case remove
        case unload
    }

    enum Answer {
        case granted(UInt64)
        case joined(UInt64)
        case refused(EngineFailure, waitFor: UInt64?)
    }

    private let coordinator: UInt64

    init() throws(EngineFailure) {
        var coordinator: UInt64 = 0
        switch ve_models_create(VE_ABI_REVISION, &coordinator) {
        case VE_STATUS_OK:
            self.coordinator = coordinator
        case VE_STATUS_INCOMPATIBLE_ABI:
            throw EngineFailure(
                module: .session,
                kind: .fatal,
                code: "bridge-abi-mismatch",
                message: "VikyRust expects bridge ABI \(VE_ABI_REVISION) but the linked archive provides "
                    + "\(ve_abi()); rebuild it with scripts/build-rust-bridge.sh")
        case VE_STATUS_POISONED:
            throw Self.poisoned(.session)
        case let status:
            preconditionFailure("the Rust bridge refused a model coordinator with status \(status)")
        }
    }

    deinit {
        _ = ve_models_close(coordinator)
    }

    func begin(_ operation: Operation, _ model: ManagedModel) -> Answer {
        let arena = BridgeArena()
        var key = VeModelsKey()
        key.family = arena.text(model.provisioner.family.rawValue)
        key.variant = arena.text(model.model)
        key.root = arena.text(model.directory.path)
        var reply = VeModelsReply()
        defer { ve_models_release(&reply) }
        let status = withExtendedLifetime(arena) { ve_models_begin(coordinator, operation.bridgeTag, &key, &reply) }
        switch status {
        case VE_STATUS_OK:
            break
        case VE_STATUS_POISONED:
            return .refused(Self.poisoned(model.module), waitFor: nil)
        default:
            preconditionFailure("the Rust bridge refused a model operation with status \(status)")
        }
        switch reply.outcome {
        case VE_MODELS_OUTCOME_GRANTED:
            return .granted(reply.claim)
        case VE_MODELS_OUTCOME_JOINED:
            return .joined(reply.claim)
        case VE_MODELS_OUTCOME_REFUSED:
            let failure = EngineFailure(
                module: model.module, kind: .recoverable, code: Self.copy(reply.code),
                message: Self.copy(reply.message))
            return .refused(failure, waitFor: reply.wait_for == 0 ? nil : reply.wait_for)
        case let outcome:
            preconditionFailure("the Rust bridge returned the unknown model outcome \(outcome)")
        }
    }

    func leaveInstall(_ claim: UInt64) -> Bool {
        var abandoned: UInt32 = 0
        switch ve_models_leave(coordinator, claim, &abandoned) {
        case VE_STATUS_OK:
            return abandoned == 1
        case VE_STATUS_STALE_HANDLE:
            return false
        case VE_STATUS_POISONED:
            return true
        case let status:
            preconditionFailure("the Rust bridge refused to leave install \(claim) with status \(status)")
        }
    }

    func finish(_ claim: UInt64) {
        let status = ve_models_finish(coordinator, claim)
        guard status == VE_STATUS_OK || status == VE_STATUS_POISONED else {
            preconditionFailure("the Rust bridge refused to finish claim \(claim) with status \(status)")
        }
    }

    private static func poisoned(_ module: ModuleKind) -> EngineFailure {
        EngineFailure(
            module: module, kind: .fatal, code: "model-coordinator-poisoned",
            message: "the model coordinator stopped after an internal failure; restart the app to use local models")
    }

    private static func copy(_ text: VeText) -> String {
        String(decoding: UnsafeBufferPointer(start: text.data, count: Int(text.count)), as: UTF8.self)
    }
}

extension ModelsBridge.Operation {
    fileprivate var bridgeTag: UInt32 {
        switch self {
        case .lease: VE_MODELS_OPERATION_LEASE
        case .install: VE_MODELS_OPERATION_INSTALL
        case .remove: VE_MODELS_OPERATION_REMOVE
        case .unload: VE_MODELS_OPERATION_UNLOAD
        }
    }
}
