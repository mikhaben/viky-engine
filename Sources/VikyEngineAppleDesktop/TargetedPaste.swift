import AppKit
import CoreGraphics

public enum TargetedPasteOutcome: Equatable, Sendable {
    case pasted
    case notAllowed
    case gone
    case failed
}

@MainActor
struct TargetedPasteSystem {
    struct App {
        let isTerminated: @MainActor () -> Bool
        let activate: @MainActor () -> Void
    }

    var isAllowed: @MainActor () -> Bool = { InputPermission.isAccessibilityTrusted() }
    var findApp: @MainActor (pid_t) -> App? = { pid in
        NSRunningApplication(processIdentifier: pid).map { app in
            App(isTerminated: { app.isTerminated }, activate: { app.activate() })
        }
    }
    var settle: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var pasteKey: @MainActor () -> PasteKeyResolver.Resolution = { PasteKeyResolver.pasteKeyCode() }
    var post: @MainActor (pid_t, CGKeyCode) -> Bool = { pid, keyCode in
        guard let (down, up) = Paster.keystroke(keyCode, .maskCommand, from: .combinedSessionState) else {
            return false
        }
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }
}

extension Paster {
    static let targetSettleDelay = Duration.milliseconds(180)

    public static func pasteExisting(into pid: pid_t) async -> TargetedPasteOutcome {
        await pasteExisting(into: pid, through: TargetedPasteSystem())
    }

    static func pasteExisting(into pid: pid_t, through system: TargetedPasteSystem) async -> TargetedPasteOutcome {
        guard system.isAllowed() else { return .notAllowed }
        guard let app = system.findApp(pid), !app.isTerminated() else { return .gone }
        app.activate()
        do { try await system.settle(targetSettleDelay) } catch { return .gone }
        guard !app.isTerminated() else { return .gone }
        let keyCode: CGKeyCode
        switch system.pasteKey() {
        case .key(let code): keyCode = code
        case .noLayoutData: keyCode = PasteKeyResolver.fallbackKeyCode
        case .unresolvable: return .failed
        }
        return system.post(pid, keyCode) ? .pasted : .failed
    }
}
