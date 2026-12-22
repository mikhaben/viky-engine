import Foundation
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

public enum SpeechAdapter: Sendable {
    case engine(any TTSEngine)
    case native(NativeSynthesis)
    case cloud(CloudSpeech)

    func frames(
        _ request: TTSRequest,
        send: @escaping CloudSpeech.Send,
        stream: @escaping CloudSpeech.StreamSend,
        connectRealtime: @escaping CloudSpeech.RealtimeConnect = CloudSpeech.realtimeConnect,
        realtimeTimeout: Duration? = nil,
        onTranscriptMismatch: (@Sendable (CloudRealtimeTranscriptMismatch) -> Void)? = nil
    ) -> AsyncThrowingStream<TTSChunk, Error> {
        switch self {
        case .engine(let engine): engine.synthesize(request)
        case .native(let synthesis): synthesis.frames(request)
        case .cloud(let speech):
            speech.frames(
                request, send: send, stream: stream, connectRealtime: connectRealtime,
                realtimeTimeout: realtimeTimeout, onTranscriptMismatch: onTranscriptMismatch)
        }
    }

    func cancel(_ request: TTSRequestID) async {
        switch self {
        case .engine(let engine): await engine.cancel(request)
        case .native(let synthesis): await synthesis.cancel(request)
        case .cloud: return
        }
    }
}

public struct CloudSpeech: Sendable {
    public enum Provider: Sendable, CaseIterable {
        case openAI, openRouter, xAI, elevenLabs, google

        fileprivate var name: String {
            switch self {
            case .openAI: "OpenAI"
            case .openRouter: "OpenRouter"
            case .xAI: "xAI"
            case .elevenLabs: "ElevenLabs"
            case .google: "Google"
            }
        }
    }

    typealias Send = @Sendable (URLRequest, Duration) async throws -> Data
    typealias StreamSend = @Sendable (URLRequest, Duration) async throws -> CloudHTTPStream
    typealias RealtimeConnect = @Sendable (URLRequest) -> RealtimeConnection

    static let sendOnce: Send = { request, timeout in
        try await STTHTTP.sendOnce(request, timeout: timeout, module: .tts)
    }

    static let streamOnce: StreamSend = { request, timeout in
        try await CloudSpeechHTTP.streamOnce(request, timeout: timeout)
    }

    static let realtimeConnect: RealtimeConnect = { request in
        RealtimeConnection.open(request)
    }

    static func stream(from send: @escaping Send) -> StreamSend {
        { request, timeout in
            let data = try await send(request, timeout)
            let (chunks, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            if data.isEmpty == false { continuation.yield(data) }
            continuation.finish()
            return CloudHTTPStream(contentType: nil, chunks: chunks)
        }
    }

    public let provider: Provider
    public let model: String
    public let voice: String
    public let style: String?
    let apiKey: String

    public init(provider: Provider, model: String = "", voice: String = "", style: String? = nil, apiKey: String) {
        self.provider = provider
        self.model = model
        self.voice = voice
        self.style = style
        self.apiKey = apiKey
    }

    func frames(
        _ request: TTSRequest,
        send: @escaping Send,
        stream: @escaping StreamSend,
        connectRealtime: @escaping RealtimeConnect = CloudSpeech.realtimeConnect,
        realtimeTimeout: Duration? = nil,
        onTranscriptMismatch: (@Sendable (CloudRealtimeTranscriptMismatch) -> Void)? = nil
    ) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    try await synthesize(
                        request, send: send, stream: stream, connectRealtime: connectRealtime,
                        realtimeTimeout: realtimeTimeout, onTranscriptMismatch: onTranscriptMismatch
                    ) { chunk in
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    private func synthesize(
        _ request: TTSRequest,
        send: Send,
        stream: StreamSend,
        connectRealtime: @escaping RealtimeConnect,
        realtimeTimeout: Duration?,
        onTranscriptMismatch: (@Sendable (CloudRealtimeTranscriptMismatch) -> Void)?,
        yield: @escaping @Sendable (TTSChunk) -> Void
    ) async throws {
        let call = try SpeechCloudBridge.plan(self, for: request)
        if provider == .openAI, call.url.scheme == "wss" || call.url.scheme == "ws" {
            var wsRequest = URLRequest(url: call.url)
            wsRequest.setValue(call.credential.prefix + apiKey, forHTTPHeaderField: call.credential.field)
            let resolvedVoice = resolvedOpenAIVoice(requested: request.voice)
            try await CloudRealtimeSpeech.synthesize(
                request: wsRequest,
                voice: resolvedVoice,
                style: style,
                text: request.text,
                timeout: realtimeTimeout ?? call.timeout,
                connect: connectRealtime,
                onTranscriptMismatch: onTranscriptMismatch,
                yield: yield)
            return
        }
        var urlRequest = URLRequest(url: call.url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(call.credential.prefix + apiKey, forHTTPHeaderField: call.credential.field)
        urlRequest.httpBody = call.body

        switch provider {
        case .openAI, .elevenLabs, .openRouter:
            let response = try await stream(urlRequest, call.timeout)
            try await CloudMP3StreamDecoder.decode(
                response.chunks, source: provider.name, onFirstSound: response.markFirstSound, yield: yield)
        case .google:
            let response = try await stream(urlRequest, call.timeout)
            try await CloudGoogleSSEDecoder.decode(
                response.chunks,
                contentType: response.contentType,
                onFirstSound: response.markFirstSound,
                decodeJSONFallback: { data in try await decodeWhole(data) },
                yield: yield)
        case .xAI:
            let response = try await send(urlRequest, call.timeout)
            try Task.checkCancellation()
            yield(try await decodeWhole(response))
        }
    }

    private func resolvedOpenAIVoice(requested: String?) -> String {
        if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines), requested.isEmpty == false {
            return requested
        }
        let configured = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? "alloy" : configured
    }

    private func decodeWhole(_ response: Data) async throws -> TTSChunk {
        switch try read(response) {
        case .samples(let chunk):
            return chunk
        case .responseBody(let fileExtension):
            return try await NativeSynthesis.decode(
                container: response, fileExtension: fileExtension, source: provider.name)
        case .container(let bytes, let fileExtension):
            return try await NativeSynthesis.decode(
                container: bytes, fileExtension: fileExtension, source: provider.name)
        }
    }

    private func read(_ response: Data) throws(EngineFailure) -> ReadSpeechAudio {
        do {
            return try SpeechCloudBridge.read(response, from: provider)
        } catch {
            var failure = error
            failure.underlying = failure.underlying ?? excerpt(of: response)
            throw failure
        }
    }

    private func excerpt(of response: Data) -> String {
        let start = String(decoding: response.prefix(2_000), as: UTF8.self)
            .replacingOccurrences(of: apiKey, with: "[redacted]")
        return String(Redaction.message(start).prefix(300))
    }
}
