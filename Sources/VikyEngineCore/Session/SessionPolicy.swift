import Foundation

/// Every turn tunable in one value, so a consuming app can expose them as controls rather than
/// inherit hardcoded taste calls. Defaults carry their receipt in the doc comment.
public struct SessionPolicy: Sendable, Equatable, Codable {
    /// Peak level a take must clear to be transcribed at all.
    ///
    /// Receipt: viky-voice's shipped silence gate. Below this, Whisper reliably hallucinates
    /// ("Thank you." on near-silent audio), so the take is cancelled rather than transcribed.
    public var silenceFloorDBFS: Float = -45

    /// Shortest take worth transcribing, in seconds.
    ///
    /// Receipt: viky-voice's shipped pipeline gate. Anything shorter is a hotkey misfire.
    public var minTakeSeconds: Double = 0.3

    /// Ceiling on a single take, in seconds.
    ///
    /// No production receipt — deliberately generous so legitimate use cannot hit it, and
    /// overridable. When it does fire, the failure names the limit, the value, and the ask.
    public var maxTakeSeconds: Double = 300

    /// Ceiling on how long STT may run after capture stops, in seconds.
    ///
    /// No production receipt — same reasoning and same failure contract as ``maxTakeSeconds``.
    public var sttTimeoutSeconds: Double = 120

    /// Seconds of audio each ``sttTimeoutSeconds`` covers; `0` keeps the watchdog flat.
    ///
    /// A long take is split into parts that each need their own round trip, so one flat budget
    /// that fits a short dictation undercuts a long one. With a span set, the watchdog grows by one
    /// ``sttTimeoutSeconds`` per started span of audio — see ``sttTimeoutSeconds(forAudioSeconds:)``.
    /// Default 0: no consumer's watchdog changes until it opts in.
    public var sttTimeoutAudioSpanSeconds: Double = 0

    /// Minimum spacing between `audio.level` events, in seconds (throttles the meter feed).
    public var levelEventInterval: Double = 0.2

    /// Maximum number of `speak` requests queued behind the one currently playing. Receipt:
    /// viky-voice's shipped cap (`VoicePlayback.swift:79`).
    public var speechQueueLimit: Int = 16

    /// When true, spoken text is sanitized (markdown → plain, smart-punctuation normalized) before
    /// synthesis. Default false.
    public var sanitizeSpokenText: Bool = false

    /// When true, the audio of each completed turn is retained (one turn at a time) so a consumer
    /// can fetch it via `EngineSession.takeAudio(for:)`. Default false — retention doubles the peak
    /// audio memory (the live take plus the retained previous one), so it is opt-in.
    public var retainTakeAudio: Bool = false

    /// Seconds between `turn.progress` stall reports while a turn is transcribing (wall-clock).
    /// `0` disables stall reporting. Default 0.
    public var stallReportSeconds: Double = 0

    public init() {}

    /// The STT watchdog for a take of `audio` seconds: ``sttTimeoutSeconds`` once per started
    /// ``sttTimeoutAudioSpanSeconds`` of audio, and never less than once — or the flat
    /// ``sttTimeoutSeconds`` when no span is set.
    public func sttTimeoutSeconds(forAudioSeconds audio: Double) -> Double {
        guard sttTimeoutAudioSpanSeconds > 0 else { return sttTimeoutSeconds }
        return sttTimeoutSeconds * max(1, (audio / sttTimeoutAudioSpanSeconds).rounded(.up))
    }
}

extension SessionPolicy {
    /// Renders the shared rejection text used by the in-process session and the socket preflight.
    package static func rejectionMessage(for violation: (name: String, value: Double, allowed: String)) -> String {
        "session.configure rejected: \(violation.name)=\(violation.value), allowed \(violation.allowed)"
    }

    private enum CodingKeys: String, CodingKey {
        case silenceFloorDBFS, minTakeSeconds, maxTakeSeconds
        case sttTimeoutSeconds, sttTimeoutAudioSpanSeconds, levelEventInterval, speechQueueLimit, sanitizeSpokenText
        case retainTakeAudio, stallReportSeconds
    }

    // Hand-written: a `session.configure` payload from a newer or older consumer will be missing
    // keys, and a missing key must fall back to the default rather than throw. `encode(to:)` stays
    // synthesized — it always writes every key.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SessionPolicy()
        self.init()
        silenceFloorDBFS =
            try container.decodeIfPresent(Float.self, forKey: .silenceFloorDBFS)
            ?? defaults.silenceFloorDBFS
        minTakeSeconds =
            try container.decodeIfPresent(Double.self, forKey: .minTakeSeconds)
            ?? defaults.minTakeSeconds
        maxTakeSeconds =
            try container.decodeIfPresent(Double.self, forKey: .maxTakeSeconds)
            ?? defaults.maxTakeSeconds
        sttTimeoutSeconds =
            try container.decodeIfPresent(Double.self, forKey: .sttTimeoutSeconds)
            ?? defaults.sttTimeoutSeconds
        sttTimeoutAudioSpanSeconds =
            try container.decodeIfPresent(Double.self, forKey: .sttTimeoutAudioSpanSeconds)
            ?? defaults.sttTimeoutAudioSpanSeconds
        levelEventInterval =
            try container.decodeIfPresent(Double.self, forKey: .levelEventInterval)
            ?? defaults.levelEventInterval
        speechQueueLimit =
            try container.decodeIfPresent(Int.self, forKey: .speechQueueLimit)
            ?? defaults.speechQueueLimit
        sanitizeSpokenText =
            try container.decodeIfPresent(Bool.self, forKey: .sanitizeSpokenText)
            ?? defaults.sanitizeSpokenText
        retainTakeAudio =
            try container.decodeIfPresent(Bool.self, forKey: .retainTakeAudio)
            ?? defaults.retainTakeAudio
        stallReportSeconds =
            try container.decodeIfPresent(Double.self, forKey: .stallReportSeconds)
            ?? defaults.stallReportSeconds
    }

    package func invalidField() -> (name: String, value: Double, allowed: String)? {
        guard speechQueueLimit >= 1 else {
            return (CodingKeys.speechQueueLimit.stringValue, Double(speechQueueLimit), ">= 1")
        }

        let secondFields: [(CodingKeys, Double)] = [
            (.minTakeSeconds, minTakeSeconds),
            (.maxTakeSeconds, maxTakeSeconds),
            (.sttTimeoutSeconds, sttTimeoutSeconds),
            (.sttTimeoutAudioSpanSeconds, sttTimeoutAudioSpanSeconds),
            (.levelEventInterval, levelEventInterval),
            (.stallReportSeconds, stallReportSeconds),
        ]
        for (key, value) in secondFields {
            guard value.isFinite, value >= 0, value <= 86_400 else {
                return (key.stringValue, value, "0...86400 finite seconds")
            }
        }

        let floor = Double(silenceFloorDBFS)
        guard floor.isFinite else {
            return (CodingKeys.silenceFloorDBFS.stringValue, floor, "finite dBFS")
        }
        return nil
    }
}
