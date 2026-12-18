import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// A notification token whose lifetime is protected by the owning audio state.
struct ObserverToken: @unchecked Sendable {
    let raw: any NSObjectProtocol
}

/// Installs the shared configuration-change observer used by the plain input, plain output, and
/// duplex graph. The owner still decides what a notification means.
func makeConfigObserver(
    for engine: AVAudioEngine,
    handler: @escaping @Sendable (ObjectIdentifier) -> Void
) -> ObserverToken {
    let engineID = ObjectIdentifier(engine)
    let queue = OperationQueue()
    queue.name = "com.mikeben.viky-engine.audio-configuration"
    queue.maxConcurrentOperationCount = 1
    let raw = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange,
        object: engine,
        queue: queue
    ) { @Sendable _ in
        handler(engineID)
    }
    return ObserverToken(raw: raw)
}

/// Pins an audio unit to one HAL device and returns CoreAudio's status for the caller's error
/// message. Each graph keeps its own module and failure wording.
func pinAudioDevice(_ unit: AudioUnit, deviceID: AudioDeviceID, element: AudioUnitElement = 0) -> OSStatus {
    var pinned = deviceID
    return AudioUnitSetProperty(
        unit,
        kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global,
        element,
        &pinned,
        UInt32(MemoryLayout<AudioDeviceID>.size))
}
