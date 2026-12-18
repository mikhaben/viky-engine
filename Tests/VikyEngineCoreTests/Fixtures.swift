import Foundation

@testable import VikyEngineCore

/// One reduced step: what the machine asked the session to do, and where it landed. The plan's
/// replay criterion compares transcripts of these — effects alone would let a phase bug through.
struct Step: Equatable {
    var effects: [TurnMachine.Effect]
    var phase: TurnMachine.Phase
}

extension TurnMachine {
    /// Reduces a script through a fresh machine and returns the `(effects, phase)` transcript.
    static func transcript(of script: [Input], policy: SessionPolicy = SessionPolicy()) -> [Step] {
        var machine = TurnMachine()
        return script.map { Step(effects: machine.handle($0, policy: policy), phase: machine.phase) }
    }
}

extension TurnMachine.Effect {
    /// True for the four effects that put audio in front of a transcription engine, or take it
    /// back. Lets a gated take assert "no STT was ever asked for" across a whole transcript.
    var touchesSTT: Bool {
        switch self {
        case .beginBatchSTT, .beginStreamingSTT, .finalizeStreamingSTT, .cancelSTT:
            return true
        case .startCapture, .stopCapture, .emit, .startWatchdog, .cancelWatchdog:
            return false
        }
    }
}

/// Synthetic capture statistics. The machine never sees samples — only these three numbers — so a
/// take is described here by its duration and its loudness, nothing more.
enum Audio {
    static let sampleRate = 16_000

    /// `seconds` of audio delivered as one chunk. `rms` defaults to half the peak: plausible for
    /// speech, and irrelevant to the machine, which gates on peak alone and passes rms straight
    /// through to `audio.level`.
    static func chunk(seconds: Double, peak: Float, rms: Float? = nil) -> ChunkStats {
        ChunkStats(
            sampleCount: Int((seconds * Double(sampleRate)).rounded()),
            rms: rms ?? peak / 2,
            peak: peak
        )
    }
}

struct ScriptedTTS: TTSEngine {
    static let holds = "hold"
    let id = ModuleID(rawValue: "scripted-tts")
    let capabilities = TTSCapabilities(
        voices: ["scripted"], streamingAudioOut: true, outputSampleRate: 16_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        let holds = request.text == Self.holds
        return AsyncThrowingStream { continuation in
            continuation.yield(TTSChunk(samples: [0], sampleRate: 16_000))
            if !holds { continuation.finish() }
        }
    }

    func cancel(_ id: TTSRequestID) async {}
}

typealias HeldTTS = EndlessTTS
typealias BranchTTS = ScriptedTTS

struct EndlessTTS: TTSEngine {
    let id = ModuleID(rawValue: "endless-tts")
    let capabilities = TTSCapabilities(
        voices: ["endless"], streamingAudioOut: true, outputSampleRate: 16_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(TTSChunk(samples: [0], sampleRate: 16_000))
        }
    }

    func cancel(_ id: TTSRequestID) async {}
}

enum Fixture {
    static func turn(
        id: TurnID,
        origin: TurnOrigin = .human,
        startedAtSample: Int64 = 0,
        samples: Int64,
        peak: Float,
        sttStreaming: Bool = false,
        transcribe: Bool = true
    ) -> TurnMachine.Turn {
        TurnMachine.Turn(
            id: id,
            origin: origin,
            startedAtSample: startedAtSample,
            samples: samples,
            peak: peak,
            sttStreaming: sttStreaming,
            transcribe: transcribe
        )
    }

    /// A capture failure the session would feed back after `AudioInput.start()` threw.
    static let micDenied = EngineFailure(
        module: .audioInput,
        kind: .recoverable,
        code: "mic-denied",
        message: "microphone access was denied"
    )

    /// A turn-scoped STT failure: recoverable, because a bad key fails one turn, not the session.
    static let sttUnauthorized = EngineFailure(
        module: .stt,
        kind: .recoverable,
        code: "http-401",
        message: "provider rejected the API key"
    )
}
