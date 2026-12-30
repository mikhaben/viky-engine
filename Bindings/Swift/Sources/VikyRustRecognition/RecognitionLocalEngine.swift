import VikyEngineAppleSTTSupport
import VikyEngineCore

public typealias RecognitionDecode = NativeRecognizer.Decode

public struct RustLocalSTTEngine: STTEngine {
    public let id: ModuleID
    public let capabilities: STTCapabilities

    private let work: RecognitionConfig.Work
    private let languages: STTLanguageSupport
    private let defaultLanguage: String?
    private let hints: STTHintStore
    private let warmup: Bool
    private let speechDetector: RecognitionSpeechDetector?
    private let recognizer: NativeRecognizer

    public init(
        recognizer: NativeRecognizer, hints: STTHintStore = STTHintStore(), streaming: Bool = false,
        warmup: Bool = true, speechDetector: RecognitionSpeechDetector? = nil
    ) {
        var streams = false
        var defaultLanguage: String?
        switch recognizer.family {
        case .parakeet:
            streams = streaming
            work = .parakeet(streaming: streaming)
        case .whisperKit:
            work = .whisperKit
        case .cohere:
            work = .cohere
            defaultLanguage = "en"
        case .cohereNano:
            streams = streaming
            work = .cohereNano(streaming: streaming)
        }
        id = ModuleID(rawValue: recognizer.family.rawValue)
        languages = recognizer.languages
        capabilities = STTCapabilities(
            streaming: streams, languages: languages.capabilityList, wantsSampleRate: 16_000)
        self.defaultLanguage = defaultLanguage
        self.hints = hints
        self.warmup = warmup && !streams
        self.speechDetector = speechDetector
        self.recognizer = recognizer
    }

    public func isAvailable() async -> Bool {
        recognizer.isAvailable()
    }

    public func prepare() async throws(EngineFailure) {
        try await recognizer.prepare(warmup: warmup)
    }

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let hints = hints.hints
        return recognitionStream { emit in try await run(audio, hints: hints, emit: emit) }
    }

    private func run(
        _ audio: STTAudioSource, hints: STTHints, emit: @Sendable (STTResult) -> Void
    ) async throws -> STTResult {
        if capabilities.streaming, case .stream(let chunks, let sampleRate) = audio {
            return try await stream(chunks, sampleRate: sampleRate, hints: hints, emit: emit)
        }
        let (samples, sampleRate) = try audio.completeTake(for: "RustLocalSTTEngine")
        let batchWork: RecognitionConfig.Work =
            switch work {
            case .parakeet: .parakeet(streaming: false)
            case .cohereNano: .cohereNano(streaming: false)
            default: work
            }
        let take = try RecognitionTake(
            config(for: batchWork, sampleRate: sampleRate, hints: hints), samples: samples)
        var window = RecordedWindow(samples: samples)
        let settled = try await settle(
            take.opening, of: take, window: &window, sampleRate: sampleRate, decodedTake: samples, emit: emit)
        guard let settled else { preconditionFailure("a batch recognition take ended without a result") }
        return settled
    }

    private func stream(
        _ chunks: AsyncStream<[Float]>, sampleRate: Double, hints: STTHints, emit: @Sendable (STTResult) -> Void
    ) async throws -> STTResult {
        let take = try RecognitionTake(config(for: work, sampleRate: sampleRate, hints: hints))
        var window = RecordedWindow(samples: [], tracksSignal: true)
        for await chunk in chunks {
            window.append(chunk)
            let settled = try await settle(
                take.step(.audio(chunk.count)), of: take, window: &window, sampleRate: sampleRate, emit: emit)
            if let settled { return settled }
        }
        let settled = try await settle(
            take.step(Task.isCancelled ? .cancel : .audioEnded), of: take, window: &window,
            sampleRate: sampleRate, emit: emit)
        guard let settled else { preconditionFailure("a streaming recognition take ended without a result") }
        return settled
    }

    private func settle(
        _ effects: [RecognitionEffect], of take: RecognitionTake, window: inout RecordedWindow,
        sampleRate: Double, decodedTake: [Float] = [], emit: @Sendable (STTResult) -> Void
    ) async throws -> STTResult? {
        var effects = effects
        while true {
            var following: [RecognitionEffect] = []
            for effect in effects {
                switch effect {
                case .decode(let request):
                    let (input, evidence) = await perform(
                        request, on: window, sampleRate: sampleRate, skipsDigitalSilence: decodedTake.isEmpty)
                    following += take.step(input, samples: decodedTake, evidence: evidence)
                case .discardAudio(let before): window.discard(before: before)
                case .update(let result): emit(result)
                case .abortDecode: continue
                case .finish(let completion): return try completion.get()
                case .encode, .send, .wait, .abortAttempt, .releasePayload, .open, .sendText, .startAudio, .close:
                    preconditionFailure("a local recognition take asked for a remote effect")
                }
            }
            guard !following.isEmpty else { return nil }
            effects = following
        }
    }

    private func perform(
        _ request: RecognitionDecodeRequest, on window: RecordedWindow, sampleRate: Double,
        skipsDigitalSilence: Bool
    ) async -> (RecognitionInput, RecognitionEvidence) {
        guard !Task.isCancelled else { return (.cancel, .unavailable) }
        do {
            let decoded =
                if skipsDigitalSilence, window.isAllZero(request.samples) {
                    NativeDecodeResult(text: "", confidence: 0)
                } else {
                    try await recognizer.decode(
                        samples: window.padded(request.samples, trailingSilence: request.trailingSilence),
                        sampleRate: sampleRate, language: request.language, prompt: request.prompt)
                }
            guard !Task.isCancelled else { return (.cancel, .unavailable) }
            var evidence = RecognitionEvidence.unavailable
            if let speechDetector, decoded.text.allSatisfy(\.isWhitespace) {
                evidence = await speechDetector.evidence(in: window.array(for: request.samples), sampleRate: sampleRate)
            }
            return (.decoded(request.operation, decoded), evidence)
        } catch {
            if Task.isCancelled { return (.cancel, .unavailable) }
            switch error {
            case is CancellationError: return (.decodeCancelled(request.operation), .unavailable)
            case let failure as EngineFailure: return (.decodeFailed(request.operation, failure), .unavailable)
            default:
                let failure = recognitionFailure(
                    code: "stt-decode-failed", message: "the local model failed to decode the take",
                    underlying: "\(error)")
                return (.decodeFailed(request.operation, failure), .unavailable)
            }
        }
    }

    private func config(
        for work: RecognitionConfig.Work, sampleRate: Double, hints: STTHints
    ) -> RecognitionConfig {
        RecognitionConfig(
            work: work, sampleRate: sampleRate, hints: hints, languages: languages,
            defaultLanguage: defaultLanguage, detector: speechDetector)
    }
}

