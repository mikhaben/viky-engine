import VikyEngineAppleMeeting
import VikyEngineCore
import VikyRustCore

struct AppleMeetingLabelling: RustMeetingLabelling {
    let modules: MeetingLabellingModules

    func load() async throws -> any RustMeetingLabeller {
        AppleMeetingLabeller(
            models: try await MeetingDiarizationModels.load(
                diarizerRootDirectory: modules.diarizerRootDirectory,
                embedderModelsDirectory: modules.embedderModelsDirectory),
            decoder: MeetingTurnDecoder(makeDecoder: modules.makeDecoder, vocabulary: modules.vocabulary))
    }
}

private struct AppleMeetingLabeller: RustMeetingLabeller {
    let models: MeetingDiarizationModels
    let decoder: MeetingTurnDecoder

    func makeDiarizer(for source: MeetingAudioSource) async throws -> any RustMeetingDiarizer {
        AppleLaneDiarizer(lane: try await models.makeLane(for: source))
    }

    func decodeTurn(_ samples: [Float]) async throws -> String {
        try await decoder.decode(samples)
    }
}

private struct AppleLaneDiarizer: RustMeetingDiarizer {
    let lane: MeetingLaneDiarizer

    var slotCount: Int { lane.slotCount }
    var frameSeconds: Double { lane.frameSeconds }
    var embedsVoices: Bool { lane.embedsVoices }

    func append(_ samples: [Float]) async throws -> [Float] {
        try await lane.append(samples)
    }

    func finish() async throws -> [Float] {
        try await lane.finish()
    }

    func embedding(for samples: [Float]) async throws -> [Float] {
        try await lane.embedding(for: samples)
    }
}
