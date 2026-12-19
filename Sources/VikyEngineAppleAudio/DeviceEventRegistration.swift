import CoreAudio
import Foundation
import Synchronization
import VikyEngineCore
import os

public typealias AudioDeviceEventHandler = @Sendable (AudioDeviceEvent) -> Void
public typealias AudioDeviceEventRecipient = @Sendable () -> AudioDeviceEventHandler?

private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "audio-devices")

extension AppleAudioInput {
    public func deviceEvents() -> AsyncStream<AudioDeviceEvent> {
        let (stream, continuation) = AsyncStream<AudioDeviceEvent>.makeStream(bufferingPolicy: .unbounded)
        let cancel = installDeviceEvents(
            recipient: { return { event in _ = continuation.yield(event) } },
            ended: { continuation.finish() })
        continuation.onTermination = { _ in cancel() }
        return stream
    }

    public func observeDeviceEvents(
        _ recipient: @escaping AudioDeviceEventRecipient
    ) -> @Sendable () -> Void {
        installDeviceEvents(recipient: recipient, ended: {})
    }

    static func deviceEvent(previous: [AudioDevice], current: [AudioDevice]) -> AudioDeviceEvent {
        if let lost = previous.first(where: { device in
            !current.contains(where: { $0.id == device.id })
        }) {
            return .deviceLost(lost)
        }
        return .devicesChanged
    }
}

struct DeviceListSource: Sendable {
    let devices: @Sendable () -> [AudioDevice]
    let addListener: @Sendable (_ token: UInt) -> OSStatus
    let removeListener: @Sendable (_ token: UInt) -> OSStatus

    static let coreAudio = listening(to: kAudioHardwarePropertyDevices) {
        (try? AudioDeviceCatalog.devices()) ?? []
    }.following(.mac)

    static let defaultInput = listening(to: kAudioHardwarePropertyDefaultInputDevice) { [] }.following(.mac)

    func following(_ lid: LidMonitor) -> DeviceListSource {
        let endings = LidObservations()
        return DeviceListSource(
            devices: devices,
            addListener: { token in
                let status = addListener(token)
                guard status == noErr else { return status }
                endings.insert(lid.observe { DeviceEventRegistration.receiveCallback(for: token) }, for: token)
                return status
            },
            removeListener: { token in
                endings.end(token)
                return removeListener(token)
            })
    }

    private static func listening(
        to selector: AudioObjectPropertySelector, devices: @escaping @Sendable () -> [AudioDevice]
    ) -> DeviceListSource {
        DeviceListSource(
            devices: devices,
            addListener: { token in
                var address = systemAddress(selector)
                return AudioObjectAddPropertyListener(
                    AudioObjectID(kAudioObjectSystemObject), &address, systemDevicesChanged,
                    UnsafeMutableRawPointer(bitPattern: token))
            },
            removeListener: { token in
                var address = systemAddress(selector)
                return AudioObjectRemovePropertyListener(
                    AudioObjectID(kAudioObjectSystemObject), &address, systemDevicesChanged,
                    UnsafeMutableRawPointer(bitPattern: token))
            })
    }
}

private final class LidObservations: Sendable {
    private let endings = Mutex<[UInt: @Sendable () -> Void]>([:])

    func insert(_ ending: @escaping @Sendable () -> Void, for token: UInt) {
        endings.withLock { $0[token] = ending }
    }

    func end(_ token: UInt) { endings.withLock { $0.removeValue(forKey: token) }?() }
}

final class DefaultInputObservation: Sendable {
    private let registration: DeviceEventRegistration
    private let installed: Bool

    init(source: DeviceListSource, onChange: @escaping @Sendable () -> Void) {
        registration = DeviceEventRegistration(
            source: source, recipient: { return { _ in onChange() } }, ended: {})
        installed = registration.install()
        if !installed { registration.finish() }
    }

    func requireInstallation() throws(EngineFailure) {
        guard installed else {
            throw EngineFailure(
                module: .audioInput, kind: .recoverable, code: "input-device-changed",
                message: "Could not follow changes to the default microphone.")
        }
    }

    deinit { registration.finish() }
}

private func systemAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
}

private func systemDevicesChanged(
    _ object: AudioObjectID, _ addressCount: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>, _ token: UnsafeMutableRawPointer?
) -> OSStatus {
    DeviceEventRegistration.receiveCallback(for: UInt(bitPattern: token))
    return noErr
}

