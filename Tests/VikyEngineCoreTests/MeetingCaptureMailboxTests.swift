import Testing
import VikyEngineCore

@Suite struct MeetingCaptureMailboxTests {
    @Test func captureConsumerCanDrainTheFullSampleBudget() async throws {
        let mailbox = MeetingCaptureMailbox(capacitySamples: 4)
        #expect(
            mailbox.offer(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [0, 1, 2, 3], startSample: 0),
                    captureStartSeconds: 0, captureEndSeconds: 0.00025)))
        #expect(mailbox.bufferedSamples == 4)
        #expect((try await mailbox.next())?.chunk.samples == [0, 1, 2, 3])
    }

    @Test func captureOverflowNamesTheExactAskedSamples() async {
        let mailbox = MeetingCaptureMailbox(capacitySamples: 4)
        #expect(
            mailbox.offer(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [0, 1, 2, 3], startSample: 0),
                    captureStartSeconds: 0, captureEndSeconds: 0.00025)))
        #expect(
            !mailbox.offer(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [4, 5], startSample: 4),
                    captureStartSeconds: 0.00025, captureEndSeconds: 0.000375)))
        #expect(mailbox.lastFailure?.message == "max_buffered_samples=4, buffered_samples=4, asked_samples=2")
    }
}
