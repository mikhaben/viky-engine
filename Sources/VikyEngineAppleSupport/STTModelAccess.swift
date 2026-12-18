import Foundation
import Synchronization
import VikyEngineCore

public enum STTModelAccess {
    private struct State: Sendable {
        var operations = 0
        var removing = false
    }
    private static let states = Mutex<[String: State]>([:])

    public final class Token: Sendable {
        private let key: String
        private let removal: Bool
        private let finished = Mutex(false)
        fileprivate init(key: String, removal: Bool) {
            self.key = key
            self.removal = removal
        }
        public func finish() {
            let release = finished.withLock { value in
                guard !value else { return false }
                value = true
                return true
            }
            if release { STTModelAccess.release(key: key, removal: removal) }
        }
        deinit { finish() }
    }

    private static func key(for directory: URL) -> String {
        let url = directory.standardizedFileURL.resolvingSymlinksInPath()
        return (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? url.path
    }

    public static func beginOperation(in directory: URL) throws(EngineFailure) -> Token {
        let key = key(for: directory)
        let admitted = states.withLock { values in
            var state = values[key] ?? State()
            guard !state.removing else { return false }
            state.operations += 1
            values[key] = state
            return true
        }
        guard admitted else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-removal-in-progress",
                message:
                    "The selected model \(directory.lastPathComponent) is being removed; retry after removal finishes")
        }
        return Token(key: key, removal: false)
    }

    public static func beginRemoval(in directory: URL) throws(EngineFailure) -> Token {
        let key = key(for: directory)
        let admitted = states.withLock { values in
            let state = values[key] ?? State()
            guard state.operations == 0, !state.removing else { return false }
            values[key] = State(operations: 0, removing: true)
            return true
        }
        guard admitted else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "model-operation-in-use",
                message:
                    "The selected model \(directory.lastPathComponent) is still in use; retry after its native work finishes"
            )
        }
        return Token(key: key, removal: true)
    }

    public static func isInUse(_ directory: URL) -> Bool {
        let key = key(for: directory)
        return states.withLock { ($0[key]?.operations ?? 0) > 0 || $0[key]?.removing == true }
    }

    private static func release(key: String, removal: Bool) {
        states.withLock { values in
            guard var state = values[key] else { return }
            if removal { state.removing = false } else { state.operations -= 1 }
            if state.operations == 0, !state.removing { values[key] = nil } else { values[key] = state }
        }
    }
}
