import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyRustCore

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CaptureRuntimeTests {
    private func runtime(_ microphone: ScriptedMicrophone) throws -> CaptureRuntime {
        CaptureRuntime(arbiter: try InputArbiter(), source: microphone.makeSource(), capacitySamples: 48_000)
    }

    @Test func aSettledLatchNeverSuspendsAndSettlingTwiceIsHarmless() async {
        let latch = CompletionLatch()
        latch.settle()
        latch.settle()
        #expect(latch.isSettled)
        await latch.wait()
    }

    @Test func tailsRunInOrderWhateverOrderTheyStartIn() async {
        let latches = [CompletionLatch(), CompletionLatch(), CompletionLatch()]
        var order: [Int] = []
        let third = Task {
            await latches[1].wait()
            order.append(3)
            latches[2].settle()
        }
        let first = Task {
            order.append(1)
            latches[0].settle()
        }
        let second = Task {
            await latches[0].wait()
            order.append(2)
            latches[1].settle()
        }
        _ = await (third.value, first.value, second.value)
        #expect(order == [1, 2, 3])
    }

    @Test func aNewTakeWaitsForEveryEarlierTransition() async {
        let handoff = MicrophoneHandoff()
        await handoff.waitForEarlierTakes()
        let opening = handoff.begin()
        let closing = handoff.begin()
        var isThrough = false
        let next = Task {
            await handoff.waitForEarlierTakes()
            isThrough = true
        }
        closing.settle()
        for _ in 0..<100 { await Task.yield() }
        #expect(isThrough == false)
        opening.settle()
        await next.value
        #expect(isThrough)
    }

    @Test func inputsOfOneRuntimeShareTheDeviceLease() async throws {
        let microphone = ScriptedMicrophone()
        let runtime = try runtime(microphone)
        let holder = try runtime.makeInput()
        let rival = try runtime.makeInput()
        _ = try await holder.start()
        let refusal = await #expect(throws: EngineFailure.self) { _ = try await rival.start() }
        #expect(refusal?.code == "input-busy")
        await holder.stop()
        _ = try await rival.start()
        await rival.stop()
    }

    @Test func anOpenCaptureHearsEverythingAfterItsFirstCommand() async throws {
        let runtime = try runtime(ScriptedMicrophone())
        let capture = try await runtime.open(input: runtime.makeInput(), policy: mixedPolicy())
        await capture.session.send(.startTurn(origin: .human, transcribe: false))
        await capture.session.shutdown()
        var heard: [EngineEvent] = []
        for await event in capture.events { heard.append(event) }
        #expect(states(heard).first == .capturing)
    }

    @Test func aCaptureIsSetUpOnTheCallersActor() async throws {
        let runtime = try runtime(ScriptedMicrophone())
        let recognizer = ThreadRecordingSTT()
        let capture = try await runtime.open(input: runtime.makeInput(), stt: recognizer, policy: mixedPolicy())
        #expect(recognizer.readOnMain == [true])
        await capture.session.shutdown()
    }
}

private final class ThreadRecordingSTT: STTEngine {
    private let reads = Mutex<[Bool]>([])
    var readOnMain: [Bool] { reads.withLock { $0 } }

    let id = ModuleID(rawValue: "thread-recording")
    var capabilities: STTCapabilities {
        reads.withLock { $0.append(Thread.isMainThread) }
        return STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    }

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
