import CoreAudio
import Foundation
import Synchronization
import VikyEngineCore

/// CoreAudio's view of the devices attached right now.
///
/// Deliberately the HAL and not `AVCaptureDevice.DiscoverySession` (viky-voice's route): the
/// audio graphs here are pinned by `AudioDeviceID`, and only the HAL hands those out. Reading
/// these properties needs no microphone grant and never prompts, which keeps ``devices(scope:)``
/// callable from a settings screen — and from a test.
///
struct AudioDeviceCatalogSnapshot: Sendable, Equatable {
    let input: [AudioDevice]
    let output: [AudioDevice]
}

enum AudioDeviceCatalog {
    enum Scope {
        case input
        case output

        var streamScope: AudioObjectPropertyScope {
            switch self {
            case .input: return kAudioObjectPropertyScopeInput
            case .output: return kAudioObjectPropertyScopeOutput
            }
        }

        var module: ModuleKind {
            switch self {
            case .input: return .audioInput
            case .output: return .audioOutput
            }
        }
    }

    /// Every device that currently has at least one stream in the requested direction.
    ///
    /// Only the device-list read can throw. A single device that will not report its UID is
    /// skipped, because one confused device is not a reason to hand back nothing.
    static func devices(scope: Scope = .input) throws(EngineFailure) -> [AudioDevice] {
        try deviceIDs(scope: scope).compactMap { id in
            guard hasStreams(id, scope: scope), let uid = string(id, kAudioDevicePropertyDeviceUID),
                scope == .output || !BuiltInMicrophone.isCutOff(uid)
            else { return nil }
            return AudioDevice(
                id: uid,
                name: string(id, kAudioObjectPropertyName) ?? uid,
                modelID: string(id, kAudioDevicePropertyModelUID))
        }
    }

    static func inputDeviceUID(_ id: AudioDeviceID) -> String? {
        guard hasStreams(id, scope: .input) else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }

