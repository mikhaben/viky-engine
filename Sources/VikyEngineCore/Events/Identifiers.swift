import Foundation

/// Identifies a turn within one session.
///
/// A session-scoped counter starting at 1, not a UUID: replay tests compare byte-identical event
/// transcripts, which a random identifier would make impossible.
///
/// Encodes as a bare integer (`7`) via the stdlib's `RawRepresentable` conformance.
public struct TurnID: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByIntegerLiteral {
    public var rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }
    public init(integerLiteral value: UInt64) { rawValue = value }
}

/// Identifies one `speak` request. Consumer-chosen, so a caller can correlate its own requests.
///
/// Encodes as a bare string.
public struct TTSRequestID: RawRepresentable, Hashable, Codable, Sendable, ExpressibleByStringLiteral {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }
}

/// Who asked for the turn: a person at the microphone, or a programmatic caller.
public enum TurnOrigin: String, Codable, Sendable { case human, api }

/// Why a turn ended without producing a transcript. Cancellation is never an error.
///
/// - `user`: an explicit cancel command, or session shutdown mid-turn.
/// - `superseded`: a new turn started while this one was still running (swap-not-drain).
/// - `policy`: the take failed the silence floor or the minimum-duration gate.
public enum CancelReason: String, Codable, Sendable { case user, superseded, policy }

/// Why a `speak` request ended. Pairs with `speech.started` exactly once.
public enum SpeechEndReason: Sendable, Equatable, Codable {
    case finished
    case cancelled
    case failed(failure: EngineFailure)
}

extension SpeechEndReason {
    // Hand-written rather than synthesized: synthesis nests every case under its own object
    // (`{"finished":{}}`), which reads badly in a versioned wire format and forces consumers to
    // probe for key presence. A `case` discriminator plus the labeled `failure` payload is flat,
    // self-describing, and stable under `.sortedKeys`.
    private enum CodingKeys: String, CodingKey {
        case discriminator = "case"
        case failure
    }

    private enum Discriminator: String, Codable {
        case finished, cancelled, failed
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Discriminator.self, forKey: .discriminator) {
        case .finished: self = .finished
        case .cancelled: self = .cancelled
        case .failed: self = .failed(failure: try container.decode(EngineFailure.self, forKey: .failure))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .finished:
            try container.encode(Discriminator.finished, forKey: .discriminator)
        case .cancelled:
            try container.encode(Discriminator.cancelled, forKey: .discriminator)
        case .failed(let failure):
            try container.encode(Discriminator.failed, forKey: .discriminator)
            try container.encode(failure, forKey: .failure)
        }
    }
}

/// Why a take was dropped at the capture gate. Attached to `turn.cancelled` only when the drop is
/// a policy decision (`reason == .policy`); a user or superseded cancel carries no verdict.
///
/// Hand-written flat Codable: a `case` discriminator plus the labeled payloads, stable under
/// `.sortedKeys`. `.tooShort` wins when both gates fail, so a take that is both too short and too
/// quiet still reports the duration problem.
public enum PolicyVerdict: Sendable, Equatable, Codable {
    /// The take was shorter than the minimum worth transcribing.
    case tooShort(seconds: Double, minimum: Double)
    /// The take never rose above the silence floor. `peakDBFS` is clamped at `1e-7` (≈ -140 dBFS)
    /// so a perfectly silent take reports a finite, comparable number rather than `-infinity`.
    case tooQuiet(peakDBFS: Double, floorDBFS: Double)

    private enum CodingKeys: String, CodingKey {
        case discriminator = "case"
        case seconds, minimum, peakDBFS, floorDBFS
    }

    private enum Discriminator: String, Codable {
        case tooShort, tooQuiet
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Discriminator.self, forKey: .discriminator) {
        case .tooShort:
            self = .tooShort(
                seconds: try container.decode(Double.self, forKey: .seconds),
                minimum: try container.decode(Double.self, forKey: .minimum)
            )
        case .tooQuiet:
            self = .tooQuiet(
                peakDBFS: try container.decode(Double.self, forKey: .peakDBFS),
                floorDBFS: try container.decode(Double.self, forKey: .floorDBFS)
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .tooShort(let seconds, let minimum):
            try container.encode(Discriminator.tooShort, forKey: .discriminator)
            try container.encode(seconds, forKey: .seconds)
            try container.encode(minimum, forKey: .minimum)
        case .tooQuiet(let peakDBFS, let floorDBFS):
            try container.encode(Discriminator.tooQuiet, forKey: .discriminator)
            try container.encode(peakDBFS, forKey: .peakDBFS)
            try container.encode(floorDBFS, forKey: .floorDBFS)
        }
    }
}
