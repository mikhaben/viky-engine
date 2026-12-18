import FluidAudio
import Foundation
import Testing

@testable import VikyEngineAppleFluidSupport

/// ``OfflinePin`` is what lets four independent caches share one process-global switch, so the
/// property under test is composition: the pin has to survive two loads that overlap, which is the
/// ordinary case (an assistant warms a voice and a transcriber at once), not an exotic one.
///
/// Serialized, and every test sets the switch itself before reading it back: the subject *is* a
/// process global, so two of these running at once would be testing each other.
@Suite(.serialized) struct OfflinePinTests {

    /// A one-shot gate, so the overlap below is an asserted ordering rather than a slept-for one.
    private actor Gate {
        private var waiting: CheckedContinuation<Void, Never>?
        private var isOpen = false

        func open() {
            isOpen = true
            waiting?.resume()
            waiting = nil
        }

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiting = $0 }
        }
    }

    private struct LoadFailed: Error {}

    @Test func pinsForTheBodyAndPutsBackWhatItFound() async {
        ModelHub.offlineMode = false
        let duringLoad = await OfflinePin.withPinned { ModelHub.offlineMode }
        #expect(duringLoad)
        #expect(ModelHub.offlineMode == false)
    }

    /// A consumer that pinned the switch on its own keeps it: the restore puts back the
    /// *pre-existing* value, it does not assume the world was online.
    @Test func aPreExistingPinIsNotCleared() async {
        ModelHub.offlineMode = true
        await OfflinePin.withPinned {}
        #expect(ModelHub.offlineMode)
        ModelHub.offlineMode = false
    }

    /// The common exit path in practice — a model directory that is half-downloaded throws out of
    /// the loader — and the one that would strand the process pinned if the unpin were not a defer.
    @Test func aFailedLoadStillUnpins() async {
        ModelHub.offlineMode = false
        await #expect(throws: LoadFailed.self) {
            try await OfflinePin.withPinned { () -> Void in throw LoadFailed() }
        }
        #expect(ModelHub.offlineMode == false)
    }

    /// The interleaving a per-cache save/restore pair cannot survive. Two loads overlap; the switch
    /// must read on for the whole overlap *and* through the window after the first loader is done
    /// while the second is still running, then come back to what it was before either started.
    @Test func overlappingLoadsHoldThePinUntilTheLastOneLeaves() async {
        ModelHub.offlineMode = false
        let secondEntered = Gate()
        let firstLeft = Gate()

        let first = Task { () -> (duringOverlap: Bool, afterFirstLeft: Bool) in
            let duringOverlap = await OfflinePin.withPinned { () -> Bool in
                await secondEntered.wait()
                return ModelHub.offlineMode
            }
            let afterFirstLeft = ModelHub.offlineMode
            await firstLeft.open()
            return (duringOverlap, afterFirstLeft)
        }
        let second = Task {
            await OfflinePin.withPinned {
                await secondEntered.open()
                await firstLeft.wait()
            }
        }

        let observed = await first.value
        await second.value

        #expect(observed.duringOverlap, "the switch must be on while both loads are running")
        #expect(observed.afterFirstLeft, "the first loader leaving must not unpin the second")
        #expect(ModelHub.offlineMode == false, "the pre-existing value comes back once both are out")
    }
}
