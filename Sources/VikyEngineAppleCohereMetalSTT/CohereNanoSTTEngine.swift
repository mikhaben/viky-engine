import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineCore

extension NativeRecognizer {
    public static func cohereNano(modelDirectory: URL) -> NativeRecognizer {
        NativeRecognizer(
            family: .cohereNano, languages: .cohereNano,
            isAvailable: {
                CohereNanoProvisioner.isSupported && CohereNanoModelCache.isInstalled(in: modelDirectory)
            },
            prepare: { _ async throws(EngineFailure) in
                try await CohereNanoModelCache.shared.load(modelDirectory: modelDirectory)
            },
            decode: { samples, sampleRate, language, prompt in
                let engine = "Cohere Transcribe 2 Nano"
                guard sampleRate == SampleClock.sampleRate else {
                    throw failure(
                        code: "stt-sample-rate-mismatch",
                        message: "\(engine) requires \(SampleClock.sampleRate) Hz audio, got \(sampleRate) Hz")
                }
                try refusePrompt(prompt, engine: engine)
                let code = STTLanguageSupport.cohereNano.resolve(language)
                if let language, code == nil {
                    throw unsupportedLanguage(language, engine: engine)
                }
                try CohereNanoProvisioner.checkSupported()
                guard samples.count >= CohereNanoRecognition.minimumSamples else {
                    throw failure(
                        code: "stt-audio-too-short",
                        message: "\(engine) needs \(CohereNanoRecognition.minimumSamples) samples, got \(samples.count)"
                    )
                }
                return try await CohereNanoModelCache.shared.decode(
                    samples, language: code, modelDirectory: modelDirectory)
            })
    }
}

enum CohereNanoRecognition {
    static let minimumSamples = 2 * 160
    static let windowSeconds: Double = 35

    static func decode(
        _ samples: [Float], language: String?,
        transcribe: (_ chunk: [Float], _ code: String) throws -> (text: String, words: [NativeWord])
    ) throws -> NativeDecodeResult {
        try Task.checkCancellation()
        let sampleRate = SampleClock.sampleRate
        let chunks = STTSegmentation.plan(samples: samples, sampleRate: sampleRate, segmentSeconds: windowSeconds)
        var texts: [String] = []
        var words: [NativeWord] = []
        for chunk in chunks {
            try Task.checkCancellation()
            let window = chunk.count == samples.count ? samples : Array(samples[chunk])
            let result = try transcribe(window, language ?? "auto")
            try Task.checkCancellation()
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { texts.append(text) }
            let offset = Double(chunk.lowerBound) / sampleRate
            words += result.words.map { word in
                NativeWord(
                    text: word.text, startSeconds: word.startSeconds + offset,
                    endSeconds: word.endSeconds.map { $0 + offset }, confidence: word.confidence)
            }
        }
        let separator = language == "zh" || language == "ja" ? "" : " "
        return NativeDecodeResult(
            text: texts.joined(separator: separator), language: language, words: words.isEmpty ? nil : words)
    }
}

public struct CohereNanoSTTEngine: STTEngine {
    public let id = CohereNanoArtifacts.family
    public static let languageSupport = STTLanguageSupport.cohereNano
    public let capabilities = STTCapabilities(
        streaming: false, languages: CohereNanoSTTEngine.languageSupport.capabilityList,
        wantsSampleRate: SampleClock.sampleRate)

    private let recognizer: NativeRecognizer
    private let hints: STTHintStore

    public init(modelDirectory: URL, hints: STTHintStore = STTHintStore()) {
        self.recognizer = .cohereNano(modelDirectory: modelDirectory)
        self.hints = hints
    }

    public func isAvailable() async -> Bool {
        recognizer.isAvailable()
    }

    public func prepare() async throws(EngineFailure) {
        try await recognizer.prepare(warmup: false)
    }

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let hints = hints.hints
        return STTSingleShot.stream {
            let batch = try STTSingleShot.batchSamples(from: audio, engine: "CohereNanoSTTEngine")
            let result = try await recognizer.decode(
                samples: batch.samples, sampleRate: batch.sampleRate,
                language: Self.languageSupport.resolve(hints.language))
            let terms = STTPromptComposer.cleanedTerms(hints.terms)
            let transcript = terms.isEmpty ? result.text : VocabularyCorrector(terms: terms).correct(result.text)
            let words = result.words?.compactMap { word -> WordTiming? in
                guard let end = word.endSeconds else { return nil }
                return WordTiming(word: word.text, start: word.startSeconds, end: end)
            }
            try Task.checkCancellation()
            return STTResult(text: transcript, state: .final, language: result.language, words: words)
        }
    }
}
