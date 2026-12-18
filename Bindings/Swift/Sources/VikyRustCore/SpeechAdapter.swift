import Foundation
import VikyEngineAppleSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore

public enum SpeechAdapter: Sendable {
    case engine(any TTSEngine)
    case native(NativeSynthesis)
    case cloud(CloudSpeech)

    func frames(
        _ request: TTSRequest, send: @escaping CloudSpeech.Send
    ) -> AsyncThrowingStream<TTSChunk, Error> {
        switch self {
        case .engine(let engine): engine.synthesize(request)
        case .native(let synthesis): synthesis.frames(request)
        case .cloud(let speech): speech.frames(request, send: send)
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

    static let sendOnce: Send = { request, timeout in
        try await STTHTTP.sendOnce(request, timeout: timeout, module: .tts)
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

    func frames(_ request: TTSRequest, send: @escaping Send) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    continuation.yield(try await synthesize(request, send: send))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    private func synthesize(_ request: TTSRequest, send: Send) async throws -> TTSChunk {
        let call = try SpeechCloudBridge.plan(self, for: request)
        var urlRequest = URLRequest(url: call.url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(call.credential.prefix + apiKey, forHTTPHeaderField: call.credential.field)
        urlRequest.httpBody = call.body

        let response = try await send(urlRequest, call.timeout)
        try Task.checkCancellation()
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
