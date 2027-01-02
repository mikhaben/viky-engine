import AppKit
import CoreGraphics

@MainActor
public final class Paster {
    public enum DeliveryError: Error, Equatable {
        case postEventAccessDenied
        case pasteFailed
    }

    public enum LogLevel: Sendable {
        case info
        case notice
        case error
    }

    public typealias Log = @MainActor (LogLevel, String) -> Void
    public typealias PostKeystroke = @MainActor (CGKeyCode, CGEventFlags) -> Bool

    public static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let clipboardRestoreDelay: Duration = .seconds(4)
    static let returnKeyCode: CGKeyCode = 36

    private struct PendingRestore {
        let marker: UUID
        let snapshot: PasteboardSnapshot
        var task: Task<Void, Never>?
    }

    public let markerType: NSPasteboard.PasteboardType
    let log: Log
    private let pasteboard: @MainActor () -> NSPasteboard
    private let mayPostEvents: @MainActor () -> Bool
    private let postKeystroke: PostKeystroke
    private var lastDelivery: Task<Void, Never>?
    private var pendingRestore: PendingRestore?

    public init(
        markerType: NSPasteboard.PasteboardType,
        pasteboard: @escaping @MainActor () -> NSPasteboard = { .general },
        mayPostEvents: @escaping @MainActor () -> Bool = { InputPermission.requestEventPosting() },
        postKeystroke: @escaping PostKeystroke = Paster.postSystemKeystroke,
        log: @escaping Log = { _, _ in }
    ) {
        self.markerType = markerType
        self.pasteboard = pasteboard
        self.mayPostEvents = mayPostEvents
        self.postKeystroke = postKeystroke
        self.log = log
    }

    public func deliver(
        text: String, copyToClipboard: Bool, pasteAtCursor: Bool, pressEnterAfterPaste: Bool,
        restoreClipboard: Bool, origin: DeliveryOrigin? = nil,
        isRecording: @escaping @MainActor () -> Bool = { false }
    ) async throws {
        let previous = lastDelivery
        let current = Task<Void, Error> {
            await previous?.value
            flushPendingRestore()
            try await performDelivery(
                text: text, copyToClipboard: copyToClipboard, pasteAtCursor: pasteAtCursor,
                pressEnterAfterPaste: pressEnterAfterPaste, restoreClipboard: restoreClipboard,
                origin: origin, isRecording: isRecording)
        }
        lastDelivery = Task { _ = try? await current.value }
        try await current.value
    }

    public func flushPendingRestore() {
        guard let pending = pendingRestore else { return }
        pendingRestore = nil
        pending.task?.cancel()
        guard currentMarker() == pending.marker else {
            log(.info, "clipboard.restore restored=false reason=markerLost")
            return
        }
        pending.snapshot.restore(to: pasteboard())
        log(.info, "clipboard.restore restored=true")
    }

    public var hasTransientWrite: Bool {
        let types = pasteboard().types ?? []
        return types.contains(markerType) || types.contains(Self.transientType)
    }

    private func performDelivery(
        text: String, copyToClipboard: Bool, pasteAtCursor: Bool, pressEnterAfterPaste: Bool,
        restoreClipboard: Bool, origin: DeliveryOrigin?, isRecording: @MainActor () -> Bool
    ) async throws {
        guard copyToClipboard || pasteAtCursor else {
            log(.notice, "delivery.path path=noop")
            return
        }
        guard pasteAtCursor else {
            log(.info, "delivery.path path=copyOnly")
            writePlain(text)
            return
        }

        guard mayPostEvents() else {
            log(.notice, "delivery.path path=permissionFallback")
            writePlain(text)
            throw DeliveryError.postEventAccessDenied
        }

        if let origin { await activateOrigin(origin, isRecording: isRecording) }

        let pasteKeyCode: CGKeyCode
        switch PasteKeyResolver.pasteKeyCode() {
        case .key(let code):
            pasteKeyCode = code
        case .noLayoutData:
            log(.notice, "delivery.path path=fallbackKey")
            pasteKeyCode = PasteKeyResolver.fallbackKeyCode
        case .unresolvable:
            log(.notice, "delivery.path path=noLayoutKey")
            writePlain(text)
            throw DeliveryError.pasteFailed
        }

        log(.info, "delivery.path path=paste")
        let willRestore = restoreClipboard && !copyToClipboard
        let marker = UUID()
        let snapshot = willRestore ? PasteboardSnapshot.capture(from: pasteboard()) : nil
        guard writeForPaste(text, marker: willRestore ? marker : nil) else {
            log(.error, "delivery.writeOutcome outcome=failed")
            writePlain(text)
            throw DeliveryError.pasteFailed
        }

        try await Task.sleep(for: .milliseconds(50))
        await waitForModifierRelease()
        guard postKeystroke(pasteKeyCode, .maskCommand) else {
            log(.error, "delivery.keystroke outcome=failed")
            throw DeliveryError.pasteFailed
        }

        if pressEnterAfterPaste {
            try await Task.sleep(for: .milliseconds(80))
            guard postKeystroke(Self.returnKeyCode, []) else {
                log(.error, "delivery.keystroke outcome=failed")
                throw DeliveryError.pasteFailed
            }
        }

        guard let snapshot else { return }
        pendingRestore = PendingRestore(marker: marker, snapshot: snapshot, task: nil)
        pendingRestore?.task = Task {
            try? await Task.sleep(for: Self.clipboardRestoreDelay)
            guard !Task.isCancelled else { return }
            flushPendingRestore()
        }
    }

    private func writePlain(_ text: String) {
        let pasteboard = pasteboard()
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func writeForPaste(_ text: String, marker: UUID?) -> Bool {
        let pasteboard = pasteboard()
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if let marker {
            item.setData(Data(marker.uuidString.utf8), forType: markerType)
            item.setData(Data(), forType: Self.transientType)
        }
        return pasteboard.writeObjects([item])
    }

    private func currentMarker() -> UUID? {
        pasteboard().data(forType: markerType)
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap { UUID(uuidString: $0) }
    }

    static let interferingModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]

    static func shouldWaitForModifiers(flags: CGEventFlags) -> Bool {
        flags.intersection(interferingModifiers) != []
    }

    private static let modifierReleaseTimeout = Duration.milliseconds(200)
    static let pollInterval = Duration.milliseconds(10)

    private func waitForModifierRelease() async {
        let deadline = ContinuousClock.now + Self.modifierReleaseTimeout
        while Self.shouldWaitForModifiers(flags: CGEventSource.flagsState(.combinedSessionState)) {
            guard ContinuousClock.now < deadline else {
                log(.notice, "delivery.path path=modifiersHeld")
                return
            }
            try? await Task.sleep(for: Self.pollInterval)
        }
    }

    public static func postSystemKeystroke(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard let (down, up) = keystroke(keyCode, flags, from: .hidSystemState) else { return false }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    static func keystroke(
        _ keyCode: CGKeyCode, _ flags: CGEventFlags, from state: CGEventSourceStateID
    ) -> (down: CGEvent, up: CGEvent)? {
        let source = CGEventSource(stateID: state)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return nil }
        down.flags = flags
        up.flags = flags
        return (down, up)
    }
}
