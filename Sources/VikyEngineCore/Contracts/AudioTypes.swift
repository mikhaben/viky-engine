import Foundation

/// An audio device available for capture or playback.
public struct AudioDevice: Codable, Sendable, Equatable, Identifiable {
    /// The device's stable unique identifier (CoreAudio's device UID on Apple platforms).
    public var id: String
    public var name: String
    /// Model identifier, when the platform supplies one. Used to re-bind a re-paired device whose
    /// UID changed but whose model did not.
    public var modelID: String?

    public init(id: String, name: String, modelID: String? = nil) {
        self.id = id
        self.name = name
        self.modelID = modelID
    }
}

/// Which audio device the consumer wants. `modelID` rides along so the resolver can fall back to a
/// model match when the exact UID is gone, before giving up on the system default.
public enum AudioDeviceSelection: Codable, Sendable, Equatable {
    case systemDefault
    case device(uid: String, modelID: String?)
}

/// A change in the available capture hardware, surfaced by ``AudioInput`` so a consumer can react
/// without polling ``AudioInput/devices()``.
///
/// Hand-written flat Codable (the repo's wire style): a `case` discriminator plus the payload keys,
/// so an archived frame survives a decoder that does not know every member. The session forwards it
/// as ``EngineEvent/inputDeviceEvent(_:)``.
public enum AudioDeviceEvent: Sendable, Equatable, Codable {
    /// A device the engine was using (or had selected) disappeared — unplugged, or taken by another
    /// process. Carries the device that was lost so a consumer can tell which one.
    case deviceLost(AudioDevice)
    /// The set of devices changed in some way not described by a single loss — added, renamed, or a
    /// default switch. No payload: re-querying `devices()` is the consumer's next move.
    case devicesChanged
    /// A newer producer's device sub-event. It decodes without breaking the session's forward
    /// compatibility contract, but cannot be re-encoded without its original payload.
    case unknown(type: String)

    private enum CodingKeys: String, CodingKey {
        case discriminator = "case"
        case device
    }

    private enum Discriminator: String, Codable {
        case deviceLost, devicesChanged
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let discriminator = try? container.decode(Discriminator.self, forKey: .discriminator) else {
            self = .unknown(type: (try? container.decode(String.self, forKey: .discriminator)) ?? "unknown")
            return
        }
        switch discriminator {
        case .deviceLost:
            self = .deviceLost(try container.decode(AudioDevice.self, forKey: .device))
        case .devicesChanged:
            self = .devicesChanged
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .deviceLost(let device):
            try container.encode(Discriminator.deviceLost, forKey: .discriminator)
            try container.encode(device, forKey: .device)
        case .devicesChanged:
            try container.encode(Discriminator.devicesChanged, forKey: .discriminator)
        case .unknown(let type):
            throw EncodingError.invalidValue(
                type,
                EncodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "AudioDeviceEvent.unknown(type:) has no retained wire payload"))
        }
    }
}

/// Engine-owned latency stages. Delivery happens in the consumer, so it measures that stage
/// outside the engine's timing schema.
public enum Stage: String, Codable, Sendable, CaseIterable, CodingKeyRepresentable {
    case capture, stt, tts, ttsFirstChunk, playback
}

/// Per-stage durations in milliseconds.
///
/// `Stage` is `CodingKeyRepresentable` so this encodes as a keyed object (`{"stt":350}`) — a plain
/// enum-keyed dictionary would encode as a flat, order-unstable key/value array, which no golden
/// test could pin.
public struct TurnTiming: Codable, Sendable, Equatable {
    public var millis: [Stage: Double] = [:]

    public init() {}
}
