import CoreAudio
import Foundation
import IOKit
import Synchronization
import VikyEngineCore
import os

private let log = Logger(subsystem: "com.mikeben.viky-engine", category: "audio-devices")

public enum BuiltInMicrophone {
    public static let uid = "BuiltInMicrophoneDevice"

    public static let lidClosedFailure = EngineFailure(
        module: .audioInput, kind: .recoverable, code: "input-lid-closed",
        message: "The MacBook’s microphone is off while the lid is closed. Open the lid or choose another microphone.")

    public static var isBehindClosedLid: Bool { LidMonitor.mac.isClosed() }

    public static func observeLid(_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        LidMonitor.mac.observe(onChange)
    }

    static func isCutOff(_ uid: String) -> Bool {
        uid == Self.uid && isBehindClosedLid
    }

    static func replacement(
        for defaultID: AudioDeviceID?, devices: InputDeviceReader = .coreAudio,
        wiredInputs: () -> [AudioDeviceID] = AudioDeviceCatalog.wiredInputIDs
    ) throws(EngineFailure) -> AudioDeviceID? {
        guard let uid = defaultID.flatMap(devices.microphoneUID), devices.isCutOff(uid) else { return nil }
        guard let other = wiredInputs().first(where: { devices.inputUID($0).map(devices.isCutOff) == false })
        else { throw lidClosedFailure }
        return other
    }
}

final class LidMonitor: Sendable {
    private struct Observers {
        var lastID: UInt = 0
        var handlers: [UInt: @Sendable () -> Void] = [:]
        var wasClosed = false
        var isListening = false
    }

    static let mac = LidMonitor(isClosed: { PowerRootDomain.lidIsClosed }, listen: PowerRootDomain.listen)

    let isClosed: @Sendable () -> Bool
    private let listen: @Sendable () -> Bool
    private let observers = Mutex(Observers())

    init(isClosed: @escaping @Sendable () -> Bool, listen: @escaping @Sendable () -> Bool) {
        self.isClosed = isClosed
        self.listen = listen
    }

    func observe(_ onChange: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let id = observers.withLock { observers in
            if !observers.isListening { observers.isListening = listen() }
            if observers.handlers.isEmpty { observers.wasClosed = isClosed() }
            observers.lastID += 1
            observers.handlers[observers.lastID] = onChange
            return observers.lastID
        }
        return { [weak self] in self?.observers.withLock { $0.handlers[id] = nil } }
    }

    func lidMayHaveMoved() {
        let handlers = observers.withLock { observers -> [@Sendable () -> Void] in
            let closed = isClosed()
            guard observers.wasClosed != closed else { return [] }
            observers.wasClosed = closed
            return Array(observers.handlers.values)
        }
        for handler in handlers { handler() }
    }
}

private enum PowerRootDomain {
    private static let rootDomain: io_service_t = IOServiceGetMatchingService(
        kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))

    static var lidIsClosed: Bool {
        let domain = rootDomain
        guard domain != IO_OBJECT_NULL else { return false }
        let state = IORegistryEntryCreateCFProperty(domain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return state?.takeRetainedValue() as? Bool ?? false
    }

    @Sendable static func listen() -> Bool {
        let domain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard domain != IO_OBJECT_NULL, let port = IONotificationPortCreate(kIOMainPortDefault) else {
            log.error("lid listener outcome=not-added reason=no-power-domain")
            return false
        }
        defer { IOObjectRelease(domain) }
        IONotificationPortSetDispatchQueue(port, DispatchQueue(label: "com.mikeben.viky-engine.lid"))
        var interest = io_object_t()
        let status = IOServiceAddInterestNotification(
            port, domain, kIOGeneralInterest,
            { _, _, _, _ in LidMonitor.mac.lidMayHaveMoved() }, nil, &interest)
        guard status == KERN_SUCCESS else {
            log.error("lid listener outcome=not-added status=\(status, privacy: .public)")
            IONotificationPortDestroy(port)
            return false
        }
        return true
    }
}
