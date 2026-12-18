import Foundation

/// One resident value at a time, keyed by where it was loaded from.
///
/// Both on-device engines need exactly the same three things, and getting the generation guard
/// right twice is how two copies drift:
///
/// - a load that never runs twice concurrently for one key (a prewarm racing the take it was meant
///   to precede must *join* that load, not start a second one);
/// - a switch that **evicts** the previous value rather than keeping every variant resident — a
///   Whisper large and a Parakeet v3 are ~1 GB each, and single-entry is the shipped policy (L8);
/// - an explicit `unload()`, so eviction is something a consumer can ask for (M1).
///
/// The cache never dereferences `Value`; it stores it and hands it back. That is what lets a
/// non-`Sendable` model travel through here in a box — see ``WhisperKitModelCache``, which owns
/// every *use* of the value it gets back.
package actor SingleEntryCache<Value: Sendable> {

    package init() {}

    private var cached: (key: String, value: Value)?
    private var inFlight: (key: String, generation: Int, task: Task<Value, Error>)?
    private var generation = 0

    /// How many distinct loads this cache has started. The dedupe contract in one number: N
    /// concurrent callers for one key must move this by 1.
    private(set) var loadCount = 0
    package private(set) var joinCount = 0

    /// The resident value for `key`, loading it with `load` if it is not already here.
    ///
    /// A failed load is deliberately not cached — the next caller retries rather than inheriting a
    /// verdict from a transient failure (a folder mid-download, a machine that was asleep).
    package func value(
        for key: String, operationDirectory: URL? = nil, load: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if let cached, cached.key == key { return cached.value }
        if let inFlight, inFlight.key == key {
            joinCount += 1
            return try await inFlight.task.value
        }

        inFlight?.task.cancel()  // a different key was loading — stop spending effort on it
        cached = nil  // evict before loading the next one; two residents is the bug this prevents
        generation += 1
        let currentGeneration = generation
        loadCount += 1

        let task = Task {
            let use = try operationDirectory.map { try STTModelAccess.beginOperation(in: $0) }
            defer { use?.finish() }
            return try await load()
        }
        inFlight = (key, currentGeneration, task)
        do {
            let value = try await task.value
            // Store only if no newer load has superseded this one. Cancellation is cooperative and a
            // model loader may never check it, so a load that lost the race above must not clobber a
            // switch that already completed.
            if inFlight?.generation == currentGeneration {
                inFlight = nil
                cached = (key, value)
            }
            return value
        } catch {
            if inFlight?.generation == currentGeneration { inFlight = nil }
            throw error
        }
    }

    /// Drops the resident value and **cancels** any in-flight load.
    ///
    /// A caller already awaiting that load sees whatever the loader does with cancellation — for
    /// both model loaders here, a failure. That is deliberate: `unload()` is a consumer saying "stop
    /// holding this model", and finishing a load nobody asked for to keep a joiner happy would
    /// defeat it. The consumers surface it as `stt-cancelled`, not as a missing model.
    package func unload() {
        inFlight?.task.cancel()
        inFlight = nil
        cached = nil
    }
}
