import AppKit
import Testing

@testable import VikyEngineAppleDesktop

@MainActor
private final class PasteRig {
    struct Keystroke: Equatable {
        let key: CGKeyCode
        let flags: CGEventFlags
        let clipboard: String?
    }

    static let marker = NSPasteboard.PasteboardType("com.example.host.pasteMarker")

    let board = NSPasteboard.withUniqueName()
    private(set) var keystrokes: [Keystroke] = []
    private(set) var permissionChecks = 0
    var allowed = true
    var refusedKeys: Set<CGKeyCode> = []
    private(set) lazy var paster = Paster(
        markerType: Self.marker,
        pasteboard: { [board] in board },
        mayPostEvents: { [unowned self] in
            permissionChecks += 1
            return allowed
        },
        postKeystroke: { [unowned self] key, flags in
            keystrokes.append(Keystroke(key: key, flags: flags, clipboard: board.string(forType: .string)))
            return !refusedKeys.contains(key)
        })

    isolated deinit { board.releaseGlobally() }

    var text: String? { board.string(forType: .string) }

    func copyAsUser(_ text: String, extra: Data? = nil) {
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if let extra { item.setData(extra, forType: .png) }
        board.writeObjects([item])
    }

    func deliver(
        _ text: String, copy: Bool = false, paste: Bool = true, pressEnter: Bool = false, restore: Bool = true,
        origin: DeliveryOrigin? = nil
    ) async throws {
        try await paster.deliver(
            text: text, copyToClipboard: copy, pasteAtCursor: paste, pressEnterAfterPaste: pressEnter,
            restoreClipboard: restore, origin: origin)
    }

    static var pasteKey: CGKeyCode {
        if case .key(let code) = PasteKeyResolver.pasteKeyCode() { return code }
        return PasteKeyResolver.fallbackKeyCode
    }
}

@Suite("Paster", .timeLimit(.minutes(1)))
@MainActor
struct PasterTests {
    private let rig = PasteRig()

    @Test("overlapping pastes each deliver their own text and the user's clipboard comes back whole")
    func overlappingPastes() async throws {
        let picture = Data([1, 2, 3])
        rig.copyAsUser("user", extra: picture)
        async let first: Void = rig.deliver("first")
        async let second: Void = rig.deliver("second")
        _ = try await (first, second)

        #expect(Set(rig.keystrokes.map(\.clipboard)) == ["first", "second"])
        #expect(rig.keystrokes.allSatisfy { $0.key == PasteRig.pasteKey && $0.flags == .maskCommand })
        #expect(rig.paster.hasTransientWrite)
        rig.paster.flushPendingRestore()
        #expect(rig.text == "user")
        #expect(rig.board.data(forType: .png) == picture)
        #expect(rig.paster.hasTransientWrite == false)
    }

    @Test("something copied by another app before the restore stays on the clipboard")
    func externalCopyWins() async throws {
        rig.copyAsUser("user")
        try await rig.deliver("words")
        rig.copyAsUser("copied elsewhere")
        rig.paster.flushPendingRestore()
        #expect(rig.text == "copied elsewhere")
    }

    @Test("a denied paste keeps the text, posts nothing and does not hold back the next one")
    func deniedPaste() async throws {
        rig.copyAsUser("user")
        rig.allowed = false
        await #expect(throws: Paster.DeliveryError.postEventAccessDenied) {
            try await rig.deliver("words", pressEnter: true)
        }
        #expect(rig.keystrokes.isEmpty)
        #expect(rig.text == "words")
        #expect(rig.paster.hasTransientWrite == false)
        rig.allowed = true
        try await rig.deliver("next")
        #expect(rig.keystrokes.map(\.clipboard) == ["next"])
    }

    @Test("a failed keystroke keeps the text on the clipboard and never presses Return")
    func failedPaste() async throws {
        rig.copyAsUser("user")
        rig.refusedKeys = [PasteRig.pasteKey]
        await #expect(throws: Paster.DeliveryError.pasteFailed) { try await rig.deliver("words", pressEnter: true) }
        rig.paster.flushPendingRestore()
        #expect(rig.keystrokes.map(\.key) == [PasteRig.pasteKey])
        #expect(rig.text == "words")
    }

    @Test("Return follows the paste while the text is still on the clipboard")
    func returnFollowsThePaste() async throws {
        try await rig.deliver("words", pressEnter: true)
        #expect(
            rig.keystrokes == [
                .init(key: PasteRig.pasteKey, flags: .maskCommand, clipboard: "words"),
                .init(key: Paster.returnKeyCode, flags: [], clipboard: "words"),
            ])
    }

    @Test("text that is kept, or pasted without a restore, carries no marker")
    func keptText() async throws {
        for (copy, restore) in [(true, true), (true, false), (false, false)] {
            rig.copyAsUser("user")
            try await rig.deliver("words", copy: copy, restore: restore)
            #expect(rig.paster.hasTransientWrite == false)
            rig.paster.flushPendingRestore()
            #expect(rig.text == "words")
        }
    }

    @Test("copying only never asks for the permission, and no delivery leaves the clipboard alone")
    func copyOnlyAndNothing() async throws {
        rig.copyAsUser("user")
        try await rig.deliver("words", paste: false)
        #expect(rig.text == "user")
        try await rig.deliver("words", copy: true, paste: false)
        #expect(rig.text == "words")
        #expect(rig.permissionChecks == 0)
        #expect(rig.keystrokes.isEmpty)
    }

    @Test("an origin that has quit still gets a paste into whatever is in front")
    func goneOrigin() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        try await rig.deliver("words", origin: DeliveryOrigin(pid: process.processIdentifier, name: "Quit"))
        #expect(rig.keystrokes.map(\.clipboard) == ["words"])
    }
}
