import Foundation
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

/// The playback level stream's lifecycle contract: one subscriber, supersede on re-subscribe,
/// finish on `stop()`. Emission itself needs a rendering graph and is covered by owner QA — a
/// lifecycle bug here (a stream that never finishes) would hold a consumer's `for await` forever.
struct PlaybackLevelTests {

    @Test func aSecondSubscriberSupersedesTheFirstAndStopFinishesTheLast() async {
        let output = AppleAudioOutput()

        let first = output.levelEvents()
        let second = output.levelEvents()

        // The superseded stream must finish on its own, without any playback or stop.
        var firstSamples = 0
        for await _ in first { firstSamples += 1 }
        #expect(firstSamples == 0)

        await output.stop()

        // After stop, the live stream finishes too.
        var secondSamples = 0
        for await _ in second { secondSamples += 1 }
        #expect(secondSamples == 0)
    }

    @Test func voiceProcessingOutputStopFinishesItsMeterWithoutTearingDownCapture() async {
        let duplex = AppleVoiceProcessingAudio()
        let levels = duplex.output.levelEvents()

        // The graph is intentionally not opened in unit tests (VPIO initialization is app-only),
        // but this exercises the output-side stop path that must also work while capture owns it.
        await duplex.output.stop()
        var samples = 0
        for await _ in levels { samples += 1 }
        #expect(samples == 0)
    }
}
