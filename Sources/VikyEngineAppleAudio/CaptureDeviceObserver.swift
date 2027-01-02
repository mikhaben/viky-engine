import AVFoundation

extension Notification.Name {
    public static let macLidMoved = Notification.Name("viky-engine.mac-lid-moved")
}

@MainActor
public final class CaptureDeviceObserver {
    public typealias OnLoss = @MainActor @Sendable (_ deviceUID: String) -> Void

    private let center: NotificationCenter
    private let tokens: [any NSObjectProtocol]
    private let stopFollowingLid: @Sendable () -> Void

    public init(
        center: NotificationCenter = .default,
        recipient: @escaping @Sendable () -> OnLoss?,
        deviceUID: @escaping @Sendable (Notification) -> String? = { ($0.object as? AVCaptureDevice)?.uniqueID },
        followLid: (@escaping @Sendable () -> Void) -> @Sendable () -> Void = BuiltInMicrophone.observeLid,
        hasMicrophone: @escaping @Sendable () -> Bool = { MicrophoneCatalog.workingMicrophoneUID() != nil },
        onConnect: @escaping @MainActor () -> Void
    ) {
        self.center = center
        tokens = [
            center.addObserver(
                forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil
            ) { notification in
                guard let onLoss = recipient(), let uid = deviceUID(notification) else { return }
                Task { @MainActor in onLoss(uid) }
            },
            center.addObserver(
                forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: nil
            ) { _ in
                Task { @MainActor in onConnect() }
            },
        ]
        stopFollowingLid = followLid {
            Task { @MainActor in
                center.post(name: .macLidMoved, object: nil)
                if hasMicrophone() { onConnect() }
            }
        }
    }

    isolated deinit {
        for token in tokens { center.removeObserver(token) }
        stopFollowingLid()
    }
}
