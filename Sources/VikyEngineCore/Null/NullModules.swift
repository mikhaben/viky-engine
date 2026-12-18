import Foundation

/// Deterministic stand-ins for every capability.
///
/// These are not toys. A session assembled entirely from Null modules runs the complete turn flow —
/// capture, gate, STT, terminal event — with no microphone, no model, and no network, which is what
/// makes the session's wiring testable at all. They are also the reference implementations: an
/// adapter author reads these to see the shape a contract expects.
///
/// Every one of them is deterministic. Nothing here sleeps, reads a clock, or randomizes.

// MARK: - STT

/// A transcription engine that returns what it was told to return.
public struct NullSTT: STTEngine {
    public let id = ModuleID(rawValue: "null-stt")

    /// Batch: the session buffers the take and hands it over whole, exercising the same path a real
    /// on-device engine takes.
    public let capabilities = STTCapabilities(streaming: false, languages: nil, wantsSampleRate: 16_000)

    private let cannedText: String

    public init(cannedText: String = "") {
        self.cannedText = cannedText
    }

    public func isAvailable() async -> Bool { true }

    public func prepare() async throws(EngineFailure) {}

    /// Yields exactly one `.final` result and finishes — the minimum a batch engine may do.
    ///
    /// The audio is not inspected: a Null engine that varied with its input would make session tests
    /// depend on the samples they happen to push, which is precisely the coupling it exists to break.
    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let text = cannedText
        return AsyncThrowingStream { continuation in
            continuation.yield(STTResult(text: text, state: .final))
            continuation.finish()
        }
    }
}

// MARK: - TTS

/// A speech engine that emits one block of silence.
public struct NullTTS: TTSEngine {
    public let id = ModuleID(rawValue: "null-tts")
    public let capabilities = TTSCapabilities(
        voices: ["null"], streamingAudioOut: false, outputSampleRate: 16_000,
        supportsVoiceInstructions: false, inputCharacterLimit: 0, defaultVoice: "null")

    public init() {}

    public func isAvailable() async -> Bool { true }

    public func prepare() async throws(EngineFailure) {}

    /// One 0.1 s silent chunk, then the stream finishes.
    public func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(TTSChunk(samples: [Float](repeating: 0, count: 1_600), sampleRate: 16_000))
            continuation.finish()
        }
    }

    /// No-op, and legitimately so: the stream is produced and finished in one step, so by the time
    /// any cancel could arrive there is nothing left running. A real engine stops its synthesizer
    /// here.
    public func cancel(_ id: TTSRequestID) async {}
}

// MARK: - Audio input

/// A capture source with no hardware behind it: audio arrives only through ``push(_:)``.
///
/// An actor rather than a lock-guarded class — the counterpart of the audited rule for
/// `AppleAudioInput`. There is no realtime render thread here to inherit isolation, so the actor is
/// both safe and the simpler shape.
public actor NullAudioInput: AudioInput {
    private var continuation: AsyncStream<AudioChunk>.Continuation?
    private var nextSample: Int64 = 0
    /// Bumped on every `start()`. A monotonically increasing tag for the open capture graph. The
    /// session always issues `stop` before the successor's `start`, so under the actor's FIFO
    /// ordering a `stop()` lands on the graph it opened; the stale-stop guard the contract requires
    /// resolves correctly without extra coordination here, and `stop()` is idempotent regardless.
    private var liveGeneration = 0

    public init() {}

    /// No hardware, so no devices. The session reports an empty list rather than failing — nothing
    /// is broken, there is simply nothing to choose from.
    public func devices() async throws(EngineFailure) -> [AudioDevice] { [] }

    public func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    public func start() async throws(EngineFailure) -> AsyncStream<AudioChunk> {
        liveGeneration += 1
        // A restart (the supersede path stops and starts within one reduction) must not leave the
        // previous stream hanging open on a consumer that has moved on.
        continuation?.finish()
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        return stream
    }

    public func stop() async {
        // Idempotent: a second `stop()` (or one that races a successor's `start()`) finds nothing
        // open and is a no-op, so it can never finish a successor's stream.
        continuation?.finish()
        continuation = nil
    }

    /// Always accepts. `false` means "this input can never take pushed audio" — a permanent property
    /// of hardware-owned inputs — not "not right now", so pushing while stopped is accepted and the
    /// samples go nowhere, exactly as speaking into a microphone that is not recording does.
    public func push(_ samples: [Float]) async -> Bool {
        guard let continuation else { return true }
        continuation.yield(AudioChunk(samples: samples, startSample: nextSample))
        nextSample += Int64(samples.count)
        return true
    }
}

// MARK: - Audio output

/// A deterministic output with no hardware behind it.
public actor NullAudioOutput: AudioOutput {
    private var rate: Double?
    private var enqueuedFrames = 0

    public init() {}

    public func devices() async throws(EngineFailure) -> [AudioDevice] { [] }

    public func setPreferredDevice(_ selection: AudioDeviceSelection) async {}

    public func beginUtterance(sampleRate: Double) async throws(EngineFailure) {
        try AudioOutputValidation.validateRate(sampleRate)
        guard rate == nil else {
            throw failure(code: "audio-output-utterance-open", message: "an audio utterance is already open")
        }
        rate = sampleRate
        enqueuedFrames = 0
    }

    public func enqueue(_ samples: [Float], sampleRate: Double) async throws(EngineFailure) {
        try AudioOutputValidation.validateRate(sampleRate)
        guard let rate else {
            throw failure(code: "audio-output-no-utterance", message: "no audio utterance is open")
        }
        guard sampleRate == rate else {
            throw failure(
                code: "audio-output-rate-mismatch",
                message:
                    "audio output chunk rate differs from utterance rate; utterance_rate=\(rate), chunk_rate=\(sampleRate)"
            )
        }
        enqueuedFrames += samples.count
    }

    public func finishUtterance() async throws(EngineFailure) -> UtteranceOutcome {
        guard let rate else {
            throw failure(code: "audio-output-no-utterance", message: "no audio utterance is open")
        }
        let seconds = Double(enqueuedFrames) / rate
        self.rate = nil
        enqueuedFrames = 0
        return .rendered(seconds: seconds)
    }

    public func flush() async -> Double {
        guard let rate else { return 0 }
        let seconds = Double(enqueuedFrames) / rate
        self.rate = nil
        enqueuedFrames = 0
        return seconds
    }

    public func stop() async {
        _ = await flush()
    }

    private func failure(code: String, message: String) -> EngineFailure {
        EngineFailure(module: .audioOutput, kind: .recoverable, code: code, message: message)
    }
}

// MARK: - Markers

/// Placeholder for the AEC slot. ``AECProcessing`` has no requirements in v1, so neither has this.
public struct NullAEC: AECProcessing {
    public init() {}
}