    /// The HAL identifier for a device UID, or `nil` when that device is not present.
    ///
    /// A linear scan rather than `kAudioHardwarePropertyTranslateUIDToDevice`: it reuses the
    /// property reads above instead of adding a qualifier-passing path of its own, and it runs at
    /// most once per graph build over a list that is a handful of entries long.
    static func audioDeviceID(forUID uid: String, scope: Scope = .input) -> AudioDeviceID? {
        guard let ids = try? deviceIDs(scope: scope) else { return nil }
        return ids.first { string($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    /// Resolves an explicit device by UID, then by model id when a device reappears under a new UID.
    /// A `nil` scope preserves the input path's unfiltered exact-UID lookup; a scope filters the
    /// exact match through that direction before returning its HAL id.
    static func resolve(_ selection: AudioDeviceSelection, scope: Scope?) -> AudioDeviceID? {
        guard case .device(let uid, let modelID) = selection else { return nil }
        if scope == nil, !BuiltInMicrophone.isCutOff(uid), let exact = audioDeviceID(forUID: uid) { return exact }

        let effectiveScope = scope ?? .input
        guard let devices = try? devices(scope: effectiveScope) else { return nil }
        if let exact = devices.first(where: { $0.id == uid }) {
            return audioDeviceID(forUID: exact.id, scope: effectiveScope)
        }
        guard let modelID, !modelID.isEmpty,
            let rebound = devices.first(where: { $0.modelID == modelID })
        else { return nil }
        return audioDeviceID(forUID: rebound.id, scope: effectiveScope)
    }

    static func resolvedInput(for selection: AudioDeviceSelection) throws(EngineFailure) -> ResolvedInputDevice? {
        try resolvedInput(
            for: selection, devices: devices(),
            defaultUID: defaultInputDeviceID().flatMap { InputDeviceReader.coreAudio.usedUID($0) },
            isCutOff: BuiltInMicrophone.isCutOff)
    }

    static func resolvedInput(
        for selection: AudioDeviceSelection, devices: [AudioDevice], defaultUID: String?,
        isCutOff: (String) -> Bool
    ) throws(EngineFailure) -> ResolvedInputDevice? {
        let device = resolvedInput(for: selection, devices: devices, defaultUID: defaultUID)
        if let device, isCutOff(device.uid) { throw BuiltInMicrophone.lidClosedFailure }
        return device
    }

    static func resolvedInput(
        for selection: AudioDeviceSelection, devices: [AudioDevice], defaultUID: String?
    ) -> ResolvedInputDevice? {
        if case .device(let uid, let modelID) = selection {
            if devices.contains(where: { $0.id == uid }) {
                return ResolvedInputDevice(uid: uid, selection: selection, match: .exact)
            }
            if let modelID, !modelID.isEmpty, let rebound = devices.first(where: { $0.modelID == modelID }) {
                return ResolvedInputDevice(uid: rebound.id, selection: selection, match: .sameModel)
            }
        }
        return defaultUID.map { ResolvedInputDevice(uid: $0, selection: selection, match: .systemDefault) }
    }

    static func isInputStillBound(
        _ id: AudioDeviceID, uid: String?, selection: AudioDeviceSelection, devices: InputDeviceReader = .coreAudio,
        wiredInputs: @escaping @Sendable () -> [AudioDeviceID] = AudioDeviceCatalog.wiredInputIDs
    ) -> Bool {
        guard let uid, devices.inputUID(id) == uid else { return false }
        let cachedLid = Mutex<Bool?>(nil)
        let isCutOff: @Sendable (String) -> Bool = { candidate in
            guard candidate == BuiltInMicrophone.uid else { return devices.isCutOff(candidate) }
            return cachedLid.withLock { cached in
                if let cached { return cached }
                let value = devices.isCutOff(candidate)
                cached = value
                return value
            }
        }
        let idKind = devices.kind(id)
        let lookupReader = InputDeviceReader(
            inputUID: { $0 == id ? uid : devices.inputUID($0) },
            deviceID: devices.deviceID,
            defaultInputID: devices.defaultInputID,
            kind: { $0 == id ? idKind : devices.kind($0) },
            isBluetooth: devices.isBluetooth,
            isCutOff: isCutOff)
        let cachedDefault = Mutex<AudioDeviceID??>(nil)
        let defaultInputID: @Sendable () -> AudioDeviceID? = {
            cachedDefault.withLock { cached in
                if let cached { return cached }
                let value: AudioDeviceID?
                if let rawDefault = devices.rawDefaultInputID {
                    let systemDefault = rawDefault()
                    value =
                        (try? BuiltInMicrophone.replacement(
                            for: systemDefault, devices: lookupReader, wiredInputs: wiredInputs)) ?? systemDefault
                } else {
                    value = devices.defaultInputID()
                }
                cached = .some(value)
                return value
            }
        }
        let scoped = InputDeviceReader(
            inputUID: lookupReader.inputUID,
            deviceID: lookupReader.deviceID,
            defaultInputID: defaultInputID,
            kind: lookupReader.kind,
            isBluetooth: lookupReader.isBluetooth,
            isCutOff: isCutOff)
        guard scoped.replacement(for: id) == nil else { return false }
        return selection != .systemDefault || scoped.defaultInputID() == id
    }

    static func inputKind(_ id: AudioDeviceID) -> InputDeviceKind {
        guard uint32(id, kAudioObjectPropertyClass) == kAudioAggregateDeviceClassID else { return .device }
        guard let members = objectIDs(id, kAudioAggregateDevicePropertyActiveSubDeviceList),
            let taps = objectIDs(id, kAudioAggregateDevicePropertySubTapList)
        else { return .unverifiedAggregate }
        return aggregateKind(
            memberUIDs: members.map { string($0, kAudioDevicePropertyDeviceUID) }, tapCount: taps.count,
            inputStreamCount: { uid in audioDeviceID(forUID: uid).flatMap { streamCount($0, scope: .input) } })
    }

    static func aggregateKind(
        memberUIDs: [String?], tapCount: Int, inputStreamCount: (_ uid: String) -> Int?
    ) -> InputDeviceKind {
        guard tapCount == 0 else { return .unverifiedAggregate }
        var inputUIDs: [String] = []
        for memberUID in memberUIDs {
            guard let memberUID, let streams = inputStreamCount(memberUID) else { return .unverifiedAggregate }
            if streams > 0 { inputUIDs.append(memberUID) }
        }
        guard inputUIDs.count == 1 else { return .unverifiedAggregate }
        return .aggregate(soleInputUID: inputUIDs[0])
    }

    // MARK: - Property reads

    private static func deviceIDs(scope: Scope) throws(EngineFailure) -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size)
        guard status == noErr else { throw failure("devices", status, module: scope.module) }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.stride
        guard count > 0 else { return [] }

        var ids = [AudioDeviceID](repeating: 0, count: count)
        status = ids.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return kAudio_ParamError }
            return AudioObjectGetPropertyData(system, &address, 0, nil, &size, base)
        }
        guard status == noErr else { throw failure("devices", status, module: scope.module) }
        return ids
    }

    /// A device with no streams in the requested scope cannot provide that direction.
    private static func hasStreams(_ object: AudioObjectID, scope: Scope) -> Bool {
        (streamCount(object, scope: scope) ?? 0) > 0
    }

    private static func streamCount(_ object: AudioObjectID, scope: Scope) -> Int? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope.streamScope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else {
            return nil
        }
        return Int(size) / MemoryLayout<AudioStreamID>.stride
    }

    private static func objectIDs(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID]?
    {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var ids = [AudioObjectID](
            repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride))
    }

    static func defaultInputDeviceID() -> AudioDeviceID? {
        let defaultID = systemDefaultInputID()
        return (try? BuiltInMicrophone.replacement(for: defaultID)) ?? defaultID
    }

    static func inputToPin(
        _ selection: AudioDeviceSelection, route: TimestampedInputRoute? = nil, scope: Scope? = nil
    ) throws(EngineFailure) -> AudioDeviceID? {
        if let authorized = try route?.deviceToPin(for: selection) { return authorized }
        if let chosen = resolve(selection, scope: scope) { return chosen }
        return try BuiltInMicrophone.replacement(for: systemDefaultInputID())
    }

    static func wiredInputIDs() -> [AudioDeviceID] {
        ((try? deviceIDs(scope: .input)) ?? []).filter {
            hasStreams($0, scope: .input) && isWiredTransport(transportType($0))
        }
    }

    static func isWiredTransport(_ transport: UInt32?) -> Bool {
        [
            kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
            kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypeDisplayPort,
            kAudioDeviceTransportTypeHDMI,
        ].contains(transport)
    }

    /// The system default input device, or `nil` when the read fails or there is none.
    static func systemDefaultInputID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var id = AudioDeviceID(kAudioObjectUnknown)
        guard
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
            id != kAudioObjectUnknown
        else { return nil }
        return id
    }

    /// Whether the device reaches the Mac over Bluetooth (classic or LE). Only the device itself is
    /// read: an aggregate reports its own transport and counts as not Bluetooth. A failed read
    /// answers `false`.
    static func isBluetooth(_ id: AudioDeviceID) -> Bool {
        isBluetoothTransport(transportType(id))
    }

    static func isBluetoothTransport(_ transport: UInt32?) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func transportType(_ id: AudioDeviceID) -> UInt32? {
        uint32(id, kAudioDevicePropertyTransportType)
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var value: UInt32 = 0
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func string(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        // CoreAudio hands back a +1 CFStringRef for these; `takeRetainedValue` consumes that
        // reference rather than leaking one string per enumeration.
        return value.takeRetainedValue() as String
    }

    private static func failure(_ selector: String, _ status: OSStatus, module: ModuleKind) -> EngineFailure {
        EngineFailure(
            module: module,
            kind: .recoverable,
            code: "coreaudio-\(selector)",
            message: "CoreAudio refused to read \(selector) (OSStatus \(status))")
    }
}
