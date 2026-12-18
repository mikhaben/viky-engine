import Foundation
import VikyEngineCore

public struct MeetingDiarizationModels: Sendable {
    private let backend: MeetingLabellingBackend

    package init(backend: MeetingLabellingBackend) {
        self.backend = backend
    }

    public static func load(
        diarizerRootDirectory: URL, embedderModelsDirectory: URL? = nil
    ) async throws -> MeetingDiarizationModels {
        MeetingDiarizationModels(
            backend: try await MeetingLabellingBackend.production(diarizerRootDirectory, embedderModelsDirectory))
    }

    public func makeLane(for source: MeetingAudioSource) async throws -> MeetingLaneDiarizer {
        let diarizer = try await backend.makeDiarizer()
        let embedder = source == .system ? try? await backend.makeEmbedder?() : nil
        return MeetingLaneDiarizer(diarizer: diarizer, embedder: embedder)
    }
}

public struct MeetingLaneDiarizer: Sendable {
    private let diarizer: any MeetingStreamingDiarizer
    private let embedder: (any MeetingSpeakerEmbedder)?

    init(diarizer: any MeetingStreamingDiarizer, embedder: (any MeetingSpeakerEmbedder)?) {
        self.diarizer = diarizer
        self.embedder = embedder
    }

    public var slotCount: Int { diarizer.slotCount }
    public var frameSeconds: Double { diarizer.frameSeconds }
    public var embedsVoices: Bool { embedder != nil }

    public func append(_ samples: [Float]) async throws -> [Float] {
        try await diarizer.append(samples)
    }

    public func finish() async throws -> [Float] {
        try await diarizer.finish()
    }

    public func embedding(for samples: [Float]) async throws -> [Float] {
        guard let embedder else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "meeting-embedder-unavailable",
                message: "this lane has no voice embedder; check embedsVoices before asking for an embedding")
        }
        return try await embedder.embedding(for: samples)
    }
}
