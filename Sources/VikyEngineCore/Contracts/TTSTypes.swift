import Foundation

/// A block of synthesized audio. Unlike capture, TTS output keeps its engine's own sample rate —
/// resampling for playback belongs to whatever drives the output graph.
public struct TTSChunk: Sendable, Equatable {
    public var samples: [Float]
    public var sampleRate: Double

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
}

/// One unit of speech to synthesize. `id` is consumer-chosen so `speech.started`/`speech.ended`
/// and `cancelSpeech` can be correlated without the engine handing back a handle.
public struct TTSRequest: Sendable, Equatable {
    public var id: TTSRequestID
    public var text: String
    public var voice: String?

    public init(id: TTSRequestID, text: String, voice: String? = nil) {
        self.id = id
        self.text = text
        self.voice = voice
    }
}

/// What a TTS module can do.
public struct TTSCapabilities: Sendable, Equatable {
    /// Voice identifiers accepted in ``TTSRequest/voice``. A value type may be empty when the
    /// roster belongs to the user's account or the routed model.
    public var voices: [String]
    /// `true` when chunks arrive while synthesis runs, so a consumer can start playing on the
    /// first one; `false` when the whole utterance arrives at the end.
    public var streamingAudioOut: Bool
    /// Sample rate the engine's chunks usually arrive at. ``TTSChunk/sampleRate`` is authoritative.
    public var outputSampleRate: Double
    /// Whether the configured wire adapter can carry delivery instructions separately from text.
    public var supportsVoiceInstructions: Bool
    /// Maximum accepted input characters. Zero means the adapter publishes no character ceiling.
    public var inputCharacterLimit: Int
    /// The adapter's wire default, or `nil` when the provider/model has no honest default.
    public var defaultVoice: String?

    public init(
        voices: [String], streamingAudioOut: Bool, outputSampleRate: Double,
        supportsVoiceInstructions: Bool = false, inputCharacterLimit: Int = 0,
        defaultVoice: String? = nil
    ) {
        self.voices = voices
        self.streamingAudioOut = streamingAudioOut
        self.outputSampleRate = outputSampleRate
        self.supportsVoiceInstructions = supportsVoiceInstructions
        self.inputCharacterLimit = inputCharacterLimit
        self.defaultVoice = defaultVoice
    }
}
