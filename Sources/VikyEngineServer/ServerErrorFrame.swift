import Foundation

/// A transport-level error, addressed to the one client that caused it.
///
/// Deliberately **not** an ``EngineEvent``: the session's vocabulary describes what the engine did,
/// and a client's malformed frame is not something the engine did. Keeping it out is what leaves
/// Core untouched by the existence of a socket.
///
/// It rides the same envelope — `v`, `seq`, `at`, `type` — and takes its `seq` from the same space
/// as every event, so a consumer can order it against them. A decoder that knows only the event
/// vocabulary already tolerates an unrecognized `type` (`EventFrame` decodes it to `.unknown`
/// rather than throwing), which is what makes a `server.*` namespace safe to add to the wire.
struct ServerErrorFrame: Encodable, Sendable {

    /// Why the frame was refused. Four codes, because there are four ways a client's frame can be
    /// unusable and each one has a different fix.
    enum Code: String, Encodable, Sendable {
        /// The text was not JSON, or not a shape ``CommandFrame`` accepts.
        case badJSON = "bad-json"
        /// Valid JSON naming a command this build does not have. The message lists the ones it does.
        case unknownCommand = "unknown-command"
        /// A binary frame. v1 carries no audio on the wire; commands are JSON text.
        case binaryFrame = "binary-frame"
        /// Valid command JSON carrying a value outside the server's accepted policy bounds.
        case invalidValue = "invalid-value"
    }

    /// The wire `type`. Namespaced away from the event vocabulary on purpose.
    static let type = "server.error"

    let seq: UInt64
    let at: Double
    let code: Code
    let message: String

    private enum CodingKeys: String, CodingKey {
        case v, seq, at, type, code, message
    }

    // Hand-written so `v` and `type` are constants of the wire rather than stored properties nobody
    // may set, and so the key set is pinned in one readable place for the golden test.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(1, forKey: .v)
        try container.encode(seq, forKey: .seq)
        try container.encode(at, forKey: .at)
        try container.encode(Self.type, forKey: .type)
        try container.encode(code, forKey: .code)
        try container.encode(message, forKey: .message)
    }
}
