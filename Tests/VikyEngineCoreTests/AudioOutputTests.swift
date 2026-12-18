import Testing

@testable import VikyEngineCore

struct AudioOutputTests {
    @Test func happyPathReportsEnqueuedSeconds() async throws {
        let output = NullAudioOutput()
        try await output.beginUtterance(sampleRate: 16_000)
        try await output.enqueue([Float](repeating: 0, count: 1_600), sampleRate: 16_000)
        #expect(try await output.finishUtterance() == .rendered(seconds: 0.1))
    }

    @Test func invalidRateUsesStableFailureCode() async {
        let output = NullAudioOutput()
        do {
            try await output.beginUtterance(sampleRate: 0)
            Issue.record("invalid rate unexpectedly succeeded")
        } catch {
            let failure = error
            #expect(failure.code == "audio-output-rate")
            #expect(failure.message.contains("asked_rate=0.0"))
        }
    }

    @Test(arguments: [-1.0, .nan, .infinity, -.infinity])
    func invalidRatesUseStableFailureCode(_ rate: Double) async {
        let output = NullAudioOutput()
        do {
            try await output.beginUtterance(sampleRate: rate)
            Issue.record("invalid rate unexpectedly succeeded")
        } catch {
            let failure = error
            #expect(failure.code == "audio-output-rate")
            #expect(failure.message.contains("asked_rate="))
        }
    }

    @Test func enqueueWithoutAnUtteranceUsesStableFailureCode() async {
        let output = NullAudioOutput()
        do {
            try await output.enqueue([0], sampleRate: 16_000)
            Issue.record("enqueue without an utterance unexpectedly succeeded")
        } catch {
            let failure = error
            #expect(failure.code == "audio-output-no-utterance")
        }
    }

    @Test func doubleBeginUsesStableFailureCode() async throws {
        let output = NullAudioOutput()
        try await output.beginUtterance(sampleRate: 16_000)
        do {
            try await output.beginUtterance(sampleRate: 16_000)
            Issue.record("double begin unexpectedly succeeded")
        } catch {
            let failure = error
            #expect(failure.code == "audio-output-utterance-open")
        }
    }

    @Test func mismatchedChunkRateUsesStableFailureCode() async throws {
        let output = NullAudioOutput()
        try await output.beginUtterance(sampleRate: 16_000)
        do {
            try await output.enqueue([0], sampleRate: 24_000)
            Issue.record("mismatched rate unexpectedly succeeded")
        } catch {
            let failure = error
            #expect(failure.code == "audio-output-rate-mismatch")
            #expect(failure.message.contains("utterance_rate=16000.0"))
            #expect(failure.message.contains("chunk_rate=24000.0"))
        }
    }

    @Test func flushClosesTheUtteranceAndIsIdempotent() async throws {
        let output = NullAudioOutput()
        try await output.beginUtterance(sampleRate: 10)
        try await output.enqueue([0, 0, 0], sampleRate: 10)
        #expect(await output.flush() == 0.3)
        #expect(await output.flush() == 0)
        do {
            try await output.enqueue([0], sampleRate: 10)
            Issue.record("enqueue after flush unexpectedly succeeded")
        } catch {
            let failure = error
            #expect(failure.code == "audio-output-no-utterance")
        }
    }

    @Test func stopImpliesFlushAndIsIdempotent() async throws {
        let output = NullAudioOutput()
        try await output.beginUtterance(sampleRate: 10)
        try await output.enqueue([0, 0], sampleRate: 10)
        await output.stop()
        await output.stop()
        do {
            _ = try await output.finishUtterance()
            Issue.record("finish after stop unexpectedly succeeded")
        } catch {
            let failure = error
            #expect(failure.code == "audio-output-no-utterance")
        }
    }
}
