import CoreAudio
import Foundation

public enum CaptureCueRoute: Equatable, Sendable {
    case ordinary
    case bluetooth
    case unverified

    public init(inputUID: String?) {
        guard let inputUID else {
            self = .unverified
            return
        }
        var uid = inputUID as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = Self.address(kAudioHardwarePropertyTranslateUIDToDevice)
        let result = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(Self.system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        guard result == noErr, device != kAudioObjectUnknown,
            let transport = Self.property(kAudioDevicePropertyTransportType, of: device),
            transport != kAudioDeviceTransportTypeUnknown
        else {
            self = .unverified
            return
        }
        self = Self.isBluetooth(transport) ? .bluetooth : .ordinary
    }

    public static func bluetoothHeadphonesOutputUID() -> String? {
        guard let device = property(kAudioHardwarePropertyDefaultOutputDevice, of: system),
            device != kAudioObjectUnknown, isBluetooth(property(kAudioDevicePropertyTransportType, of: device))
        else { return nil }
        var address = Self.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
            size > 0, size.isMultiple(of: UInt32(MemoryLayout<AudioStreamID>.stride))
        else { return nil }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.stride)
        let result = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams)
        guard result == noErr, streams.allSatisfy(isHeadphoneStream) else { return nil }
        address = Self.address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        let identifier = uid.takeRetainedValue() as String
        guard !identifier.isEmpty, property(kAudioHardwarePropertyDefaultOutputDevice, of: system) == device
        else { return nil }
        return identifier
    }

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func isBluetooth(_ transport: UInt32?) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func isHeadphoneStream(_ stream: AudioStreamID) -> Bool {
        property(kAudioStreamPropertyTerminalType, of: stream) == kAudioStreamTerminalTypeHeadphones
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func property(_ selector: AudioObjectPropertySelector, of object: AudioObjectID) -> UInt32? {
        var address = Self.address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
}
