import AppKit

public struct DeliveryOrigin: Sendable, Equatable {
    public let pid: pid_t
    public let name: String

    public init(pid: pid_t, name: String) {
        self.pid = pid
        self.name = name
    }

    @MainActor
    public static func current() -> DeliveryOrigin? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return make(
            pid: app.processIdentifier,
            activationPolicy: app.activationPolicy,
            ownPID: ProcessInfo.processInfo.processIdentifier,
            name: app.localizedName,
            bundleIdentifier: app.bundleIdentifier)
    }

    static func make(
        pid: pid_t, activationPolicy: NSApplication.ActivationPolicy,
        ownPID: pid_t, name: String?, bundleIdentifier: String?
    ) -> DeliveryOrigin? {
        guard activationPolicy == .regular, pid != ownPID else { return nil }
        return DeliveryOrigin(pid: pid, name: name ?? bundleIdentifier ?? "pid \(pid)")
    }

    enum ActivationPlan: Equatable {
        case alreadyFront
        case activate(unhideFirst: Bool)
        case gone
    }

    static func plan(
        for origin: DeliveryOrigin, frontmostPID: pid_t?, isRunning: Bool, isHidden: Bool
    ) -> ActivationPlan {
        guard isRunning else { return .gone }
        return frontmostPID == origin.pid ? .alreadyFront : .activate(unhideFirst: isHidden)
    }
}
