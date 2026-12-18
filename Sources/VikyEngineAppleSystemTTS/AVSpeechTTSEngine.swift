import AVFoundation
import Foundation
import Synchronization
import VikyEngineCore

/// Speech synthesis through `AVSpeechSynthesizer`'s write path — the zero-cost, offline, no-key tier.
///
/// `write(_:toBufferCallback:)` hands back PCM buffers instead of playing them, which is what the
/// engine's contract wants: chunks out, playback someone else's problem. Three behaviors of that API
/// are load-bearing and were verified on hardware (2026-08-01, macOS 15):
///
/// - a **zero-`frameLength` buffer marks end of stream** — there is no completion callback to await;
/// - a **dedicated synthesizer per request** keeps `write` silent (an instance that has spoken aloud
///   plays later `write` calls out loud);
/// - buffers arrive **off the main thread just fine**, so the whole path can live on this actor.
///
/// Isolation: an actor is safe here — unlike capture there is no realtime thread. The write callback
/// is an unannotated ObjC block, which would silently inherit this actor's isolation, so it is
/// written `{ @Sendable buffer in … }` and touches nothing but an `AsyncStream.Continuation`.
public actor AVSpeechTTSEngine: TTSEngine {
    public nonisolated let id = ModuleID(rawValue: "avspeech")

    public nonisolated let capabilities: TTSCapabilities

    /// A *hint*, and deliberately not a promise — see ``TTSCapabilities/outputSampleRate``.
    ///
    /// Re-measured on this machine (macOS 15, 2026-08-02) across 57 installed voices, because the
    /// previous number was taken from two compact voices and generalized (A3). It does not
    /// generalize: **the rate depends on the voice.** Of the 47 English voices installed, 31 write
    /// at 22 050 Hz (Samantha, Daniel, Karen, Moira, Alex's family, and the novelty voices) and 16
    /// write at **16 000 Hz** — the newer Flo/Rocko/Shelley/Grandma/Grandpa/Eddy/Reed/Sandy family,
    /// which a consumer's "best installed English voice" fallback can absolutely land on. Every
    /// buffer measured was mono, non-interleaved Float32.
    ///
    /// 22 050 is published because it is the majority and the one the app's curated voices all use.
    /// Each ``TTSChunk`` still carries the rate of the buffer it came from, and that is the
    /// authority — which is why ``TTSCapabilities/streamingAudioOut`` being `true` here matters: a
    /// consumer sees the first chunk, and its real rate, before it has to size anything.
    private static let measuredOutputSampleRate: Double = 22_050

    /// Silence ceiling between buffers, not a synthesis budget — the distinction is A2's whole point.
    /// The old constant was armed once per request, so a long utterance raced its own timer; this one
    /// is re-armed on every buffer, so it only fires when synthesis has genuinely gone quiet.
    ///
    /// Measured on this machine (2026-08-02) over 57 voices: the first buffer arrives 180–412 ms
    /// after `write` (412 ms is the worst of the 57), and once flowing, buffers arrive every ~12 ms
    /// — 7 335 buffers for 85 s of audio in 887 ms of wall clock, 96–112× realtime. So the largest
    /// gap of any kind ever observed is 0.41 s, and 30 s is ~70× that: a half-minute of silence means
    /// the end-of-stream marker is never coming, not that synthesis is slow.
    private static let idleTimeoutSeconds: Double = 30

    private var active: [TTSRequestID: Active] = [:]

    /// Runs stopped from outside — by ``cancel(_:)`` or by a request that superseded them. Keyed by
    /// token rather than by request id, so superseding a live id cannot be mistaken by the successor
    /// for its own cancellation (A6). Each run removes its own token as it unwinds.
    private var stoppedTokens: Set<UInt64> = []

    /// Cancels that arrived before their run had registered (A1), by run token rather than by
    /// request id.
    ///
    /// `synthesize(_:)` hands back a stream and starts the work in a `Task`, so a consumer that
    /// cancels immediately — the barge-in shape, and the one that matters most — can reach
    /// ``cancel(_:)`` first. Without this the cancel would find an empty table, return successfully,
    /// and the utterance would start speaking a moment later. A token lands here only when the run
    /// it identifies is genuinely on the way (see ``pending``), and that run consumes it.
    ///
    /// Keyed by token because an id is not enough to say *which* run a cancel meant. Two runs for
    /// one id are outstanding whenever a consumer supersedes and then withdraws — measured 30 out
    /// of 30 attempts on this machine (2026-08-02) — and an id-keyed set can only be consumed once,
    /// so the run that lost the race to it spoke the whole utterance after `cancel(_:)` returned.
    private var cancelledTokens: Set<UInt64> = []

    /// Runs handed to ``synthesize(_:)`` that have not reached this actor yet, and the counter that
    /// mints the token identifying each one.
    ///
    /// Nonisolated, and that is the entire point: a run is published *synchronously*, inside
    /// `synthesize(_:)` itself, so there is no instant at which a request exists to the caller but
    /// is invisible here. That is what lets ``cancel(_:)`` tell the two empty-table cases apart —
    /// "the run has not started yet" (remember the cancel) versus "the run already finished"
    /// (do nothing). Conflating them means a cancel that lost a race to a natural finish is
    /// remembered forever, and silently swallows the *next* request that reuses the id — which
    /// consumers do: a session that supersedes speech reuses one request id by design.
    ///
    /// The token is minted here rather than on the actor so that it exists before the run does:
    /// `cancel(_:)` names the runs outstanding *at the moment it is called*, and a run created
    /// afterwards gets a token that cancel never saw and is therefore untouched by it.
    private struct Pending {
        var nextToken: UInt64 = 1
        var tokens: [TTSRequestID: Set<UInt64>] = [:]
    }
    private let pending = Mutex(Pending())

    public init() {
        self.init(idleTimeout: .seconds(Self.idleTimeoutSeconds))
    }

    /// The same engine with the idle ceiling injected — the suite's seam. Internal: a consumer has
    /// no business shortening a limit whose value is a measurement.
    init(idleTimeout: Duration) {
        self.idleTimeout = idleTimeout
        // A5 — read per construction, never cached process-wide. A voice the user installs mid-session
        // is visible to the next adapter built, and adapters here are per-request cheap. The cost is
        // measured: `speechVoices()` is 34 ms on the first call of the process and ~2.1 ms warm
        // (2026-08-02, 191 voices installed). A8 — if that 2 ms ever shows up in a latency budget, the
        // fix is to enumerate off the synthesis path, not to freeze the roster; not built, because
        // 2 ms against a 180 ms first buffer is not a budget item.
        capabilities = TTSCapabilities(
            voices: AVSpeechSynthesisVoice.speechVoices().map(\.identifier),
            // Buffers arrive while synthesis runs — the first at ~200 ms, the rest at ~12 ms apart —
            // so a consumer can and should start playing on the first chunk.
            streamingAudioOut: true,
            outputSampleRate: Self.measuredOutputSampleRate,
            supportsVoiceInstructions: false,
            inputCharacterLimit: 0,
            defaultVoice: nil)
    }

    private let idleTimeout: Duration

    /// Voices are installed by the OS, not by this engine; without any, there is nothing to speak.
    public func isAvailable() async -> Bool {
        capabilities.voices.isEmpty == false
    }

    /// Nothing to warm: a synthesizer is created per request and the voice list was read at init.
    /// A9 — and nothing to unload either. This actor holds no model, no file handle and no resident
    /// memory between requests; the only state it keeps is the table of runs currently in flight,
    /// which empties itself.
    public func prepare() async throws(EngineFailure) {}

    public nonisolated func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        // Published before the stream is handed back, so a cancel can never arrive for a run this
        // engine has no record of.
        let token = pending.withLock { pending -> UInt64 in
            let token = pending.nextToken
            pending.nextToken &+= 1
            pending.tokens[request.id, default: []].insert(token)
            return token
        }
        return AsyncThrowingStream { continuation in
            let task = Task { await self.run(request, token: token, into: continuation) }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Stops every run outstanding under `id` — the one that has registered, and any that are still
    /// on their way to this actor (A1).
    ///
    /// Both halves, not one or the other: `cancel(_:)` is documented to end *the request*, and
    /// while a run is speaking under an id a second run for the same id can already be in flight —
    /// that is what a consumer superseding and then withdrawing looks like. Stopping only the
    /// registered one leaves the successor to speak the utterance the consumer just cancelled.
    ///
    /// Idempotent either way: a cancel racing a natural finish is normal, not an error — and
    /// specifically *not* something to remember, which is why the pending lookup decides what to
    /// carry forward rather than an unconditional insert.
    public func cancel(_ id: TTSRequestID) async {
        // Runs still on their way get the cancel handed to them, by token, so it reaches exactly
        // the ones outstanding now. A run that already finished leaves no token behind and gets
        // nothing, because remembering it would ambush the next request that reuses this id.
        cancelledTokens.formUnion(pending.withLock { $0.tokens[id] ?? [] })
        guard let entry = active[id] else { return }
        stoppedTokens.insert(entry.token)
        entry.synthesizer.stopSpeaking(at: .immediate)
        entry.bridge.finish()
    }

    private struct Active {
        /// Distinguishes one run from the run that superseded it under the same request id.
        let token: UInt64
        let synthesizer: AVSpeechSynthesizer
        let bridge: AsyncStream<WriteEvent>.Continuation
    }

    /// What the write callback can report. `end` is the zero-`frameLength` marker; `unsupportedFormat`
    /// keeps a buffer this adapter cannot read from being silently dropped as if it were silence.
    enum WriteEvent: Sendable {
        case chunk(TTSChunk)
        case end
        case unsupportedFormat(String)
    }

    enum Outcome: Equatable {
        case stalled
        case finished
        case unsupportedFormat(String)
    }

    private func run(
        _ request: TTSRequest, token: UInt64,
        into output: AsyncThrowingStream<TTSChunk, Error>.Continuation
    ) async {
        // A7/A1 — the last moment before anything starts, and the only one that costs nothing.
        // *First*, ahead of every other check: whatever this run decides, it must first consume the
        // record of itself, or an early return would leave the token marked pending-and-cancelled
        // and nothing would ever clear it.
        //
        // Both conditions land here: an enclosing task already cancelled, and a cancel that beat
        // this run to the actor. Nothing between this check and the registration below suspends, so
        // no cancel can slip through the gap — one that arrives after it finds this run in `active`
        // instead.
        pending.withLock { pending in
            pending.tokens[request.id]?.remove(token)
            if pending.tokens[request.id]?.isEmpty == true { pending.tokens[request.id] = nil }
        }
        let cancelledBeforeStart = cancelledTokens.remove(token) != nil
        if Task.isCancelled || cancelledBeforeStart {
            output.finish()
            return
        }

        // Nothing to say. Measured on this machine (2026-08-02): `write` never delivers its
        // end-of-stream marker for an empty utterance — no buffers, no marker, ever — so without
        // this the request would hang for the whole idle ceiling and then blame the synthesizer for
        // a caller's empty string. Whitespace-only *does* complete, with a quarter-second of
        // silence, which is no more useful; both are the same caller mistake and get the same name.
        guard request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            output.finish(
                throwing: EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-empty-text",
                    message: "there is nothing to speak: TTSRequest.text is empty"))
            return
        }

        let utterance = AVSpeechUtterance(string: request.text)
        // Validated against the installed roster, **not** against `AVSpeechSynthesisVoice(identifier:)`
        // returning nil — which it does not do. Measured on this machine (macOS 15, 2026-08-02): that
        // initializer returns the system default voice (Samantha) for *every* string handed to it,
        // `"garbage"` and `""` included. So the nil-check this replaces was dead code, and its
        // consequence was the quiet kind: a consumer whose user had uninstalled a voice would be
        // spoken to in a different one, with nothing anywhere saying so.
        //
        // An *empty* identifier is not an error — it is the "system default voice" spelling a
        // consumer's picker uses, and it means the same thing as `nil` here.
        if let identifier = request.voice, identifier.isEmpty == false {
            guard capabilities.voices.contains(identifier) else {
                output.finish(
                    throwing: EngineFailure(
                        module: .tts, kind: .recoverable, code: "tts-no-voice",
                        message: "no installed AVSpeech voice has identifier \"\(identifier)\"; "
                            + "TTSCapabilities.voices lists the \(capabilities.voices.count) installed ones"))
                return
            }
            utterance.voice = AVSpeechSynthesisVoice(identifier: identifier)
        }

        let synthesizer = AVSpeechSynthesizer()
        let (events, bridge) = AsyncStream<WriteEvent>.makeStream()
        // A6 — reusing a live request id supersedes the run already under it, and a superseded run
        // has to be *stopped*, not just forgotten: leaving it registered-over means a synthesizer
        // keeps producing audio for a stream nobody will read, and the run itself would later
        // report a stall for a request that was simply replaced.
        if let superseded = active[request.id] {
            stoppedTokens.insert(superseded.token)
            superseded.synthesizer.stopSpeaking(at: .immediate)
            superseded.bridge.finish()
        }
        active[request.id] = Active(token: token, synthesizer: synthesizer, bridge: bridge)
        // Only ever this run's own entry: the run that superseded it has already registered under
        // the same key, and clearing that would strand the successor.
        defer {
            if active[request.id]?.token == token { active[request.id] = nil }
            stoppedTokens.remove(token)
        }

        synthesizer.write(utterance) { @Sendable buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            guard pcm.frameLength > 0 else {
                bridge.yield(.end)
                bridge.finish()
                return
            }
            if let reason = Self.unsupportedFormatReason(for: pcm.format) {
                bridge.yield(.unsupportedFormat(reason))
                bridge.finish()
                return
            }
            guard let channel = pcm.floatChannelData else {
                bridge.yield(.unsupportedFormat("floatChannelData was nil"))
                bridge.finish()
                return
            }
            let samples = Array(UnsafeBufferPointer(start: channel[0], count: Int(pcm.frameLength)))
            bridge.yield(.chunk(TTSChunk(samples: samples, sampleRate: pcm.format.sampleRate)))
        }

        let outcome = await consumeWriteEvents(events, bridge: bridge, token: token, output: output)
        // No-op after a natural finish; on the cancel and stall paths it releases the synthesizer's
        // remaining work instead of leaving it running behind an abandoned stream.
        synthesizer.stopSpeaking(at: .immediate)

        // Re-read rather than trusting a pre-`await` snapshot: `cancel(_:)` runs between suspensions.
        if Task.isCancelled || stoppedTokens.contains(token) {
            output.finish()
            return
        }
        switch outcome {
        case .finished:
            output.finish()
        case .stalled:
            output.finish(
                throwing: EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-no-audio",
                    message: "AVSpeechSynthesizer went \(idleTimeout) without producing a buffer and never "
                        + "sent its end-of-stream marker; the request was abandoned"))
        case .unsupportedFormat(let format):
            output.finish(
                throwing: EngineFailure(
                    module: .tts, kind: .recoverable, code: "tts-unsupported-buffer",
                    message: "AVSpeechSynthesizer returned a buffer this adapter cannot read "
                        + "(\(format)); only mono non-interleaved Float32 is supported"))
        }
    }

    func consumeWriteEvents(
        _ events: AsyncStream<WriteEvent>, bridge: AsyncStream<WriteEvent>.Continuation,
        token: UInt64, output: AsyncThrowingStream<TTSChunk, Error>.Continuation,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async -> Outcome {
        var watchdog = idleWatchdog(bridge, sleep: sleep)
        defer { watchdog.cancel() }
        for await event in events {
            watchdog.cancel()
            if Task.isCancelled || stoppedTokens.contains(token) { break }
            switch event {
            case .chunk(let chunk):
                output.yield(chunk)
                watchdog = idleWatchdog(bridge, sleep: sleep)
            case .end:
                return .finished
            case .unsupportedFormat(let format):
                return .unsupportedFormat(format)
            }
        }
        return .stalled
    }

    private func idleWatchdog(
        _ bridge: AsyncStream<WriteEvent>.Continuation,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) -> Task<Void, Never> {
        let timeout = idleTimeout
        return Task {
            try? await sleep(timeout)
            guard Task.isCancelled == false else { return }
            bridge.finish()
        }
    }

    /// Why a buffer cannot be read, or `nil` when it can (A4).
    ///
    /// `floatChannelData[0]` is a *plane*, and the previous guard checked only that it existed. Two
    /// layouts pass that check and decode into garbage rather than failing: an **interleaved**
    /// buffer, where plane 0 holds every channel's samples woven together, so the audio comes out at
    /// double speed with the channels alternating; and a **multi-channel** buffer, where plane 0 is
    /// one channel and the rest are silently discarded. Neither is what AVSpeech produces today —
    /// all 57 voices measured are mono, non-interleaved Float32 — which is exactly why the failure
    /// has to be loud if that ever changes.
    ///
    /// Pure and internal so the whole matrix is testable without a synthesizer.
    static func unsupportedFormatReason(for format: AVAudioFormat) -> String? {
        var reasons: [String] = []
        if format.commonFormat != .pcmFormatFloat32 {
            reasons.append("commonFormat=\(format.commonFormat.rawValue) (expected Float32)")
        }
        if format.isInterleaved { reasons.append("interleaved") }
        if format.channelCount != 1 { reasons.append("channelCount=\(format.channelCount) (expected mono)") }
        return reasons.isEmpty ? nil : reasons.joined(separator: ", ")
    }
}
