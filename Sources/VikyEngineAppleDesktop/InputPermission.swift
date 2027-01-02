@preconcurrency import ApplicationServices
import CoreGraphics

public enum InputPermission {
    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    public static func canPostEvents() -> Bool {
        AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    public static func requestEventPosting() -> Bool {
        canPostEvents() || CGRequestPostEventAccess()
    }

    public static func promptForAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}
