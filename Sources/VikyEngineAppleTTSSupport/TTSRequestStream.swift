import Foundation
import Synchronization
import VikyEngineCore

/// The stream plumbing the value-type adapters here share: the five cloud endpoints, which answer
/// with a complete recording, and the three on-device FluidAudio backends, one of which yields
/// frames as it generates them (T4).
///
/// Separate from ``CloudTTS`` — which holds what only the *network* adapters share (JSON POSTs,
/// input caps, auth failures) — because none of that applies to a model running on this machine,
/// and a local adapter reaching into a type called `Cloud…` would be a lie the next reader has to
/// unpick. What genuinely generalizes is only what is here: the producing task, and a table that
/// makes ``TTSEngine/cancel(_:)`` mean something on a value type.
///
/// ``AVSpeechTTSEngine`` is the one adapter that does *not* use this: its buffers arrive on a
/// callback rather than from an `await`, so it owns a richer per-run table of its own.
package enum TTSRequestStream {

    /// Runs `produce` against the request's own output continuation, yielding whatever it yields.
    ///
    /// Registering with `inFlight` *before* the producing task exists is what makes cancellation
    /// race-free: a `cancel(_:)` arriving at any moment after `synthesize(_:)` returns finds the
    /// continuation and ends the stream, which fires `onTermination`, which cancels the task, which
    /// aborts the work mid-flight (a URLSession request for a cloud adapter, a generation loop for
    /// an on-device one).
    package static func stream(
        id: TTSRequestID, inFlight: InFlight,
        produce: @escaping @Sendable (AsyncThrowingStream<TTSChunk, Error>.Continuation) async throws -> Void
    ) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            let token = inFlight.adopt(continuation, for: id)
            let task = Task {
                defer { inFlight.release(id, token: token) }
                do {
                    try await produce(continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
            // `adopt` publishes this stream before `onTermination` exists, so a `cancel(_:)` landing
            // in between finishes a continuation whose termination handler is still nil — the
            // handler is then stored on already-terminated storage and never runs, leaving a billed
            // synthesis in flight with nobody to receive it. The table is the record of what is
            // live, so asking it closes the window.
            if inFlight.isLive(id, token: token) == false { task.cancel() }
        }
    }

    /// One chunk, then finish — the shape of an adapter whose backend hands back the whole utterance
    /// at once, and therefore of every adapter that publishes `capabilities.streamingAudioOut == false`.
    package static func wholeSynthesis(
        id: TTSRequestID, inFlight: InFlight,
        produce: @escaping @Sendable () async throws -> TTSChunk
    ) -> AsyncThrowingStream<TTSChunk, Error> {
        stream(id: id, inFlight: inFlight) { continuation in
            continuation.yield(try await produce())
        }
    }

    /// The voice this request should use: what the request named, else what the adapter was built
    /// with, else what the provider defaults to — trimmed, because a voice id pasted from a console
    /// arrives with whitespace often enough to be worth one call.
    ///
    /// `""` means "none of the three had one", which is a client-side failure, not a 400 to spend a
    /// round trip discovering.
    package static func voice(requested: String?, configured: String, providerDefault: String?) -> String {
        for candidate in [requested, configured, providerDefault] {
            let voice = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if voice.isEmpty == false { return voice }
        }
        return ""
    }

    /// The one input check every adapter makes, wire or not.
    ///
    /// An empty utterance is a caller mistake with no useful outcome anywhere: a cloud endpoint
    /// bills a request to answer with silence, an on-device model spends a CoreML pass on nothing,
    /// and either way "no sound came out" is the hardest class of bug to trace back to an empty
    /// string. Named here so it cannot be worded three different ways.
    package static func nonEmpty(_ text: String, source: String) throws(EngineFailure) -> String {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-empty-text",
                message: "there is nothing for \(source) to speak: TTSRequest.text is empty")
        }
        return text
    }

    /// The streams one adapter has in flight, so ``TTSEngine/cancel(_:)`` can reach them.
    ///
    /// A reference box inside an otherwise-value adapter, and the smallest thing that satisfies the
    /// contract: `cancel(_:)` is documented to *terminate the request's stream*, which a stateless
    /// value cannot do. Cheap enough not to disturb the per-request-adapter model — one allocation,
    /// one lock, no I/O.
    package final class InFlight: Sendable {
        private struct Entry {
            var token: UInt64
            var continuation: AsyncThrowingStream<TTSChunk, Error>.Continuation
        }
        private struct State {
            var nextToken: UInt64 = 1
            var entries: [TTSRequestID: Entry] = [:]
        }
        private let state = Mutex(State())

        package init() {}

        /// Registers `continuation` as the stream for `id` and returns the token that identifies
        /// *this* registration. Reusing a live id supersedes: the previous stream is finished, the
        /// same way a superseding `speak` supersedes on the on-device adapter.
        package func adopt(
            _ continuation: AsyncThrowingStream<TTSChunk, Error>.Continuation, for id: TTSRequestID
        ) -> UInt64 {
            let (token, superseded) = state.withLock { state -> (UInt64, Entry?) in
                let token = state.nextToken
                state.nextToken &+= 1
                let previous = state.entries.updateValue(
                    Entry(token: token, continuation: continuation), forKey: id)
                return (token, previous)
            }
            superseded?.continuation.finish()
            return token
        }

        /// Clears `id`, but only while `token` is still the registration under it — a run unwinding
        /// after it was superseded must not strand its successor.
        package func release(_ id: TTSRequestID, token: UInt64) {
            state.withLock { state in
                if state.entries[id]?.token == token { state.entries[id] = nil }
            }
        }

        /// Ends the stream for `id`, if one is still running. Idempotent: a cancel racing a natural
        /// finish finds nothing and does nothing.
        package func cancel(_ id: TTSRequestID) {
            let entry = state.withLock { $0.entries.removeValue(forKey: id) }
            entry?.continuation.finish()
        }

        /// Whether this exact registration is still the live one — false once it has been cancelled,
        /// superseded, or released.
        package func isLive(_ id: TTSRequestID, token: UInt64) -> Bool {
            state.withLock { $0.entries[id]?.token == token }
        }
    }
}
