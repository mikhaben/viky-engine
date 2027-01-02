import AVFoundation
import Synchronization

public struct RecordingMicrophoneSnapshot: Sendable, Equatable {
    public let devices: [MicrophoneDevice]
    public let defaultDeviceID: String?
    public let bluetoothIDs: Set<String>

    public static let empty = Self(devices: [], defaultDeviceID: nil, bluetoothIDs: [])

    public init(devices: [MicrophoneDevice], defaultDeviceID: String?, bluetoothIDs: Set<String>) {
        self.devices = devices
        self.defaultDeviceID = defaultDeviceID
        self.bluetoothIDs = bluetoothIDs
    }

    public func usesBluetooth(pinnedID: String, pinnedModelID: String) -> Bool {
        let resolvedID: String? =
            switch MicrophoneSelectionState.resolve(
                pinnedID: pinnedID,
                pinnedModelID: pinnedModelID,
                devices: devices
            ) {
            case .connected(let device), .rebound(let device):
                device.id
            case .systemDefault, .disconnected:
                defaultDeviceID
            }
        guard let resolvedID else { return false }
        return bluetoothIDs.contains(resolvedID)
    }
}

public enum MicrophoneSelectionState: Equatable, Sendable {
    case systemDefault
    case connected(MicrophoneDevice)
    case rebound(MicrophoneDevice)
    case disconnected(pinnedID: String)

    public static func resolve(
        pinnedID: String,
        pinnedModelID: String,
        devices: [MicrophoneDevice]
    ) -> Self {
        guard !pinnedID.isEmpty else { return .systemDefault }
        if let exact = devices.first(where: { $0.id == pinnedID }) {
            return .connected(exact)
        }
        if !pinnedModelID.isEmpty,
            let rebound = devices.first(where: { $0.modelID == pinnedModelID })
        {
            return .rebound(rebound)
        }
        return .disconnected(pinnedID: pinnedID)
    }
}

public final class RecordingMicrophoneCache: Sendable {
    public typealias Loader = @Sendable () -> RecordingMicrophoneSnapshot
    public typealias Publish = @MainActor @Sendable (RecordingMicrophoneSnapshot) -> Void

    private struct State {
        var cached: RecordingMicrophoneSnapshot?
        var generation: UInt64 = 0
        var observers: [any NSObjectProtocol]?
    }

    private let center: NotificationCenter
    private let loader: Loader
    private let publish: Publish
    private let state = Mutex(State())

    public init(
        center: NotificationCenter = .default, loader: @escaping Loader = RecordingMicrophoneCache.discover,
        publish: @escaping Publish = { _ in }
    ) {
        self.center = center
        self.loader = loader
        self.publish = publish
    }

    deinit {
        state.withLock { current in
            for observer in current.observers ?? [] { center.removeObserver(observer) }
        }
    }

    public func cachedSnapshot() -> RecordingMicrophoneSnapshot? {
        installObserversIfNeeded()
        return state.withLock { $0.cached }
    }

    public func warm() {
        installObserversIfNeeded()
        let needsLoad = state.withLock { $0.cached == nil }
        guard needsLoad else { return }
        Task.detached(priority: .utility) {
            _ = await self.load()
        }
    }

    public func load(forceRefresh: Bool = false) async -> RecordingMicrophoneSnapshot {
        installObserversIfNeeded()
        if !forceRefresh, let cached = state.withLock({ $0.cached }) {
            return cached
        }
        let capturedGeneration = state.withLock { current -> UInt64 in
            if forceRefresh { current.generation &+= 1 }
            return current.generation
        }
        let (snapshot, isCurrent) = await Task.detached(priority: .userInitiated) { [self] in
            let discovered = loader()
            let matches = state.withLock { current -> Bool in
                guard current.generation == capturedGeneration else { return false }
                current.cached = discovered
                return true
            }
            return (discovered, matches)
        }.value
        if isCurrent { await publish(snapshot) }
        return snapshot
    }

    public func forget() {
        state.withLock { current in
            current.generation &+= 1
            current.cached = nil
        }
    }

    private func installObserversIfNeeded() {
        let names: [Notification.Name] = [
            AVCaptureDevice.wasConnectedNotification,
            AVCaptureDevice.wasDisconnectedNotification,
            .macLidMoved,
        ]
        state.withLock { current in
            guard current.observers == nil else { return }
            current.observers = names.map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.state.withLock { $0.cached = nil }
                }
            }
        }
    }

    public static func discover() -> RecordingMicrophoneSnapshot {
        let builtInUID = BuiltInMicrophone.uid
        let lidClosed = BuiltInMicrophone.isBehindClosedLid
        let discovered = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified
        ).devices.filter { !($0.uniqueID == builtInUID && lidClosed) }
        let devices = discovered.map {
            MicrophoneDevice(id: $0.uniqueID, name: $0.localizedName, modelID: $0.modelID)
        }
        let defaultID: String?
        if let systemDefault = AVCaptureDevice.default(for: .audio) {
            if systemDefault.uniqueID == builtInUID && lidClosed {
                defaultID = MicrophoneCatalog.workingMicrophoneUID()
            } else {
                defaultID = systemDefault.uniqueID
            }
        } else {
            defaultID = nil
        }
        var bluetoothIDs: Set<String> = []
        for device in devices where MicrophoneCatalog.isBluetooth(uniqueID: device.id) {
            bluetoothIDs.insert(device.id)
        }
        if let defaultID, MicrophoneCatalog.isBluetooth(uniqueID: defaultID) {
            bluetoothIDs.insert(defaultID)
        }
        return RecordingMicrophoneSnapshot(
            devices: devices,
            defaultDeviceID: defaultID,
            bluetoothIDs: bluetoothIDs
        )
    }
}
