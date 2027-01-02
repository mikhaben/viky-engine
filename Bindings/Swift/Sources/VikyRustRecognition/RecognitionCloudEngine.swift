import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore
import VikyRustCore

public struct RustCloudSTTEngine: STTEngine {
    public enum Route: Sendable {
        case openAICompatible(STTWireDescriptor, baseURL: URL, model: String)
        case elevenLabs(model: String)
        case xai
    }

    public typealias Send = @Sendable (URLRequest, Duration) async throws -> Data
    public typealias RetryWait = @Sendable (Duration) async throws -> Void

    public let id: ModuleID
    public let capabilities: STTCapabilities

    private let work: RecognitionConfig.Work
    private let languages: STTLanguageSupport
    private let model: String?
    private let requiresKey: Bool
    private let privateParts: PrivateURLParts
    private let apiKey: String
    private let hints: STTHintStore
    private let compress: Bool
    private let wordTimings: WordTimings
    private let speechDetector: RecognitionSpeechDetector?
    private let send: Send
    private let retryWait: RetryWait

    public init(
        route: Route, apiKey: String, hints: STTHintStore = STTHintStore(), compress: Bool = true,
        wordTimings: WordTimings = .off,
        speechDetector: RecognitionSpeechDetector? = nil,
        send: @escaping Send = { request, timeout in
            try await STTHTTP.sendOnce(request, timeout: timeout, module: .stt)
        },
        retryWait: @escaping RetryWait = { try await Task.sleep(for: $0) }
    ) {
        switch route {
        case .openAICompatible(let descriptor, let baseURL, let model):
            let (bareURL, privateParts) = PrivateURLParts.split(baseURL)
            id = ModuleID(rawValue: "openai-compatible")
            work = .openAICompatible(descriptor, baseURL: bareURL)
            languages = descriptor.languageSupport
            requiresKey = descriptor.requiresKey
            self.privateParts = privateParts
            self.model = model
        case .elevenLabs(let model):
            id = ModuleID(rawValue: "elevenlabs")
            work = .elevenLabs
            languages = .elevenLabs
            requiresKey = true
            privateParts = PrivateURLParts()
            self.model = model
        case .xai:
            id = ModuleID(rawValue: "xai")
            work = .xai
            languages = .xai
            requiresKey = true
            privateParts = PrivateURLParts()
            model = nil
        }
        capabilities = STTCapabilities(
            streaming: false, languages: languages.capabilityList, wantsSampleRate: 16_000)
        self.apiKey = apiKey
        self.hints = hints
        self.compress = compress
        self.wordTimings = wordTimings
        self.speechDetector = speechDetector
        self.send = send
        self.retryWait = retryWait
    }

    public func isAvailable() async -> Bool {
        !requiresKey || !apiKey.isEmpty
    }

