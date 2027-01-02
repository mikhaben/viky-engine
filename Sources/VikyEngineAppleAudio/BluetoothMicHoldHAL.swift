import AudioToolbox
import CoreAudio
import Foundation

struct BluetoothMicHoldHAL: BluetoothMicHoldHardware {
    func open(deviceUID: String, requiresSystemDefault: Bool, mayStart: @Sendable () -> Bool)
        -> (any BluetoothMicHoldConnection)?
    {
        guard let route = Route.read(deviceUID: deviceUID, requiresSystemDefault: requiresSystemDefault),
            let outputs = Self.otherOutputs(), mayStart()
        else { return nil }
        let playback = Playback(outputs)
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else { return nil }
        var instance: AudioUnit?
        guard AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance else { return nil }
        var started = false
        defer {
            if !started { AudioComponentInstanceDispose(unit) }
        }

        var inputEnabled: UInt32 = 1
        var outputEnabled: UInt32 = 0
        var device = route.device
        var callback = AURenderCallbackStruct(inputProc: { @Sendable _, _, _, _, _, _ in noErr }, inputProcRefCon: nil)
        guard
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &inputEnabled,
                UInt32(MemoryLayout<UInt32>.size)
            ) == noErr,
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &outputEnabled,
                UInt32(MemoryLayout<UInt32>.size)
            ) == noErr,
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                UInt32(MemoryLayout<AudioObjectID>.size)
            ) == noErr,
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            ) == noErr,
            mayStart(), AudioUnitInitialize(unit) == noErr
        else { return nil }
        guard playback.permitsHold(Self.otherOutputs()),
            Route.read(deviceUID: deviceUID, requiresSystemDefault: requiresSystemDefault) == route, mayStart(),
            AudioOutputUnitStart(unit) == noErr
        else {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            return nil
        }

        started = true
        return Connection(
            unit: unit, deviceUID: deviceUID, requiresSystemDefault: requiresSystemDefault,
            route: route, playback: playback)
    }

    static func inputMatches(
        device: AudioObjectID, requiresSystemDefault: Bool, defaultInput: @autoclosure () -> AudioObjectID?
    ) -> Bool {
        !requiresSystemDefault || defaultInput() == device
    }

    private struct Connection: BluetoothMicHoldConnection {
        let unit: AudioUnit
        let deviceUID: String
        let requiresSystemDefault: Bool
        let route: Route
        let playback: Playback

        func canContinue() -> Bool {
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            let status = AudioUnitGetProperty(
                unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size
            )
            return status == noErr && size == UInt32(MemoryLayout<UInt32>.size) && running != 0
                && playback.permitsHold(otherOutputs())
                && Route.read(deviceUID: deviceUID, requiresSystemDefault: requiresSystemDefault) == route
        }

        func close() {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
    }

    private struct Route: Equatable {
        let device: AudioObjectID
        let output: AudioObjectID
        let systemOutput: AudioObjectID
        let dataSources: [UInt32]

        static func read(deviceUID: String, requiresSystemDefault: Bool) -> Self? {
            guard let device = deviceID(for: deviceUID),
                let transport = readUInt32(kAudioDevicePropertyTransportType, on: device),
                transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
                readUInt32(kAudioDevicePropertyDeviceIsAlive, on: device) == 1,
                let output = readUInt32(kAudioHardwarePropertyDefaultOutputDevice, on: system),
                let systemOutput = readUInt32(kAudioHardwarePropertyDefaultSystemOutputDevice, on: system)
            else { return nil }
            var sourceAddress = address(kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeInput)
            var dataSources: [UInt32] = []
            if AudioObjectHasProperty(device, &sourceAddress) {
                guard let sources = readUInt32s(&sourceAddress, on: device) else { return nil }
                dataSources = sources
            }
            let matchesInput = inputMatches(
                device: device, requiresSystemDefault: requiresSystemDefault,
                defaultInput: readUInt32(kAudioHardwarePropertyDefaultInputDevice, on: system)
            )
            guard matchesInput else { return nil }
            return Self(device: device, output: output, systemOutput: systemOutput, dataSources: dataSources)
        }
    }

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func deviceID(for uniqueID: String) -> AudioObjectID? {
        var uid = uniqueID as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &uid) { uidPointer in
            AudioObjectGetPropertyData(
                system, &property, UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &device
            )
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    final class Playback {
        private var existing: Set<AudioObjectID>

        init(_ outputs: Set<AudioObjectID>) {
            existing = outputs
        }

        func permitsHold(_ outputs: Set<AudioObjectID>?) -> Bool {
            guard let outputs, outputs.isSubset(of: existing) else { return false }
            existing = outputs
            return true
        }
    }

    private static func otherOutputs() -> Set<AudioObjectID>? {
        var property = address(kAudioHardwarePropertyProcessObjectList)
        guard let processes = readUInt32s(&property, on: system) else { return nil }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var active: Set<AudioObjectID> = []
        for process in processes {
            guard let pid = readUInt32(kAudioProcessPropertyPID, on: process) else { return nil }
            if pid == UInt32(selfPID) { continue }
            guard let playing = readUInt32(kAudioProcessPropertyIsRunningOutput, on: process) else { return nil }
            if playing != 0 { active.insert(process) }
        }
        return active
    }

    private static func readUInt32s(
        _ property: inout AudioObjectPropertyAddress, on object: AudioObjectID
    ) -> [UInt32]? {
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<UInt32>.stride)
        guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr,
            size.isMultiple(of: stride)
        else { return nil }
        if size == 0 { return [] }

        let count = Int(size / stride)
        var values = Array(repeating: UInt32(0), count: count)
        let status = values.withUnsafeMutableBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return OSStatus(kAudioHardwareBadPropertySizeError) }
            return AudioObjectGetPropertyData(object, &property, 0, nil, &size, baseAddress)
        }
        guard status == noErr, size.isMultiple(of: stride), Int(size / stride) <= count else { return nil }
        return Array(values.prefix(Int(size / stride)))
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func readUInt32(_ selector: AudioObjectPropertySelector, on object: AudioObjectID) -> UInt32? {
        var property = address(selector)
        var value: UInt32 = 0
        let expectedSize = UInt32(MemoryLayout<UInt32>.size)
        var size = expectedSize
        let status = AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value)
        return status == noErr && size == expectedSize ? value : nil
    }
}