private struct RecordedWindow {
    private var samples: [Float]
    private var start = 0
    private let tracksSignal: Bool
    private var lastNonZeroSample: Int?

    init(samples: [Float], tracksSignal: Bool = false) {
        self.samples = samples
        self.tracksSignal = tracksSignal
        if tracksSignal { self.lastNonZeroSample = Self.lastNonZeroIndex(in: samples) }
    }

    subscript(range: Range<Int>) -> ArraySlice<Float> {
        samples[(range.lowerBound - start)..<(range.upperBound - start)]
    }

    func isAllZero(_ range: Range<Int>) -> Bool {
        if tracksSignal {
            guard let last = lastNonZeroSample, last >= range.lowerBound else { return true }
            if range.upperBound >= start + samples.count { return false }
        }
        return self[range].allSatisfy { $0 == 0 }
    }

    func array(for range: Range<Int>) -> [Float] {
        if range.lowerBound == start, range.upperBound == start + samples.count { return samples }
        return Array(self[range])
    }

    func padded(_ range: Range<Int>, trailingSilence: Int) -> [Float] {
        if trailingSilence == 0, range.lowerBound == start, range.upperBound == start + samples.count {
            return samples
        }
        let slice = self[range]
        var buffer: [Float] = []
        buffer.reserveCapacity(slice.count + trailingSilence)
        buffer.append(contentsOf: slice)
        buffer.append(contentsOf: repeatElement(0, count: trailingSilence))
        return buffer
    }

    mutating func append(_ chunk: [Float]) {
        if tracksSignal, let last = Self.lastNonZeroIndex(in: chunk) {
            lastNonZeroSample = start + samples.count + last
        }
        samples.append(contentsOf: chunk)
    }

    mutating func discard(before end: Int) {
        samples.removeFirst(end - start)
        start = end
    }

    private static func lastNonZeroIndex(in chunk: [Float]) -> Int? {
        var index = chunk.count
        while index > 0 {
            index -= 1
            if chunk[index] != 0 { return index }
        }
        return nil
    }
}
