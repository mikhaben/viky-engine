import AVFoundation

public enum MicrophoneAuthorization {
    public static func status() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func request() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }
}
