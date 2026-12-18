import Foundation
import Synchronization

/// What the consumer knows about a take before the model sees it: which language is being spoken,
/// what the conversation is about, and the proper nouns the model keeps getting wrong.
///
/// Lives in the Apple layer, not on Core's `STTEngine` contract (L1). How a hint reaches a model is
/// provider knowledge — one provider wants a sentence, the next wants a repeated form field — and
/// the versioned event vocabulary should not grow a case every time a provider invents a new
/// spelling for "vocabulary".
public struct STTHints: Sendable, Equatable {
    /// ISO 639-1 code, or `nil` to let the engine detect. Not every engine accepts every code —
    /// ``STTLanguageSupport`` is what decides, per engine.
    public var language: String?

    /// Free text describing the subject matter. Whisper-class models take it as a decoding prompt.
    public var context: String

    /// Proper nouns, jargon, spellings. Folded into the prompt or sent as its own repeated field,
    /// depending on the provider (``STTWireDescriptor``).
    public var terms: [String]

    public init(language: String? = nil, context: String = "", terms: [String] = []) {
        self.language = language
        self.context = context
        self.terms = terms
    }
}

/// One take's hints, settable right up to the moment its adapter reads them.
///
/// One store **per take**, handed to that take's adapter (M1). Two properties make that the rule
/// rather than a suggestion:
///
/// - *Late binding.* The consumer rarely knows the final hints when recording starts — a language
///   picker or an agent command can land mid-take — so the adapter reads the store at
///   transcribe-time, not at construction.
/// - *No cross-take race.* A single store shared by every take lets take N+1's write land before
///   take N's read, silently transcribing one take with the next one's language. Giving each take
///   its own store removes the shared cell the race needs.
///
/// "Per take" is a convention this type cannot enforce — nothing stops a consumer from building one
/// store and handing it to every adapter, which is exactly what the `PromptBox` this replaces did.
/// What the type does provide is a default: every adapter's `hints:` parameter defaults to a fresh
/// store, so sharing one has to be typed out on purpose.
///
/// `Mutex` rather than an actor: the store is read once per take from whatever isolation the
/// adapter's task runs on, and a lock that never suspends keeps that read off the await path.
public final class STTHintStore: Sendable {
    private let storage: Mutex<STTHints>

    public init(_ hints: STTHints = STTHints()) {
        storage = Mutex(hints)
    }

    /// The hints as of right now. Adapters call this once, as late as they can.
    public var hints: STTHints {
        storage.withLock { $0 }
    }

    public func set(_ hints: STTHints) {
        storage.withLock { $0 = hints }
    }
}
