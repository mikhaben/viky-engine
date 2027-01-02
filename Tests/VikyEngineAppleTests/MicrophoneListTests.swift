import AVFoundation
import Foundation
import Synchronization
import Testing

@testable import VikyEngineAppleAudio

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct MicrophoneListTests {
    private nonisolated static func snapshot(_ id: String) -> RecordingMicrophoneSnapshot {
        RecordingMicrophoneSnapshot(
            devices: [MicrophoneDevice(id: id, name: id, modelID: id)], defaultDeviceID: id, bluetoothIDs: [])
    }

    @Test func aListAlreadyLoadingNeverReplacesANewerOne() async throws {
        let (reached, reachedSignal) = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let loads = Mutex(0)
        var published: [RecordingMicrophoneSnapshot] = []
        let cache = RecordingMicrophoneCache(
            center: NotificationCenter(),
            loader: {
                let load = loads.withLock { count in
                    count += 1
                    return count
                }
                guard load == 1 else { return Self.snapshot("new") }
                reachedSignal.yield()
                gate.wait()
                return Self.snapshot("old")
            },
            publish: { published.append($0) })

        let stale = Task { await cache.load(forceRefresh: true) }
        var arrivals = reached.makeAsyncIterator()
        await arrivals.next()
        #expect(await cache.load(forceRefresh: true) == Self.snapshot("new"))
        gate.signal()
        #expect(await stale.value == Self.snapshot("old"))

        #expect(cache.cachedSnapshot() == Self.snapshot("new"))
        #expect(published == [Self.snapshot("new")])
    }

    @Test(arguments: [
        AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification, .macLidMoved,
    ])
    func aDeviceOrLidChangeDropsTheList(change: Notification.Name) async {
        let center = NotificationCenter()
        let cache = RecordingMicrophoneCache(center: center, loader: { Self.snapshot("desk") })
        _ = await cache.load()
        #expect(cache.cachedSnapshot() == Self.snapshot("desk"))

        center.post(name: change, object: nil)

        #expect(cache.cachedSnapshot() == nil)
    }

    @Test func forgettingTheListAlsoDropsALoadInProgress() async {
        let (reached, reachedSignal) = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        let cache = RecordingMicrophoneCache(
            center: NotificationCenter(),
            loader: {
                reachedSignal.yield()
                gate.wait()
                return Self.snapshot("old")
            })
        let loading = Task { await cache.load() }
        var arrivals = reached.makeAsyncIterator()
        await arrivals.next()
        cache.forget()
        gate.signal()
        _ = await loading.value

        #expect(cache.cachedSnapshot() == nil)
    }

    @Test func aLossGoesToWhoeverOwnedTheMicrophoneWhenItWasReported() async {
        let center = NotificationCenter()
        let owner = Mutex<String?>("first")
        let (losses, lossSignal) = AsyncStream<[String]>.makeStream()
        let observer = CaptureDeviceObserver(
            center: center,
            recipient: {
                guard let owned = owner.withLock({ $0 }) else { return nil }
                return { _ = lossSignal.yield([owned, $0]) }
            },
            deviceUID: { notification in
                owner.withLock { $0 = "second" }
                return notification.object as? String
            },
            followLid: { _ in {} }, onConnect: {})

        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: "desk")

        var arrivals = losses.makeAsyncIterator()
        #expect(await arrivals.next() == ["first", "desk"])
        withExtendedLifetime(observer) {}
    }

    @Test func aLossNobodyOwnsIsNotLookedUp() {
        let center = NotificationCenter()
        let lookups = Mutex(0)
        let observer = CaptureDeviceObserver(
            center: center, recipient: { nil },
            deviceUID: { _ in
                lookups.withLock { $0 += 1 }
                return "desk"
            },
            followLid: { _ in {} }, onConnect: {})

        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: "desk")

        #expect(lookups.withLock { $0 } == 0)
        withExtendedLifetime(observer) {}
    }
}