private final class DeliveryGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var deliveringThreads: [UInt: [pthread_t]] = [:]
    private var joinedTokens: [pthread_t: UInt] = [:]

    func deliver(for token: UInt, _ delivery: () -> Void) {
        let thread = pthread_self()
        update { deliveringThreads[token, default: []].append(thread) }
        delivery()
        update {
            var threads = deliveringThreads[token] ?? []
            if let index = threads.lastIndex(of: thread) { threads.remove(at: index) }
            deliveringThreads[token] = threads.isEmpty ? nil : threads
        }
    }

    func joinDeliveries<Closed>(for token: UInt, afterClosing close: () -> Closed) -> Closed {
        let thread = pthread_self()
        update { joinedTokens[thread] = token }
        let closed = close()
        condition.lock()
        while mustWait(thread, for: token) { condition.wait() }
        joinedTokens[thread] = nil
        condition.unlock()
        return closed
    }

    private func update(_ change: () -> Void) {
        condition.lock()
        change()
        condition.broadcast()
        condition.unlock()
    }

    private func mustWait(_ thread: pthread_t, for token: UInt) -> Bool {
        (deliveringThreads[token] ?? []).contains { deliverer in
            deliverer != thread && !isWaiting(deliverer, on: thread)
        }
    }

    private func isWaiting(_ waiter: pthread_t, on thread: pthread_t) -> Bool {
        var visited: Set<pthread_t> = []
        var pending = [waiter]
        while let next = pending.popLast() {
            guard visited.insert(next).inserted, let token = joinedTokens[next] else { continue }
            let blockers = deliveringThreads[token] ?? []
            if blockers.contains(thread) { return true }
            pending += blockers
        }
        return false
    }
}

final class DeviceEventRegistration: Sendable {
    private struct Entry {
        weak var registration: DeviceEventRegistration?
    }

    private struct Registry {
        var lastToken: UInt = 0
        var entries: [UInt: Entry] = [:]
    }

    private struct Subscription {
        var recipient: AudioDeviceEventRecipient?
        var isInstalled = false
    }

    private static let registry = Mutex(Registry())
    private static let gate = DeliveryGate()

    private let token: UInt
    private let source: DeviceListSource
    private let subscription: Mutex<Subscription>
    private let ended: @Sendable () -> Void
    private let known: Mutex<[AudioDevice]>

    init(
        source: DeviceListSource, recipient: @escaping AudioDeviceEventRecipient,
        ended: @escaping @Sendable () -> Void
    ) {
        self.token = DeviceEventRegistration.registry.withLock { registry in
            registry.lastToken += 1
            return registry.lastToken
        }
        self.source = source
        self.subscription = Mutex(Subscription(recipient: recipient))
        self.ended = ended
        self.known = Mutex(source.devices())
    }

    static func receiveCallback(for token: UInt) {
        let registration = registry.withLock { $0.entries[token]?.registration }
        registration?.handleCallback()
    }

    func install() -> Bool {
        Self.registry.withLock { $0.entries[token] = Entry(registration: self) }
        let status = source.addListener(token)
        subscription.withLock { $0.isInstalled = status == noErr }
        if status != noErr {
            log.error("device listener outcome=not-added status=\(status, privacy: .public)")
        }
        return status == noErr
    }

    func holdDelivery(of event: AudioDeviceEvent) -> (@Sendable () -> Void)? {
        var sampled: AudioDeviceEventHandler?
        whileSubscribed { recipient in sampled = recipient() }
        guard let handler = sampled else { return nil }
        return { [self] in whileSubscribed { _ in handler(event) } }
    }

    func finish() {
        let retired = Self.gate.joinDeliveries(for: token, afterClosing: closeSubscription)
        if retired != nil { ended() }
    }

    private func closeSubscription() -> AudioDeviceEventRecipient? {
        let closed = subscription.withLock { subscription in
            let closed = subscription
            subscription.recipient = nil
            return closed
        }
        guard let retired = closed.recipient else { return nil }
        Self.registry.withLock { $0.entries[token] = nil }
        if closed.isInstalled {
            let status = source.removeListener(token)
            if status != noErr {
                log.error("device listener outcome=not-removed status=\(status, privacy: .public)")
            }
        }
        return retired
    }

    private func handleCallback() {
        whileSubscribed { recipient in
            let handler = recipient()
            let now = source.devices()
            let previous = known.withLock { known in
                let previous = known
                known = now
                return previous
            }
            handler?(AppleAudioInput.deviceEvent(previous: previous, current: now))
        }
    }

    private func whileSubscribed(_ deliver: (AudioDeviceEventRecipient) -> Void) {
        Self.gate.deliver(for: token) {
            guard let recipient = subscription.withLock({ $0.recipient }) else { return }
            deliver(recipient)
        }
    }
}
