import AppKit
import Carbon.HIToolbox
import CoreGraphics

extension Paster {
    private static let originActivationTimeout = Duration.milliseconds(1_200)
    private static let originSettleDelay = Duration.milliseconds(100)

    func activateOrigin(_ origin: DeliveryOrigin, isRecording: @MainActor () -> Bool) async {
        let identity = "app=\(origin.name) pid=\(origin.pid)"
        guard !isRecording() else {
            log(.notice, "delivery.origin outcome=skipped reason=recording \(identity)")
            return
        }
        let app = NSRunningApplication(processIdentifier: origin.pid)
        let plan = DeliveryOrigin.plan(
            for: origin,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            isRunning: app.map { !$0.isTerminated } ?? false,
            isHidden: app?.isHidden ?? false)
        switch plan {
        case .gone:
            log(.notice, "delivery.origin outcome=gone \(identity)")
        case .alreadyFront:
            log(.info, "delivery.origin outcome=alreadyFront \(identity)")
        case .activate(let unhideFirst):
            if unhideFirst { _ = app?.unhide() }
            guard let app else {
                log(.notice, "delivery.origin outcome=refused \(identity)")
                return
            }
            if !app.activate() {
                guard app.activate(from: .current, options: []) else {
                    let isActive = NSApp?.isActive ?? false
                    log(
                        .notice,
                        "delivery.origin outcome=refused \(identity) ourActive=\(isActive) secureInput=\(IsSecureEventInputEnabled())"
                    )
                    return
                }
                log(.notice, "delivery.origin outcome=cooperativeRetry \(identity)")
            }
            await waitUntilFront(app, identity: identity)
        }
    }

    private func waitUntilFront(_ app: NSRunningApplication, identity: String) async {
        let started = Date()
        let deadline = ContinuousClock.now + Self.originActivationTimeout
        let pid = app.processIdentifier
        while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            guard !app.isTerminated else {
                log(.notice, "delivery.origin outcome=gone \(identity)")
                return
            }
            guard ContinuousClock.now < deadline else {
                log(.notice, "delivery.origin outcome=timedOut \(identity) latencyMs=\(Self.elapsedMs(since: started))")
                return
            }
            try? await Task.sleep(for: Self.pollInterval)
        }
        try? await Task.sleep(for: Self.originSettleDelay)
        log(
            .info,
            "delivery.origin outcome=activated \(identity) windows=\(Self.onScreenWindowCount(pid: pid)) latencyMs=\(Self.elapsedMs(since: started))"
        )
    }

    private static func elapsedMs(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    private static func onScreenWindowCount(pid: pid_t) -> Int {
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.count { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
            else { return false }
            return (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0
        }
    }
}
