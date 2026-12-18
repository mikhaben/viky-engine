import Foundation

public typealias EngineDiagnosticsSink = @Sendable (String) -> Void

/// The capability class a module implements — the meaningful discriminator when something fails.
///
/// `ModuleKind` answers "which capability broke"; ``ModuleID`` answers "which instance".
public enum ModuleKind: String, Codable, Sendable, CaseIterable {
    case audioInput, audioOutput, stt, tts, aec, session
}

/// Names a module *instance* (`"whisperkit"`, `"parakeet"`, `"null-stt"`).
///
/// Encodes as a bare string — the stdlib's `RawRepresentable` conformance wins over Codable
/// synthesis, so the wire carries `"whisperkit"`, not `{"rawValue":"whisperkit"}`.
public struct ModuleID: RawRepresentable, Hashable, Codable, Sendable {
    public var rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
}
