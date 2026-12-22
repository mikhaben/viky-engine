import AudioToolbox
import CoreAudio
import Synchronization
import VikyEngineCore

enum InputDeviceKind: Sendable, Equatable {
    case device
    case aggregate(soleInputUID: String)
    case unverifiedAggregate
}

struct InputDeviceReader: Sendable {
    let inputUID: @Sendable (AudioDeviceID) -> String?
    let deviceID: @Sendable (_ uid: String) -> AudioDeviceID?
    let defaultInputID: @Sendable () -> AudioDeviceID?
    let kind: @Sendable (AudioDeviceID) -> InputDeviceKind
    let isBluetooth: @Sendable (AudioDeviceID) -> Bool
    var isCutOff: @Sendable (_ uid: String) -> Bool = { _ in false }
    var rawDefaultInputID: (@Sendable () -> AudioDeviceID?)? = nil

    static let coreAudio = InputDeviceReader(
        inputUID: { AudioDeviceCatalog.inputDeviceUID($0) },
        deviceID: { AudioDeviceCatalog.audioDeviceID(forUID: $0) },
        defaultInputID: { AudioDeviceCatalog.defaultInputDeviceID() },
        kind: { AudioDeviceCatalog.inputKind($0) },
        isBluetooth: { AudioDeviceCatalog.isBluetooth($0) },
        isCutOff: { BuiltInMicrophone.isCutOff($0) },
        rawDefaultInputID: { AudioDeviceCatalog.systemDefaultInputID() })

    func microphoneUID(_ id: AudioDeviceID) -> String? {
        if case .aggregate(let soleInputUID) = kind(id) { return soleInputUID }
        return inputUID(id)
    }

    func usedUID(_ id: AudioDeviceID) -> String? {
        let microphoneUID = microphoneUID(id)
        return microphoneUID.map(isCutOff) == true ? microphoneUID : inputUID(id)
    }

    func replacement(for id: AudioDeviceID?) -> (id: AudioDeviceID, uid: String)? {
        guard let uid = id.flatMap(microphoneUID), isCutOff(uid), let otherID = defaultInputID(),
            microphoneUID(otherID).map(isCutOff) == false, let otherUID = inputUID(otherID)
        else { return nil }
        return (otherID, otherUID)
    }
}

struct InputUnit {
    let isVoiceProcessing: Bool
    let readDevice: (_ element: AudioUnitElement) -> (id: AudioDeviceID, status: OSStatus)
    let pinDevice: (AudioDeviceID, _ element: AudioUnitElement) -> OSStatus

    private var inputDeviceElement: AudioUnitElement { isVoiceProcessing ? 1 : 0 }

    func device() throws(EngineFailure) -> AudioDeviceID {
        let bound = readDevice(inputDeviceElement)
        guard bound.status == noErr else {
            throw Self.failure(
                "could not read the capture device bound to the input unit (OSStatus \(bound.status))")
        }
        return bound.id
    }

    func pin(to deviceID: AudioDeviceID) throws(EngineFailure) {
        let status = pinDevice(deviceID, inputDeviceElement)
        guard status == noErr else {
            throw Self.failure("could not pin capture to device \(deviceID) (OSStatus \(status))")
        }
    }

    private static func failure(_ message: String) -> EngineFailure {
        EngineFailure(
            module: .audioInput, kind: .recoverable, code: "coreaudio-current-device", message: message)
    }
}

extension InputUnit {
    init(_ unit: AudioUnit, isVoiceProcessing: Bool) {
        self.init(
            isVoiceProcessing: isVoiceProcessing,
            readDevice: { element in
                var deviceID: AudioDeviceID = 0
                var size = UInt32(MemoryLayout<AudioDeviceID>.size)
                let status = AudioUnitGetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, element, &deviceID,
                    &size)
                return (deviceID, status)
            },
            pinDevice: { pinAudioDevice(unit, deviceID: $0, element: $1) })
    }
}

private final class BoundInputUnit: Sendable {
    private enum State {
        case opening(AudioDeviceID)
        case running(AudioDeviceID, InputUnitBinding.DeviceReader)
        case invalid
    }

    private let state: Mutex<State>

    init(_ id: AudioDeviceID) { state = Mutex(.opening(id)) }

    func start(on id: AudioDeviceID, reading read: @escaping InputUnitBinding.DeviceReader) {
        state.withLock { $0 = .running(id, read) }
    }

