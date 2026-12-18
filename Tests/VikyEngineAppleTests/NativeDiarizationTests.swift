import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite("Native meeting diarization")
struct NativeDiarizationTests {
    @Test("each lane diarizes its own stream and only the system lane embeds voices")
    func lanesAreIndependent() async throws {
        let models = MeetingDiarizationModels(
            backend: MeetingLabellingBackend(
                makeDiarizer: { CountingDiarizer() }, makeEmbedder: { FixedEmbedder() }))
        let system = try await models.makeLane(for: .system)
        let microphone = try await models.makeLane(for: .microphone)

        #expect(system.slotCount == 2)
        #expect(system.frameSeconds == 0.5)
        #expect(try await system.append([0.5, 0.5]) == [2, 0])
        #expect(try await microphone.append([0.5]) == [1, 0])
        #expect(try await system.finish() == [2, 1])

        #expect(system.embedsVoices)
        #expect(try await system.embedding(for: [1]) == [1, 0])
        #expect(!microphone.embedsVoices)
        await #expect {
            try await microphone.embedding(for: [1])
        } throws: { error in
            (error as? EngineFailure)?.code == "meeting-embedder-unavailable"
        }
    }

    @Test("an embedder that cannot open leaves the lane diarizing without voices")
    func embedderFailureIsNotFatal() async throws {
        let models = MeetingDiarizationModels(
            backend: MeetingLabellingBackend(
                makeDiarizer: { CountingDiarizer() }, makeEmbedder: { throw CancellationError() }))
        let lane = try await models.makeLane(for: .system)
        #expect(!lane.embedsVoices)
        #expect(try await lane.append([0.5]) == [1, 0])
    }
}

private actor CountingDiarizer: MeetingStreamingDiarizer {
    nonisolated let slotCount = 2
    nonisolated let frameSeconds = 0.5
    private var samples = 0

    func append(_ samples: [Float]) -> [Float] {
        self.samples += samples.count
        return [Float(self.samples), 0]
    }

    func finish() -> [Float] { [Float(samples), 1] }
}

private struct FixedEmbedder: MeetingSpeakerEmbedder {
    func embedding(for samples: [Float]) -> [Float] { [1, 0] }
}
