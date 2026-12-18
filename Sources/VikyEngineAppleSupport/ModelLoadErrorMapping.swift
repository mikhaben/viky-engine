import Foundation
import VikyEngineCore

/// Shared model-cache failure constructors. `engineName` is the stable code prefix each cache owns;
/// the module supplies the cancellation prefix shared by STT and TTS caches.
package enum ModelLoadErrorMapping {
    package static func missing(
        module: ModuleKind, engineName: String, directory: URL,
        detail: String = "the required model files"
    ) -> EngineFailure {
        EngineFailure(
            module: module, kind: .recoverable, code: "\(engineName)-model-missing",
            message: "no \(engineName) model in \(directory.path) — install it with the matching model provisioner; "
                + "that directory must hold \(detail)")
    }

    package static func cancelled(
        module: ModuleKind, engineName: String, directory: URL
    ) -> EngineFailure {
        EngineFailure(
            module: module, kind: .recoverable, code: "\(module.rawValue)-cancelled",
            message: "loading the \(engineName) models from \(directory.path) was cancelled before it finished")
    }

    package static func loadFailure(
        module: ModuleKind, engineName: String, directory: URL, error: any Error
    ) -> EngineFailure {
        EngineFailure(
            module: module, kind: .recoverable, code: "\(engineName)-load-failed",
            message: "could not load the \(engineName) models from \(directory.path)",
            underlying: "\(error)")
    }
}

/// Maps a model cache's outer load result while preserving cancellation as the cache's own
/// recoverable cancellation code instead of reporting a cancelled load as corrupt model data.
package func withModelLoadErrorMapping<T>(
    cancelled: @autoclosure @escaping @Sendable () -> EngineFailure,
    failure: @escaping @Sendable (any Error) -> EngineFailure,
    _ body: @Sendable () async throws -> T
) async throws(EngineFailure) -> T {
    do {
        return try await body()
    } catch let error as EngineFailure {
        throw error
    } catch is CancellationError {
        throw cancelled()
    } catch {
        throw failure(error)
    }
}

/// Maps an untyped cache accessor. Cancellation stays raw so the public typed wrapper can decide
/// whether cancellation is a normal load outcome; existing ``EngineFailure`` values pass through.
package func withModelLoadErrorMapping<T>(
    directory: URL,
    module: ModuleKind,
    engineName: String,
    _ body: @Sendable () async throws -> T
) async throws -> T {
    do {
        return try await body()
    } catch is CancellationError {
        throw CancellationError()
    } catch let failure as EngineFailure {
        throw failure
    } catch {
        throw ModelLoadErrorMapping.loadFailure(
            module: module, engineName: engineName, directory: directory, error: error)
    }
}
