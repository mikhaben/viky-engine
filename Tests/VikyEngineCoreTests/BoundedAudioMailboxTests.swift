import Testing
import VikyEngineCore

@Suite struct BoundedAudioMailboxTests {
    @Test func offerReportsMeasuredOverflow() {
        let mailbox = BoundedAudioMailbox(capacitySamples: 4)
        #expect(mailbox.offer([0, 1, 2, 3]))
        #expect(!mailbox.offer([4, 5]))
        #expect(mailbox.lastOverflow?.message == "max_buffered_samples=4, buffered_samples=4, asked_samples=2")
    }

    @Test func consumerDrainsAndFinishEndsMailbox() async throws {
        let mailbox = BoundedAudioMailbox(capacitySamples: 4)
        try mailbox.offerChecked([1, 2])
        #expect(try await mailbox.next() == [1, 2])
        mailbox.finish()
        #expect(try await mailbox.next() == nil)
    }

    @Test func sendWakesConsumerWaitingBeforeTheSend() async throws {
        let mailbox = BoundedAudioMailbox(capacitySamples: 4)
        let consumer = Task { try await mailbox.next() }
        await Task.yield()
        try await mailbox.send([1, 2, 3])
        #expect(try await consumer.value == [1, 2, 3])
        #expect(mailbox.bufferedSamples == 0)
    }

    @Test func sendWaitsForPartialCapacityAndWakesAfterDrain() async throws {
        let mailbox = BoundedAudioMailbox(capacitySamples: 4)
        try mailbox.offerChecked([1, 2, 3])
        let sender = Task { try await mailbox.send([4]) }
        await Task.yield()
        #expect(!sender.isCancelled)
        #expect(try await mailbox.next() == [1, 2, 3])
        try await sender.value
        #expect(try await mailbox.next() == [4])
    }

    @Test func oversizedSendFailsWithCapBufferedAndAsked() async {
        let mailbox = BoundedAudioMailbox(capacitySamples: 4)
        do {
            try await mailbox.send([1, 2, 3, 4, 5])
            Issue.record("oversized send unexpectedly succeeded")
        } catch {
            #expect(error.code == "meeting-audio-mailbox-overflow")
            #expect(error.message == "max_buffered_samples=4, buffered_samples=0, asked_samples=5")
        }
    }

    @Test func cancellingAWaitingSendClosesTheMailboxExplicitly() async throws {
        let mailbox = BoundedAudioMailbox(capacitySamples: 2)
        try mailbox.offerChecked([1, 2])
        let sender = Task { () -> EngineFailure? in
            do {
                try await mailbox.send([3])
                return nil
            } catch let failure as EngineFailure {
                return failure
            } catch {
                return EngineFailure(module: .stt, kind: .recoverable, code: "unexpected", message: "\(error)")
            }
        }
        await Task.yield()
        sender.cancel()
        let failure = try #require(await sender.value)
        #expect(failure.code == "meeting-audio-mailbox-cancelled")
        #expect(try await mailbox.next() == [1, 2])
        do {
            _ = try await mailbox.next()
            Issue.record("cancelled mailbox unexpectedly remained open")
        } catch let nextFailure as EngineFailure {
            #expect(nextFailure.code == "meeting-audio-mailbox-cancelled")
        }
    }

    @Test func replayStyleProducerCanFillTheEntireMeasuredBudgetBeforeWaiting() async throws {
        let mailbox = BoundedAudioMailbox(capacitySamples: 8)
        try await mailbox.send(Array(0..<8).map(Float.init))
        let sender = Task { try await mailbox.send([8]) }
        await Task.yield()
        #expect(try await mailbox.next() == Array(0..<8).map(Float.init))
        try await sender.value
        #expect(try await mailbox.next() == [8])
    }
}
