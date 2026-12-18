import Testing
import VikyEngineCore

@testable import VikyRustCore

struct AudioActivationTests {
    private let arbiter: InputArbiter
    private let microphone = ScriptedMicrophone()
    private let source: InputPacketSource
    private let monitor: SpeechMonitor

    init() throws {
        arbiter = try InputArbiter()
        source = microphone.makeSource()
        monitor = try SpeechMonitor(
            arbiter: arbiter, source: source, capacitySamples: 16_000,
            policy: ActivationPolicy(
                speechThresholdDBFS: -40, windowSamples: 160, attackSamples: 320, hangoverSamples: 320,
                preRollSamples: 160))
    }

    @Test(.timeLimit(.minutes(1)))
    func speechStartsAfterTheAttackAndRunsThroughTheHangover() async throws {
        var edges = try await monitor.arm(on: .systemDefault).makeAsyncIterator()
        speak(160)
        rest(160)
        speak(480)
        rest(320)

        let (utterance, start) = try #require(await started(edges.next()))
        #expect(start == 640)
        #expect(await ended(edges.next()) == Ending(atSample: 1_120, cause: .silence))
        await utterance.stop()

        let heard = await everything(in: try await utterance.start())
        #expect(heard.first?.startSample == 480)
        #expect(isContiguous(heard, from: 480, to: 1_120))
        await monitor.disarm()
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppingAnUtteranceListensForTheNextOneOnTheSameMicrophone() async throws {
        var edges = try await monitor.arm(on: .systemDefault).makeAsyncIterator()
        speak(320)
        let (first, _) = try #require(await started(edges.next()))
        await first.stop()
        #expect(await ended(edges.next()) == Ending(atSample: 320, cause: .stopped))

        speak(320)
        let (second, start) = try #require(await started(edges.next()))
        #expect(start == 640)
        await first.stop()
        speak(160)
        await monitor.disarm()

        #expect(await ended(edges.next()) == Ending(atSample: 800, cause: .disarmed))
        await second.stop()
        let heard = await everything(in: try await second.start())
        #expect(isContiguous(heard, from: 480, to: 800))
        #expect(await edges.next() == nil)
        #expect(microphone.log == ["open desk", "stop"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aDroppedUtteranceDoesNotBlockTheNextOne() async throws {
        var edges = try await monitor.arm(on: .systemDefault).makeAsyncIterator()
        speak(320)
        #expect(await started(edges.next()) != nil)
        #expect(await ended(edges.next())?.cause == .stopped)

        speak(320)
        #expect(await started(edges.next()) != nil)
        await monitor.disarm()
    }

    @Test(.timeLimit(.minutes(1)))
    func aMicrophoneFailureEndsTheUtteranceWithItsReason() async throws {
        let lost = EngineFailure(
            module: .audioInput, kind: .recoverable, code: "input-device-lost", message: "unplugged")
        var edges = try await monitor.arm(on: .systemDefault).makeAsyncIterator()
        speak(320)
        let (utterance, _) = try #require(await started(edges.next()))
        let chunks = try await utterance.start()
        speak(160)
        microphone.fail(lost)

        #expect(isContiguous(await everything(in: chunks), from: 160, to: 480))
        #expect(utterance.captureFailure == lost)
        #expect(await ended(edges.next()) == Ending(atSample: 480, cause: .failed(lost)))
        #expect(await edges.next() == nil)
        #expect(monitor.captureOutcome.failure == lost)
    }

    @Test(.timeLimit(.minutes(1)))
    func aMonitorCannotOpenAMicrophoneADictationHolds() async throws {
        let dictation = try LeasedAudioInput(
            arbiter: arbiter, source: ScriptedMicrophone().makeSource(), capacitySamples: 16_000)
        _ = try await dictation.start()

        await #expect { _ = try await monitor.arm(on: .systemDefault) } throws: { error in
            (error as? EngineFailure)?.code == "input-busy"
        }
        #expect(microphone.log.isEmpty)
        await dictation.stop()
    }

    @Test(.timeLimit(.minutes(1)))
    func aMonitorArmsOnce() async throws {
        let edges = try await monitor.arm(on: .systemDefault)
        await #expect { _ = try await monitor.arm(on: .systemDefault) } throws: { error in
            (error as? EngineFailure)?.code == "input-activation-in-use"
        }
        await monitor.disarm()
        var reader = edges.makeAsyncIterator()
        #expect(await reader.next() == nil)
        #expect(microphone.log == ["open desk", "stop"])
    }

    private struct Ending: Equatable {
        let atSample: Int64
        let cause: SpeechEndCause
    }

    private func speak(_ samples: Int) { microphone.send(samples, amplitude: 0.5) }

    private func rest(_ samples: Int) { microphone.send(samples, amplitude: 0) }

    private func started(_ edge: SpeechEdge?) -> (SpeechUtterance, Int64)? {
        guard case .started(let utterance, let atSample) = edge else { return nil }
        return (utterance, atSample)
    }

    private func ended(_ edge: SpeechEdge?) -> Ending? {
        guard case .ended(let atSample, let cause) = edge else { return nil }
        return Ending(atSample: atSample, cause: cause)
    }

    private func isContiguous(_ chunks: [AudioChunk], from start: Int64, to end: Int64) -> Bool {
        var next = start
        for chunk in chunks {
            guard chunk.startSample == next else { return false }
            next += Int64(chunk.samples.count)
        }
        return next == end
    }
}
