import AVFoundation
import CoreAudio

public struct MicrophoneDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let modelID: String

    public init(id: String, name: String, modelID: String) {
        self.id = id
        self.name = name
        self.modelID = modelID
    }
}

@MainActor
public enum MicrophoneCatalog {
    public enum Resolution: Sendable, Equatable {
        case exact
        case modelRebind
        case pinnedMicrophoneMissing
        case noPinnedMicrophone
    }

    private static var cached: [AVCaptureDevice]?
    private static var observersInstalled = false

    static var devices: [AVCaptureDevice] {
        installObserversIfNeeded()
        if let cached { return cached.filter { !isCutOff($0) } }
        let discovered = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified
        ).devices
        cached = discovered
        return discovered.filter { !isCutOff($0) }
    }

    private static func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @MainActor in cached = nil }
            }
        }
    }

    public static func device(
        for id: String?, modelID: String?, resolved: (Resolution) -> Void = { _ in }
    ) -> AVCaptureDevice? {
        let discovered = devices
        if let id, !id.isEmpty {
            if let exact = discovered.first(where: { $0.uniqueID == id }) {
                resolved(.exact)
                return exact
            }
            if let modelID, !modelID.isEmpty, let rebind = discovered.first(where: { $0.modelID == modelID }) {
                resolved(.modelRebind)
                return rebind
            }
            resolved(.pinnedMicrophoneMissing)
        } else {
            resolved(.noPinnedMicrophone)
        }
        guard let systemDefault = AVCaptureDevice.default(for: .audio), isCutOff(systemDefault) else {
            return AVCaptureDevice.default(for: .audio)
        }
        guard let replacement = workingMicrophoneUID() else { return nil }
        return discovered.first { $0.uniqueID == replacement }
    }

    public nonisolated static func workingMicrophoneUID() -> String? {
        (try? AppleAudioInput().resolveInputDevice(.systemDefault))?.uid
    }

    public static func isCutOff(_ device: AVCaptureDevice) -> Bool {
        device.uniqueID == BuiltInMicrophone.uid && BuiltInMicrophone.isBehindClosedLid
    }

    public nonisolated static func isBluetooth(uniqueID: String) -> Bool {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var uid = uniqueID as CFString
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let translated = withUnsafeMutablePointer(to: &uid) { uidPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &deviceID)
        }
        guard translated == noErr, deviceID != kAudioObjectUnknown else { return false }

        address.mSelector = kAudioDevicePropertyTransportType
        size = UInt32(MemoryLayout<UInt32>.size)
        var transport: UInt32 = 0
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}
