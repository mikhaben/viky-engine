import Foundation
import VikyEngineCore

/// Decodes speaker turns with a batch decoder, one turn at a time. Both lanes of a meeting share
/// one instance, so one batch model is resident and the lanes' turns queue behind each other.
public actor MeetingTurnDecoder {
    private let makeDecoder: MeetingEnhancer.DecoderFactory
    private let corrector: VocabularyCorrector?
    private var engine: (any STTEngine)?
    private var tail: Task<Void, Never>?

    public init(makeDecoder: @escaping MeetingEnhancer.DecoderFactory, vocabulary: [String]) {
        self.makeDecoder = makeDecoder
        self.corrector = vocabulary.isEmpty ? nil : VocabularyCorrector(terms: vocabulary)
    }

    /// Decodes one turn (16 kHz mono); prepares the engine lazily once; keeps the last `.final`;
    /// applies the vocabulary corrector when vocabulary is non-empty. Throws the engine's failure.
    /// Calls run strictly in arrival order, never overlapping on the engine.
    public func decode(_ samples: [Float]) async throws -> String {
        let previous = tail
        let work = Task { () async throws -> String in
            await previous?.value
            try Task.checkCancellation()
            return try await self.run(samples)
        }
        tail = Task { _ = try? await work.value }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private func run(_ samples: [Float]) async throws -> String {
        let engine: any STTEngine
        if let existing = self.engine {
            engine = existing
        } else {
            let candidate = try makeDecoder()
            try await candidate.prepare()
            self.engine = candidate
            engine = candidate
        }
        var final: STTResult?
        for try await result in engine.transcribe(.samples(samples, sampleRate: 16_000))
        where result.state == .final {
            final = result
        }
        guard let final else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "meeting-turn-no-final",
                message: "turn decoder returned no final result for samples=\(samples.count)")
        }
        let text = final.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return corrector?.correct(text) ?? text
    }
}
