import Testing
import VikyEngineCore

@testable import VikyRustCore

@Suite(.timeLimit(.minutes(1)))
struct CaptureTimingTests {
    private let microphone = ScriptedMicrophone()

    @Test
    func theOriginIsTheFirstSampleLeftAfterALeadingPause() async throws {
        let input = try take()
        let chunks = try await input.start()
        #expect(input.setPaused(true))
        microphone.setClock(samples: 240)
        #expect(input.setPaused(false))
        #expect(input.captureTiming == CaptureTiming())

        for _ in 0..<3 { microphone.send(160) }
        await input.stop()

        #expect(await everything(in: chunks) == [rampChunk(240..<320), rampChunk(320..<480)])
        #expect(input.captureTiming == measured(from: 15_000_000, maximumOffset: 0))
    }

    @Test
    func anUntimedFirstPacketLeavesTheOriginUnknown() async throws {
        let input = try take()
        _ = try await input.start()
        microphone.send(160, hasCaptureTime: false)
        microphone.send(160)
        await input.stop()

        #expect(input.captureTiming == CaptureTiming())
    }

    @Test
    func theOriginOutlivesStopAndResetsWithTheNextTake() async throws {
        let first = measured(from: 10_000_000, maximumOffset: 0)
        let input = try take()
        microphone.loseSamples(160)
        let chunks = try await input.start()
        var reader = chunks.makeAsyncIterator()
        microphone.send(160)
        #expect(await reader.next() == rampChunk(160..<320))
        #expect(input.captureTiming == first)
        microphone.send(160)
        await input.stop()
        await input.cancel()
        #expect(input.captureTiming == first)

        _ = try await input.start()
        #expect(input.captureTiming == CaptureTiming())
        microphone.send(160)
        await input.stop()
        #expect(input.captureTiming == measured(from: 30_000_000, maximumOffset: 0))
    }

    @Test(arguments: Interruption.allCases)
    func aSampleGapOrUnknownTimeEndsTheMeasurementForTheRestOfTheTake(_ interruption: Interruption) async throws {
        let input = try take()
        let chunks = try await input.start()
        var reader = chunks.makeAsyncIterator()
        microphone.loseSamples(160)
        microphone.send(160)
        _ = await reader.next()
        #expect(input.captureTiming == measured(from: 10_000_000, maximumOffset: 0))

        switch interruption {
        case .pause:
            #expect(input.setPaused(true))
            microphone.setClock(samples: 400)
            #expect(input.setPaused(false))
            microphone.send(160)
        case .lostSamples:
            microphone.loseSamples(1)
        case .missingTime:
            microphone.send(160, hasCaptureTime: false)
        }
        microphone.send(160)
        microphone.send(160)
        await input.stop()

        #expect(input.captureFailure == nil)
        #expect(input.captureTiming == measured(from: 10_000_000, maximumOffset: nil))
    }

    @Test
    func aTimeJumpWithoutASampleGapIsMeasuredAndKeptAsTheMaximum() async throws {
        let input = try take()
        _ = try await input.start()
        microphone.send(160)
        microphone.rebuild(on: headset)
        microphone.delayCapture(nanoseconds: 10_000_000)
        microphone.send(160)
        microphone.hastenCapture(nanoseconds: 10_000_000)
        microphone.send(160)
        await input.stop()

        #expect(input.captureFailure == nil)
        #expect(input.captureTiming == measured(from: 0, maximumOffset: 10_000_000))
    }

    @Test
    func smallDelaysAddUpFromTheOrigin() async throws {
        let input = try take()
        _ = try await input.start()
        microphone.send(160)
        for _ in 0..<3 {
            microphone.delayCapture(nanoseconds: sampleNanoseconds)
            microphone.send(160)
        }
        await input.stop()

        #expect(input.captureTiming == measured(from: 0, maximumOffset: 187_500))
    }

    @Test
    func aClippedStartBeyondTheClockRangeIsUnknown() async throws {
        let input = try take()
        let chunks = try await input.start()
        #expect(input.setPaused(true))
        microphone.setClock(samples: .max / sampleNanoseconds)
        #expect(input.setPaused(false))
        microphone.delayCapture(nanoseconds: .max - 61_615)
        microphone.send(160)
        await input.stop()

        #expect(await everything(in: chunks) == [rampChunk(1..<160)])
        #expect(input.captureTiming == CaptureTiming())
    }

    @Test
    func audioRunningPastTheClockRangeIsNotMeasured() async throws {
        let input = try take()
        _ = try await input.start()
        microphone.delayCapture(nanoseconds: .max - 1_000_000)
        microphone.send(160)
        await input.stop()

        #expect(input.captureTiming == measured(from: .max - 1_000_000, maximumOffset: nil))
    }

    @Test
    func audioTheTakeRefusedSetsNoOrigin() async throws {
        let input = try take(capacitySamples: 100)
        let chunks = try await input.start()
        microphone.send(160)

        #expect(await everything(in: chunks).isEmpty)
        #expect(input.captureFailure?.code == "input-audio-overflow")
        #expect(input.captureTiming == CaptureTiming())
        await input.stop()
    }

    enum Interruption: CaseIterable {
        case pause, lostSamples, missingTime
    }

    private func measured(from origin: UInt64?, maximumOffset: UInt64?) -> CaptureTiming {
        CaptureTiming(firstSampleNanoseconds: origin, maximumObservedOffsetNanoseconds: maximumOffset)
    }

    private func take(capacitySamples: Int = 16_000) throws -> LeasedAudioInput {
        try LeasedAudioInput(
            arbiter: InputArbiter(), source: microphone.makeSource(), capacitySamples: capacitySamples)
    }
}
