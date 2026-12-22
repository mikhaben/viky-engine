import CoreAudio
import CoreMedia
import VikyEngineCore

struct DirectCapture: Sendable {
    let beginDelivery: @Sendable () -> Void
    let failure: @Sendable () -> EngineFailure?
    let stopDelivery: @Sendable () -> Void
    let stop: @Sendable () -> Void

    init(
        beginDelivery: @escaping @Sendable () -> Void,
        failure: @escaping @Sendable () -> EngineFailure?,
        stopDelivery: @escaping @Sendable () -> Void = {},
        stop: @escaping @Sendable () -> Void
    ) {
        self.beginDelivery = beginDelivery
        self.failure = failure
        self.stopDelivery = stopDelivery
        self.stop = stop
    }
}

struct DirectInputTarget: Sendable {
    typealias Finder =
        @Sendable (
            _ selection: AudioDeviceSelection, _ meetingCapture: Bool, _ timestamped: TimestampedInputRoute?
        ) throws(EngineFailure) -> DirectInputTarget?
    typealias Opener =
        @Sendable (
            _ tap: CaptureTap, _ onFailure: @escaping @Sendable (EngineFailure) -> Void
        ) throws(EngineFailure) -> DirectCapture

    let deviceID: AudioDeviceID
    let deviceUID: String
    let isStillBound: @Sendable () -> Bool
    let open: Opener
    var defaultInputSource: DeviceListSource = .defaultInput

    static let find = finder(prefersDirectBluetooth: { _ in false })

    static func finder(prefersDirectBluetooth: @escaping @Sendable (String) -> Bool) -> Finder {
        { (selection, meetingCapture, timestamped) throws(EngineFailure) in
            try target(
                for: selection, meetingCapture: meetingCapture, timestamped: timestamped,
                prefersDirectBluetooth: prefersDirectBluetooth)
        }
    }

    private static func target(
        for selection: AudioDeviceSelection, meetingCapture: Bool, timestamped: TimestampedInputRoute?,
        prefersDirectBluetooth: (String) -> Bool
    ) throws(EngineFailure) -> DirectInputTarget? {
        guard !meetingCapture else { return nil }
        let id: AudioDeviceID
        let uid: String
        let notBefore: CMTime?
        if let timestamped {
            guard
                let source = try authorizedTimestamped(
                    for: selection, route: timestamped, prefersDirectBluetooth: prefersDirectBluetooth)
            else { return nil }
            (id, uid, notBefore) = source
        } else {
            guard let pinnedID = AudioDeviceCatalog.resolve(selection, scope: nil),
                let pinnedUID = AudioDeviceCatalog.inputDeviceUID(pinnedID),
                DirectAudioInput.shouldUse(
                    pinnedTransport: AudioDeviceCatalog.transportType(pinnedID),
                    defaultInputTransport: AudioDeviceCatalog.defaultInputDeviceID().flatMap(
                        AudioDeviceCatalog.transportType),
                    meetingCapture: false)
            else { return nil }
            (id, uid) = (pinnedID, pinnedUID)
            notBefore = nil
        }
        return DirectInputTarget(
            deviceID: id,
            deviceUID: uid,
            isStillBound: { AudioDeviceCatalog.isInputStillBound(id, uid: uid, selection: selection) },
            open: { (tap, onFailure) throws(EngineFailure) in
                let capture = try DirectAudioInput(
                    deviceUID: uid, tap: tap, notBefore: notBefore, onFailure: onFailure)
                try capture.start()
                return DirectCapture(
                    beginDelivery: { capture.beginDelivery() },
                    failure: capture.readFailure,
                    stopDelivery: { capture.stopDelivery() },
                    stop: { capture.stop() })
            })
    }

    static func authorizedTimestamped(
        for selection: AudioDeviceSelection, route: TimestampedInputRoute,
        prefersDirectBluetooth: (String) -> Bool, devices: InputDeviceReader = .coreAudio,
        transport: (AudioDeviceID) -> UInt32? = AudioDeviceCatalog.transportType
    ) throws(EngineFailure) -> (id: AudioDeviceID, uid: String, notBefore: CMTime?)? {
        guard !route.replacesMissingPin,
            let id = try route.deviceToPin(for: selection, devices: devices) ?? devices.defaultInputID(),
            let transport = transport(id),
            transport == kAudioDeviceTransportTypeBuiltIn || AudioDeviceCatalog.isBluetoothTransport(transport),
            devices.kind(id) == .device,
            let uid = devices.inputUID(id)
        else { return nil }
        guard !devices.isCutOff(uid) else { throw BuiltInMicrophone.lidClosedFailure }
        let bluetooth = AudioDeviceCatalog.isBluetoothTransport(transport)
        guard !bluetooth || prefersDirectBluetooth(uid) else { return nil }
        if let expected = route.requiredUID, expected != uid {
            throw TimestampedInputFailure.deviceChanged(expected: expected, bound: uid)
        }
        return (id, uid, bluetooth ? route.requestedAt : nil)
    }

    func observeDefault(
        _ selection: AudioDeviceSelection, route: TimestampedInputRoute?, graph: TimestampedInputRoute.Graph?
    ) throws(EngineFailure) -> DefaultInputObservation? {
        guard selection == .systemDefault, let route, let graph else { return nil }
        let observation = route.observeDefaultInput(for: graph, source: defaultInputSource)
        try observation.requireInstallation()
        return observation
    }

    func requireBound() throws(EngineFailure) {
        guard isStillBound() else { throw TimestampedInputFailure.deviceLost(deviceUID) }
    }
}