    public func prepare() async throws(EngineFailure) {}

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        transcribe(audio, progressiveEncoder: nil)
    }

    private func run(
        _ audio: STTAudioSource, hints: STTHints, progressiveEncoder: ProgressiveAACEncoder?
    ) async throws -> STTResult {
        defer { progressiveEncoder?.cancel() }
        let (samples, sampleRate) = try audio.completeTake(for: "RustCloudSTTEngine")
        let take = try RecognitionTake(
            RecognitionConfig(
                work: work, sampleRate: sampleRate, hints: hints, languages: languages, model: model,
                compress: compress, credentialAvailable: !apiKey.isEmpty, detector: speechDetector),
            samples: samples)
        return try await withThrowingTaskGroup(of: Arrival.self) { group in
            defer { group.cancelAll() }
            var uploads: [UInt32: EncodedPart] = [:]
            var pendingProgressive = progressiveEncoder
            var effects = take.opening
            var inFlight = 0
            var words: [WordTiming]?
            while true {
                if inFlight == 0, effects.count == 1, case .encode(let attempt, let range, let format) = effects[0] {
                    let canUseProgressive =
                        format == .aac && range.lowerBound == 0 && range.upperBound == samples.count
                    let encoder = canUseProgressive ? pendingProgressive : nil
                    if canUseProgressive {
                        pendingProgressive = nil
                    } else {
                        pendingProgressive?.cancel()
                        pendingProgressive = nil
                    }
                    let arrival = await encode(
                        samples, range: range, sampleRate: sampleRate, format: format, for: attempt,
                        progressive: encoder)
                    if let part = arrival.encoded { uploads[part.number] = part }
                    effects =
                        Task.isCancelled
                        ? take.step(.cancel) : take.step(arrival.input, evidence: arrival.evidence)
                    continue
                }
                for effect in effects {
                    switch effect {
                    case .encode(let attempt, let range, let format):
                        let canUseProgressive =
                            format == .aac && range.lowerBound == 0 && range.upperBound == samples.count
                        let encoder = canUseProgressive ? pendingProgressive : nil
                        if canUseProgressive {
                            pendingProgressive = nil
                        } else {
                            pendingProgressive?.cancel()
                            pendingProgressive = nil
                        }
                        inFlight += 1
                        group.addTask {
                            await encode(
                                samples, range: range, sampleRate: sampleRate, format: format, for: attempt,
                                progressive: encoder)
                        }
                    case .send(let attempt, let upload):
                        guard let part = uploads[attempt.part] else {
                            preconditionFailure("a recognition take sent part \(attempt.part) before encoding it")
                        }
                        inFlight += 1
                        group.addTask {
                            await answer(
                                to: upload, part: part, allSamples: samples, sampleRate: sampleRate, for: attempt)
                        }
                    case .wait(let attempt, let seconds):
                        inFlight += 1
                        group.addTask {
                            try await retryWait(.seconds(seconds))
                            return Arrival(input: .waitElapsed(attempt))
                        }
                    case .releasePayload(let part): uploads[part] = nil
                    case .abortAttempt: continue
                    case .finish(let completion):
                        var result = try completion.get()
                        if result.words == nil, result.segments == nil { result.words = words }
                        return result
                    case .decode, .abortDecode, .discardAudio, .update, .open, .sendText, .startAudio, .close:
                        preconditionFailure("an upload recognition take asked for a local or realtime effect")
                    }
                }
                guard let arrival = try await group.next() else {
                    preconditionFailure("an upload recognition take stopped without a result")
                }
                inFlight -= 1
                if let part = arrival.encoded { uploads[part.number] = part }
                if case .accepted = arrival.input { words = arrival.words }
                effects =
                    Task.isCancelled
                    ? take.step(.cancel) : take.step(arrival.input, evidence: arrival.evidence)
            }
        }
    }

    private func encode(
        _ samples: [Float], range: Range<Int>, sampleRate: Double, format: RecognitionAudioFormat,
        for attempt: RecognitionAttempt, progressive: ProgressiveAACEncoder?
    ) async -> Arrival {
        do {
            if format == .aac, let progressive, let data = await progressive.finish(expectedSamples: samples.count) {
                return Arrival(
                    input: .encoded(attempt, byteCount: data.count),
                    encoded: EncodedPart(number: attempt.part, data: data, range: range))
            }
            let partSamples =
                range.lowerBound == 0 && range.upperBound == samples.count ? samples : Array(samples[range])
            let data =
                switch format {
                case .aac: try NativeRecognitionAudio.aac(from: partSamples, sampleRate: sampleRate)
                case .wav, .pcm16: try RecognitionBytes.encoded(partSamples, sampleRate: sampleRate, format: format)
                }
            return Arrival(
                input: .encoded(attempt, byteCount: data.count),
                encoded: EncodedPart(number: attempt.part, data: data, range: range))
        } catch {
            return Arrival(input: .encodeFailed(attempt, "\(error)"))
        }
    }

    private func answer(
        to upload: RecognitionUpload, part: EncodedPart, allSamples: [Float], sampleRate: Double,
        for attempt: RecognitionAttempt
    ) async -> Arrival {
        do {
            let body = try await send(request(for: upload, audio: part.data), .seconds(upload.timeoutSeconds))
            var evidence = RecognitionEvidence.unavailable
            if let speechDetector, speechDetector.qualified, Self.responseNeedsSpeechEvidence(body) {
                let slice =
                    part.range.lowerBound == 0 && part.range.upperBound == allSamples.count
                    ? allSamples : Array(allSamples[part.range])
                evidence = await speechDetector.evidence(in: slice, sampleRate: sampleRate)
            }
            return Arrival(
                input: .accepted(attempt, body), evidence: evidence, words: wordTimings.words(in: body))
        } catch let failure as EngineFailure {
            return Arrival(input: .refused(attempt, failure))
        } catch is CancellationError {
            return Arrival(input: .attemptCancelled(attempt))
        } catch {
            let failure = EngineFailure(
                module: .stt, kind: .recoverable, code: "network",
                message: "the transcription request failed before an answer arrived",
                underlying: "\(type(of: error))", retryable: false)
            return Arrival(input: .refused(attempt, failure))
        }
    }

    private static func responseNeedsSpeechEvidence(_ body: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            let text = root["text"] as? String
        else { return true }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func request(for upload: RecognitionUpload, audio: Data) throws(EngineFailure) -> URLRequest {
        guard let url = privateParts.restored(to: upload.url) else {
            throw recognitionFailure(
                code: "stt-invalid-url", message: "the transcription endpoint does not form a valid URL")
        }
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.authorize(with: upload.credential, apiKey: apiKey)
        request.httpBody = RecognitionBytes.formBody(
            boundary: boundary, fields: wordTimings.fields + upload.fields, format: upload.format, audio: audio)
        return request
    }

    private var progressiveSinglePartSeconds: Double? {
        guard compress, !requiresKey || !apiKey.isEmpty else { return nil }
        switch work {
        case .openAICompatible(let descriptor, _):
            return descriptor.segmentSeconds
        case .xai:
            return 600
        default:
            return nil
        }
    }
}

