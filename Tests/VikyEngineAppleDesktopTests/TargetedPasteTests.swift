import CoreGraphics
import Testing

@testable import VikyEngineAppleDesktop

@MainActor
private final class TargetRig {
    private(set) var steps: [String] = []
    var allowed = true
    var isKnown = true
    var quitsDuringSettle = false
    var key = PasteKeyResolver.Resolution.key(47)
    var postSucceeds = true
    var settling = Duration.zero
    private var isActivated = false

    var system: TargetedPasteSystem {
        TargetedPasteSystem(
            isAllowed: { self.allowed },
            findApp: { _ in
                guard self.isKnown else { return nil }
                return .init(
                    isTerminated: { self.isActivated && self.quitsDuringSettle },
                    activate: {
                        self.steps.append("activate")
                        self.isActivated = true
                    })
            },
            settle: {
                self.steps.append("settle \($0 / .milliseconds(1)) ms")
                try await Task.sleep(for: self.settling)
            },
            pasteKey: { self.key },
            post: { pid, key in
                self.steps.append("post \(key) to \(pid)")
                return self.postSucceeds
            })
    }
}

@Suite("Targeted paste", .timeLimit(.minutes(1)))
@MainActor
struct TargetedPasteTests {
    private let rig = TargetRig()

    private func paste() async -> TargetedPasteOutcome {
        await Paster.pasteExisting(into: 4242, through: rig.system)
    }

    @Test("the key that types V goes to the chosen app after it settles")
    func pastesIntoTheTarget() async {
        #expect(await paste() == .pasted)
        #expect(rig.steps == ["activate", "settle 180.0 ms", "post 47 to 4242"])
    }

    @Test("without a readable layout the QWERTY key is used")
    func missingLayoutFallsBack() async {
        rig.key = .noLayoutData
        #expect(await paste() == .pasted)
        #expect(rig.steps.last == "post 9 to 4242")
    }

    @Test("a layout that cannot type V sends nothing and says the paste failed")
    func unresolvableKeyFails() async {
        rig.key = .unresolvable
        #expect(await paste() == .failed)
        #expect(rig.steps == ["activate", "settle 180.0 ms"])
    }

    @Test("keys that could not be created are a failure, not a paste")
    func refusedEventsFail() async {
        rig.postSucceeds = false
        #expect(await paste() == .failed)
    }

    @Test("without permission no app is touched")
    func deniedTouchesNothing() async {
        rig.allowed = false
        #expect(await paste() == .notAllowed)
        #expect(rig.steps.isEmpty)
    }

    @Test("an app that is gone, or quits while it settles, gets no keys")
    func goneTargets() async {
        rig.isKnown = false
        #expect(await paste() == .gone)
        #expect(rig.steps.isEmpty)
        rig.isKnown = true
        rig.quitsDuringSettle = true
        #expect(await paste() == .gone)
        #expect(rig.steps == ["activate", "settle 180.0 ms"])
    }

    @Test("a cancelled paste sends no keys")
    func cancelledPaste() async {
        rig.settling = .seconds(30)
        let pasting = Task { await paste() }
        while rig.steps.count < 2 { await Task.yield() }
        pasting.cancel()
        #expect(await pasting.value == .gone)
        #expect(rig.steps == ["activate", "settle 180.0 ms"])
    }
}
