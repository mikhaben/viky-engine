import Foundation
internal import VikyBridge
import VikyEngineCore

struct PlannedSpeechCall {
    let url: URL
    let body: Data
    let timeout: Duration
    let credential: (field: String, prefix: String)
}

enum ReadSpeechAudio {
    case responseBody(fileExtension: String)
    case container(Data, fileExtension: String)
    case samples(TTSChunk)
}

enum SpeechCloudBridge {
    static func plan(_ speech: CloudSpeech, for request: TTSRequest) throws(EngineFailure) -> PlannedSpeechCall {
        let arena = BridgeArena()
        var selection = VeSpeechSelection()
        selection.provider = speech.provider.bridgeTag
        selection.has_api_key = speech.apiKey.isEmpty ? 0 : 1
        selection.model = arena.text(speech.model)
        selection.voice = arena.text(speech.voice)
        selection.style = arena.text(speech.style)
        selection.text = arena.text(request.text)
        selection.requested_voice = arena.text(request.voice)

        var call = VeSpeechCall()
        defer { ve_speech_release_call(&call) }
        let status = withExtendedLifetime(arena) { ve_speech_plan(&selection, &call) }
        try check(status, call.failure)
        guard let url = URL(string: call.url.required) else {
            preconditionFailure("the Rust bridge planned a speech request with an unusable URL")
        }
        return PlannedSpeechCall(
            url: url,
            body: Data(call.body.required.utf8),
            timeout: .seconds(call.timeout_seconds),
            credential: credential(call.credential))
    }

    static func read(_ response: Data, from provider: CloudSpeech.Provider) throws(EngineFailure) -> ReadSpeechAudio {
        var audio = VeSpeechAudio()
        defer { ve_speech_release_audio(&audio) }
        let status = response.withUnsafeBytes { bytes in
            let bytes = bytes.bindMemory(to: UInt8.self)
            return ve_speech_read_audio(provider.bridgeTag, bytes.baseAddress, UInt64(bytes.count), &audio)
        }
        try check(status, audio.failure)
        switch audio.kind {
        case VE_SPEECH_AUDIO_RESPONSE_BODY:
            return .responseBody(fileExtension: audio.file_extension.required)
        case VE_SPEECH_AUDIO_CONTAINER:
            let bytes = UnsafeBufferPointer(start: audio.bytes, count: Int(audio.byte_count))
            return .container(Data(bytes), fileExtension: audio.file_extension.required)
        case VE_SPEECH_AUDIO_SAMPLES:
            let samples = UnsafeBufferPointer(start: audio.samples.data, count: Int(audio.samples.count))
            return .samples(TTSChunk(samples: Array(samples), sampleRate: audio.sample_rate))
        default: unknownTag(audio.kind, "speech audio")
        }
    }

    private static func check(_ status: Int32, _ failure: UnsafePointer<VeFailure>?) throws(EngineFailure) {
        switch status {
        case VE_STATUS_OK:
            return
        case VE_STATUS_POLICY_REJECTED:
            guard let failure else {
                preconditionFailure("the Rust bridge refused cloud speech without naming the reason")
            }
            throw EngineFailure(failure.pointee)
        case VE_STATUS_POISONED:
            throw EngineFailure(
                module: .tts, kind: .recoverable, code: "tts-bridge-failed",
                message: "cloud speech hit an internal error while preparing or reading a request")
        default:
            preconditionFailure("the Rust bridge refused cloud speech with status \(status)")
        }
    }

    private static func credential(_ tag: UInt32) -> (field: String, prefix: String) {
        switch tag {
        case VE_SPEECH_CREDENTIAL_AUTHORIZATION_BEARER: ("Authorization", "Bearer ")
        case VE_SPEECH_CREDENTIAL_XI_API_KEY: ("xi-api-key", "")
        case VE_SPEECH_CREDENTIAL_X_GOOG_API_KEY: ("x-goog-api-key", "")
        default: unknownTag(tag, "speech credential")
        }
    }
}

extension CloudSpeech.Provider {
    fileprivate var bridgeTag: UInt32 {
        switch self {
        case .openAI: VE_SPEECH_PROVIDER_OPENAI
        case .openRouter: VE_SPEECH_PROVIDER_OPENROUTER
        case .xAI: VE_SPEECH_PROVIDER_XAI
        case .elevenLabs: VE_SPEECH_PROVIDER_ELEVENLABS
        case .google: VE_SPEECH_PROVIDER_GOOGLE
        }
    }
}
