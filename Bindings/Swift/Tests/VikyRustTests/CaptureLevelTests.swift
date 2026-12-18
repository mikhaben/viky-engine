import Testing
import VikyEngineCore
import VikyRust

struct CaptureLevelTests {
    @Test(.timeLimit(.minutes(1)), arguments: [Float.nan, .infinity, -.infinity])
    func captureLevelsSkipInvalidMeasurementsAndKeepThePCM(_ invalidSample: Float) async throws {
        var policy = SessionPolicy()
        policy.retainTakeAudio = true
        policy.maxTakeSeconds = 0
        let session = try RustSession(modules: EngineModules(audio: NullAudioInput()), policy: policy)
        var events = await session.events().makeAsyncIterator()

        let quietestSample: Float = 1 / 8_388_608
        let silence = [Float](repeating: 0, count: 1_600)
        let invalid = [invalidSample, 0.5] + [Float](repeating: 0, count: 3_198)
        let sound = [Float](repeating: 0.5, count: 3_200)
        let expectedPCM = silence + invalid + [quietestSample] + sound

        await session.send(.startTurn(origin: .human, transcribe: false))
        for chunk in [silence, invalid, [quietestSample], sound] {
            await session.pushAudio(chunk)
        }

        let finalLevel = EngineEvent.audioLevel(rms: 0.5, peak: 0.5, source: .capture)
        var captured: [EngineEvent] = []
        while let event = await events.next() {
            captured.append(event)
            if event == finalLevel { break }
        }
        #expect(
            captured == [
                .turnStarted(turn: 1, origin: .human),
                .sessionState(.capturing),
                .audioLevel(rms: 0, peak: 0, source: .capture),
                .audioLevel(rms: quietestSample, peak: quietestSample, source: .capture),
                finalLevel,
            ])

        await session.send(.stopTurn)
        let retained = await session.takeAudio(for: 1)
        await session.shutdown()
        #expect(retained?.map(\.bitPattern) == expectedPCM.map(\.bitPattern))
    }
}