    func invalidate() { state.withLock { $0 = .invalid } }

    func matches(
        sourceID: AudioDeviceID, uid: String?, selection: AudioDeviceSelection, devices: InputDeviceReader
    ) -> Bool {
        state.withLock { state in
            func matchesSource(_ id: AudioDeviceID) -> Bool {
                AudioDeviceCatalog.isInputStillBound(sourceID, uid: uid, selection: selection, devices: devices)
                    && (id == sourceID || devices.kind(id) == uid.map(InputDeviceKind.aggregate))
            }
            switch state {
            case .opening(let id):
                return matchesSource(id)
            case .running(let id, let read):
                guard (try? read()) == id, matchesSource(id) else {
                    state = .invalid
                    return false
                }
                return true
            case .invalid:
                return false
            }
        }
    }
}

struct InputUnitBinding: Sendable {
    typealias DeviceReader = @Sendable () throws(EngineFailure) -> AudioDeviceID

    let deviceID: AudioDeviceID
    let deviceUID: String?
    let pinnedID: AudioDeviceID?
    let devices: InputDeviceReader
    let isStillBound: @Sendable () -> Bool

    let needsVoiceProcessing: Bool
    private let unitBinding: BoundInputUnit

    static func bind(
        _ unit: InputUnit, pinning requestedID: AudioDeviceID?, selection: AudioDeviceSelection,
        timestamped: TimestampedInputRoute?, devices: InputDeviceReader = .coreAudio
    ) throws(EngineFailure) -> InputUnitBinding {
        if let requestedID { try unit.pin(to: requestedID) }
        var pinnedID = requestedID
        var boundID = try unit.device()
        if let timestamped, selection == .systemDefault, let defaultID = devices.defaultInputID(),
            defaultID != boundID, let defaultUID = devices.inputUID(defaultID), timestamped.authorizes(defaultUID),
            ![.device, .aggregate(soleInputUID: defaultUID)].contains(devices.kind(boundID))
        {
            try unit.pin(to: defaultID)
            pinnedID = defaultID
            boundID = try unit.device()
        }

        let source = try captureSource(of: boundID, timestamped: timestamped, devices: devices)
        if devices.microphoneUID(boundID).map(devices.isCutOff) == true { throw BuiltInMicrophone.lidClosedFailure }
        let unitBinding = BoundInputUnit(boundID)
        return InputUnitBinding(
            deviceID: source.id, deviceUID: source.uid, pinnedID: pinnedID, devices: devices,
            isStillBound: {
                unitBinding.matches(
                    sourceID: source.id, uid: source.uid, selection: selection, devices: devices)
            },
            needsVoiceProcessing: devices.isBluetooth(pinnedID == nil ? boundID : source.id),
            unitBinding: unitBinding)
    }

    func confirmStarted(_ readDevice: @escaping DeviceReader) throws(EngineFailure) {
        guard let deviceUID else { throw TimestampedInputFailure.unidentifiedDevice }
        let startedID = try readDevice()
        guard startedID == deviceID || devices.kind(startedID) == .aggregate(soleInputUID: deviceUID) else {
            throw TimestampedInputFailure.deviceChanged(
                expected: deviceUID, bound: devices.inputUID(startedID) ?? "\(startedID)")
        }
        unitBinding.start(on: startedID, reading: readDevice)
    }

    func invalidate() { unitBinding.invalidate() }

    private static func captureSource(
        of boundID: AudioDeviceID, timestamped: TimestampedInputRoute?, devices: InputDeviceReader
    ) throws(EngineFailure) -> (id: AudioDeviceID, uid: String?) {
        let boundUID = devices.inputUID(boundID)
        guard let timestamped, let boundUID else { return (boundID, boundUID) }
        let kind = devices.kind(boundID)
        guard kind != .device else { return (boundID, boundUID) }
        guard let expectedUID = timestamped.requiredUID ?? devices.defaultInputID().flatMap(devices.inputUID) else {
            throw TimestampedInputFailure.noInputDevice
        }
        if boundUID == expectedUID { return (boundID, boundUID) }
        guard kind == .aggregate(soleInputUID: expectedUID), let sourceID = devices.deviceID(expectedUID) else {
            throw TimestampedInputFailure.deviceChanged(expected: expectedUID, bound: boundUID)
        }
        return (sourceID, expectedUID)
    }
}
