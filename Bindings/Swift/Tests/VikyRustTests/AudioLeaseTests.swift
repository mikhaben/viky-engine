import Testing
import VikyEngineCore

@testable import VikyRustCore

struct AudioLeaseTests {
    private let arbiter: InputArbiter

    init() throws {
        arbiter = try InputArbiter()
    }

    @Test(.timeLimit(.minutes(1)))
    func aHeldDeviceIsRefusedUntilItsTakeHasClosed() async throws {
        let first = try take(from: ScriptedMicrophone().makeSource())
        let second = try take(from: ScriptedMicrophone().makeSource())

        _ = try await first.start()
        #expect(await startFailure(of: second)?.code == "input-busy")

        await first.stop()
        _ = try await second.start()
        #expect(await second.boundDeviceUID() == desk.id)
        await second.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aSharedInputRefusesASecondTakeOnAnotherDevice() async throws {
        let microphone = ScriptedMicrophone()
        let source = microphone.makeSource()
        let first = try take(from: source)
        let second = try take(from: source)
        await second.setPreferredDevice(pinned(headset))

        let chunks = try await first.start()
        #expect(await startFailure(of: second)?.code == "input-busy")
        #expect(microphone.log == ["open desk"])

        microphone.send(160)
        await first.stop()
        #expect(await everything(in: chunks) == [rampChunk(0..<160)])
    }

    @Test(.timeLimit(.minutes(1)))
    func lateCallsOnAFinishedTakeCannotReachItsSuccessor() async throws {
        let microphone = ScriptedMicrophone()
        let source = microphone.makeSource()
        let finished = try take(from: source)
        let successor = try take(from: source)

        let earlier = try await finished.start()
        microphone.send(160)
        await finished.stop()
        let chunks = try await successor.start()
        await finished.setPreferredDevice(pinned(headset))
        #expect(finished.setPaused(true) == false)
        await finished.stop()
        await finished.cancel()
        microphone.send(160)
        await successor.stop()

        #expect(await everything(in: earlier) == [rampChunk(0..<160)])
        #expect(await everything(in: chunks) == [rampChunk(160..<320)])
        #expect(successor.captureFailure == nil)
        #expect(microphone.log == ["open desk", "stop", "open desk", "stop"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aPauseRemovesExactlyTheSamplesCapturedDuringIt() async throws {
        let microphone = ScriptedMicrophone()
        let input = try take(from: microphone.makeSource())
        let chunks = try await input.start()

        microphone.setClock(samples: 80)
        #expect(input.setPaused(true))
        microphone.setClock(samples: 200)
        #expect(input.setPaused(false))
        microphone.send(160)
        microphone.send(160)
        await input.stop()

        #expect(await everything(in: chunks) == [rampChunk(0..<80), rampChunk(200..<320)])
        #expect(input.captureOutcome == CaptureOutcome())
    }

    @Test(.timeLimit(.minutes(1)))
    func aPauseRequestedWhileOpeningCoversTheFirstSamples() async throws {
        let opening = AudioGate()
        let microphone = ScriptedMicrophone(openGate: opening)
        let input = try take(from: microphone.makeSource())
        #expect(input.setPaused(true) == false)

        async let starting = input.start()
        await microphone.openEntered.wait()
        #expect(input.setPaused(true))
        await opening.open()
        let chunks = try await starting
        microphone.send(160)
        #expect(input.setPaused(false))
        microphone.send(160)
        await input.stop()

        #expect(await everything(in: chunks) == [rampChunk(160..<320)])
    }

    @Test(.timeLimit(.minutes(1)))
    func stopDeliversEveryAcceptedSampleAndFreesTheBudget() async throws {
        let microphone = ScriptedMicrophone()
        let shared = try AudioSampleBudget(limitSamples: 2_000)
        let input = try take(from: microphone.makeSource(), capacitySamples: 1_000, within: shared)
        let chunks = try await input.start()
        #expect(shared.usedSamples == 1_000)

        for _ in 0..<5 { microphone.send(160) }
        await input.stop()

        #expect(shared.usedSamples == 800)
        #expect(await everything(in: chunks).flatMap(\.samples) == rampChunk(0..<800).samples)
        #expect(shared.usedSamples == 0)
        #expect(input.captureFailure == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelDropsUnreadAudioAndFreesTheDevice() async throws {
        let microphone = ScriptedMicrophone()
        let source = microphone.makeSource()
        let cancelled = try take(from: source)
        let chunks = try await cancelled.start()
        microphone.send(160)
        await cancelled.cancel()

        #expect(await everything(in: chunks).isEmpty)
        #expect(cancelled.captureFailure == nil)
        let next = try take(from: source)
        _ = try await next.start()
        await next.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFailedStartReleasesTheDeviceAndTheNextStartClearsItsFailure() async throws {
        let denied = EngineFailure(module: .audioInput, kind: .recoverable, code: "mic-denied", message: "denied")
        let microphone = ScriptedMicrophone()
        let shared = try AudioSampleBudget(limitSamples: 32_000)
        let input = try take(from: microphone.makeSource(), within: shared)

        microphone.refuseToOpen(denied)
        #expect(await startFailure(of: input) == denied)
        #expect(input.captureFailure == denied)
        #expect(shared.usedSamples == 0)
        await input.stop()
        await input.stop()

        microphone.refuseToOpen(nil)
        _ = try await input.start()
        #expect(input.captureFailure == nil)
        await input.stop()
        #expect(microphone.log == ["open desk", "open desk", "stop"])
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppingWhileOpeningClosesTheMicrophoneBeforeReturning() async throws {
        let opening = AudioGate()
        let microphone = ScriptedMicrophone(openGate: opening)
        let input = try take(from: microphone.makeSource())

        async let failure = startFailure(of: input)
        await microphone.openEntered.wait()
        async let stopping: Void = input.stop()
        while input.setPaused(false) { await Task.yield() }
        await opening.open()
        await stopping

        #expect(await failure?.code == "input-start-stopped")
        #expect(microphone.log == ["open desk", "stop"])
        #expect(await input.boundDeviceUID() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDefaultTakeFollowsTheSystemAndDropsLatePacketsFromTheOldDevice() async throws {
        let microphone = ScriptedMicrophone()
        let input = try take(from: microphone.makeSource())
        let chunks = try await input.start()
        var reader = chunks.makeAsyncIterator()

        microphone.send(160)
        #expect(await reader.next() == rampChunk(0..<160))
        microphone.rebuild(on: headset)
        microphone.send(160)
        #expect(await reader.next() == rampChunk(160..<320))
        #expect(await input.boundDeviceUID() == headset.id)
        microphone.send(160, lateFrom: desk)
        microphone.send(160)
        #expect(await reader.next() == rampChunk(480..<640))

        #expect(await input.boundDeviceUID() == headset.id)
        #expect(input.captureOutcome == CaptureOutcome(lostSamples: 160))
        await input.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aPinnedTakeEndsInsteadOfFollowingAnotherDevice() async throws {
        let microphone = ScriptedMicrophone()
        let input = try take(from: microphone.makeSource())
        await input.setPreferredDevice(pinned(desk))
        let chunks = try await input.start()

        microphone.send(160)
        microphone.rebuild(on: headset)
        microphone.send(160)

        #expect(await everything(in: chunks) == [rampChunk(0..<160)])
        #expect(input.captureFailure?.code == "input-device-changed")
        await input.stop()
        #expect(input.captureFailure?.code == "input-device-changed")
    }

    @Test(.timeLimit(.minutes(1)))
    func aChosenDeviceIsBoundOnlyOnceItsGraphDelivers() async throws {
        let microphone = ScriptedMicrophone()
        let input = try take(from: microphone.makeSource())
        await input.setPreferredDevice(pinned(desk))
        let chunks = try await input.start()
        var reader = chunks.makeAsyncIterator()
        microphone.send(160)
        #expect(await reader.next() == rampChunk(0..<160))
        #expect(await input.boundDeviceUID() == desk.id)

        await input.setPreferredDevice(pinned(headset))
        #expect(await input.boundDeviceUID() == nil)
        microphone.send(160)
        #expect(await reader.next() == rampChunk(160..<320))
        #expect(await input.boundDeviceUID() == nil)

        microphone.rebuild(on: headset)
        microphone.send(160)
        #expect(await reader.next() == rampChunk(320..<480))
        #expect(await input.boundDeviceUID() == headset.id)
        #expect(microphone.log == ["open desk", "select headset"])
        await input.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func anOverflowKeepsAcceptedAudioAndNamesTheLimit() async throws {
        let microphone = ScriptedMicrophone()
        let input = try take(from: microphone.makeSource(), capacitySamples: 320)
        let chunks = try await input.start()

        for _ in 0..<3 { microphone.send(160) }
        await input.stop()

        let failure = try #require(input.captureFailure)
        #expect(failure.code == "input-audio-overflow")
        #expect(failure.message == "max_buffered_samples=320, buffered_samples=320, asked_samples=160")
        #expect(await everything(in: chunks) == [rampChunk(0..<160), rampChunk(160..<320)])
    }

    @Test(.timeLimit(.minutes(1)))
    func aMicrophoneFailureIsReadableAsSoonAsTheStreamEnds() async throws {
        let lost = EngineFailure(
            module: .audioInput, kind: .recoverable, code: "input-device-lost", message: "unplugged")
        let microphone = ScriptedMicrophone()
        let input = try take(from: microphone.makeSource())
        let chunks = try await input.start()

        microphone.send(160)
        microphone.fail(lost)

        #expect(await everything(in: chunks) == [rampChunk(0..<160)])
        #expect(input.captureFailure == lost)
    }

    private func take(
        from source: InputPacketSource, capacitySamples: Int = 16_000, within shared: AudioSampleBudget? = nil
    ) throws -> LeasedAudioInput {
        try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: capacitySamples, within: shared)
    }

    private func startFailure(of input: LeasedAudioInput) async -> EngineFailure? {
        do throws(EngineFailure) {
            _ = try await input.start()
            return nil
        } catch {
            return error
        }
    }
}
