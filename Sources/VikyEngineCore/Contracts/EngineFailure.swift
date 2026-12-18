import Foundation

/// The engine's single error type. Module factories and `prepare()` throw it; the session turns
/// turn-scoped instances into `turn.failed` and everything else into `engine.error`.
///
/// `kind` decides the blast radius, not the severity of the words: a `.recoverable` failure never
/// tears down the session (a bad cloud API key fails one turn), while `.fatal` moves the session to
/// `.error` and finishes the event streams.
public struct EngineFailure: Error, Codable, Sendable, Equatable, LocalizedError {
    /// Blast radius. `.fatal` is reserved for states the session cannot continue from.
    public enum Kind: String, Codable, Sendable { case fatal, recoverable }

    public var module: ModuleKind
    public var kind: Kind
    /// Stable, machine-matchable identifier (`"mic-denied"`, `"stt-timeout"`, `"http-401"`).
    public var code: String
    /// Human-facing text. When a policy limit produced the failure, this names the limit, the value
    /// that hit it, and the ask — never a silent cap.
    public var message: String
    /// Description of the underlying error, when one was wrapped.
    public var underlying: String?
    /// How long the provider asked the caller to wait before trying again (its `Retry-After`), in
    /// seconds; `nil` when the response carried none or it was not a seconds count or HTTP-date.
    public var retryAfterSeconds: Double?
    /// Whether the same request may succeed if sent again, as classified where the failure was
    /// made. `nil` means "not classified" — every failure that is not an HTTP status.
    public var retryable: Bool?

    public init(
        module: ModuleKind,
        kind: Kind,
        code: String,
        message: String,
        underlying: String? = nil,
        retryAfterSeconds: Double? = nil,
        retryable: Bool? = nil
    ) {
        self.module = module
        self.kind = kind
        self.code = code
        self.message = message
        self.underlying = underlying
        self.retryAfterSeconds = retryAfterSeconds
        self.retryable = retryable
    }

    /// `LocalizedError`: `localizedDescription` is the failure's own message, never the generic
    /// "The operation couldn't be completed" a bare `Error` produces.
    public var errorDescription: String? { message }

    /// The HTTP status carried by an `http-<n>` code, when this failure is one; `nil` otherwise.
    /// Derived, not stored — no wire change.
    public var httpStatus: Int? {
        guard code.hasPrefix("http-") else { return nil }
        return Int(code.dropFirst("http-".count))
    }
}