extension RustCloudSTTEngine: ProgressiveUploadEncoding {
    package func beginProgressiveEncoding(sampleRate: Double) -> (any ProgressiveUploadEncoder)? {
        guard let seconds = progressiveSinglePartSeconds, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let limit = Int((seconds * sampleRate).rounded(.down))
        guard limit > 0 else { return nil }
        return ProgressiveAACEncoder(sampleRate: sampleRate, maxSinglePartSamples: limit)
    }

    package func transcribe(
        _ audio: STTAudioSource, progressiveEncoder: (any ProgressiveUploadEncoder)?
    ) -> AsyncThrowingStream<STTResult, Error> {
        let hints = hints.hints
        let encoder = progressiveEncoder as? ProgressiveAACEncoder
        if progressiveEncoder != nil, encoder == nil { progressiveEncoder?.cancel() }
        return recognitionStream { _ in try await run(audio, hints: hints, progressiveEncoder: encoder) }
    }
}

extension URLRequest {
    mutating func authorize(with credential: RecognitionCredential, apiKey: String) {
        switch credential {
        case .none: return
        case .bearer: setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .xiAPIKey: setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        }
    }
}

private struct EncodedPart: Sendable {
    let number: UInt32
    let data: Data
    let range: Range<Int>
}

private struct Arrival: Sendable {
    let input: RecognitionInput
    var evidence = RecognitionEvidence.unavailable
    var encoded: EncodedPart?
    var words: [WordTiming]?
}

private struct PrivateURLParts: Sendable {
    private var user: String?
    private var password: String?
    private var query: String?

    static func split(_ url: URL) -> (bareURL: String, privateParts: PrivateURLParts) {
        var parts = PrivateURLParts()
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return ("", parts) }
        parts.user = components.percentEncodedUser
        parts.password = components.percentEncodedPassword
        parts.query = components.percentEncodedQuery
        components.percentEncodedPassword = nil
        components.percentEncodedUser = nil
        components.percentEncodedQuery = nil
        components.percentEncodedFragment = nil
        return (components.string ?? "", parts)
    }

    func restored(to bareURL: String) -> URL? {
        guard var components = URLComponents(string: bareURL) else { return nil }
        components.percentEncodedUser = user
        components.percentEncodedPassword = password
        components.percentEncodedQuery = query
        return components.url
    }
}
