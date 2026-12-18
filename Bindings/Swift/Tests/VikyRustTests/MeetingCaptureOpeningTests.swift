import Synchronization
import Testing
import VikyEngineCore
import VikyRust

@Suite("Rust meeting inputs still opening when the meeting ends", .timeLimit(.minutes(1)))
struct MeetingCaptureOpeningTests {
    @Test(
        "a meeting settles after the input caught mid-open is closed, and the next meeting keeps its inputs",
        arguments: MeetingAudioSource.allCases, [true, false])
    func settlementWaitsForTheOpeningInput(source: MeetingAudioSource, cancels: Bool) async throws {
        let system = ScriptedCapture(systemPackets, isHeld: source == .system)
        let microphone = ScriptedCapture(microphonePackets, isHeld: source == .microphone)
        let held = source == .system ? system : microphone
        let session = try MeetingFixture(streaming: true, system: system, microphone: microphone).makeSession()
        let starting = Task { try await session.start(MeetingFixture.start) }
        await held.waitForStarts(1)

        let hasSettled = Mutex(false)
        let ending = Task {
            let result = cancels ? await session.cancel() : await session.stop()
            hasSettled.withLock { $0 = true }
            return result
        }
        let failure = await #expect(throws: EngineFailure.self) { try await starting.value }
        #expect(failure?.code == "meeting-start-cancelled")
        await held.waitForStops(1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(hasSettled.withLock { $0 } == false, "the meeting reported its end while an input could still open")

        await held.release()
        let result = await ending.value
        #expect(result.state == (cancels ? .cancelled : .partial))
        #expect(await system.isOpen == false)
        #expect(await microphone.isOpen == false)
        #expect(await microphone.starts == (source == .microphone ? 1 : 0))

        let stops = await [system.stops, microphone.stops]
        try await session.start(MeetingFixture.start)
        #expect(await system.isOpen)
        #expect(await microphone.isOpen)
        #expect(await [system.stops, microphone.stops] == stops)
        #expect(await session.stop().state == .completed)
    }
}
