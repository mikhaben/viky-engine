import Foundation
import Testing
import WhisperKit

@testable import VikyEngineAppleWhisperSTT

/// The decode-side detection rule that decides whether a prompted WhisperKit decode lost a window.
///
/// WhisperKit at 1.0.0 and 1.1.0 can return a 30 s window that decoded to control tokens only when
/// `promptTokens` is set — the speech in that window is simply gone from the transcript. The rule is
/// a pure function over the returned segments *and the audio they span*, so it is tested here
/// without a resident model.
struct WhisperKitDecodeTests {

    private static let sampleRate = 16_000
    private static let silenceFloorDBFS = WhisperKitModelCache.silenceFloorDBFS

    /// Loud enough to be speech by the session's take gate: a −20 dBFS tone, 25 dB over the floor.
    private static func speech(seconds: Double) -> [Float] {
        let count = Int(Double(sampleRate) * seconds)
        return (0..<count).map { index in
            0.1 * sin(2 * .pi * 440 * Float(index) / Float(sampleRate))
        }
    }

    private static func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(Double(sampleRate) * seconds))
    }

    private static func dead(from start: Float, to end: Float) -> TranscriptionResult {
        TranscriptionResult(
            text: "<|startoftranscript|><|uk|><|transcribe|><|0.00|><|endoftext|>",
            segments: [
                TranscriptionSegment(start: start, end: end, tokens: [50258, 50364, 50257])
            ],
            language: "uk", timings: TranscriptionTimings())
    }

    private static func spoken(from start: Float, to end: Float) -> TranscriptionResult {
        TranscriptionResult(
            text: " Hello",
            segments: [TranscriptionSegment(start: start, end: end, tokens: [50258, 1234, 50257])],
            language: "en", timings: TranscriptionTimings())
    }

    private static func lostWindows(
        _ results: [TranscriptionResult], over samples: [Float]
    ) -> Int {
        WhisperKitModelCache.lostSpeechWindowCount(
            results, specialTokenBegin: 50257, samples: samples, sampleRate: sampleRate,
            silenceFloorDBFS: silenceFloorDBFS)
    }

    /// The observed dead window: start-of-transcript, language, task, one timestamp, end-of-text —
    /// every token at or above `specialTokenBegin`, so not one of them is text. Over audio that
    /// holds speech, that window lost it.
    @Test func aSegmentWhoseTokensAreAllSpecialOverAudibleAudioIsALostWindow() {
        #expect(Self.lostWindows([Self.dead(from: 0, to: 30)], over: Self.speech(seconds: 30)) == 1)
    }

    /// The narrowing. A control-only window over audio that is below the silence floor decoded to
    /// nothing because there was nothing there — a pause, or hold-mode overshoot. Retrying would
    /// cost the whole take its vocabulary bias and double the decode for no gain.
    @Test func aControlOnlyWindowOverSilenceIsNotALostWindow() {
        #expect(Self.lostWindows([Self.dead(from: 0, to: 30)], over: Self.silence(seconds: 30)) == 0)
    }

    /// The case the narrowing exists for: real speech, then a long silent tail. The first window
    /// transcribes, the trailing silent one comes back control-only — and the take keeps its prompt.
    @Test func aSpokenTakeWithASilentTailDoesNotRetry() {
        let samples = Self.speech(seconds: 25) + Self.silence(seconds: 30)
        #expect(Self.lostWindows([Self.spoken(from: 0, to: 25), Self.dead(from: 25, to: 55)], over: samples) == 0)
    }

    /// The W6 case, unharmed by the narrowing: speech throughout, and the second window came back
    /// with nothing. That window's audio is loud, so the take is re-decoded without the prompt.
    @Test func aSpokenTakeWhoseSecondWindowCameBackEmptyStillRetries() {
        let samples = Self.speech(seconds: 55)
        #expect(Self.lostWindows([Self.spoken(from: 0, to: 25), Self.dead(from: 25, to: 55)], over: samples) == 1)
    }

    /// One token below `specialTokenBegin` is one word of speech — the window decoded.
    @Test func aSegmentHoldingAnyTextTokenIsNeverALostWindow() {
        #expect(Self.lostWindows([Self.spoken(from: 0, to: 30)], over: Self.speech(seconds: 30)) == 0)
    }

    /// A segment with no tokens at all is the same shape as a control-only one.
    @Test func aSegmentWithNoTokensOverAudibleAudioIsALostWindow() {
        let result = TranscriptionResult(
            text: "", segments: [TranscriptionSegment(start: 0, end: 30, tokens: [])],
            language: "en", timings: TranscriptionTimings())
        #expect(Self.lostWindows([result], over: Self.speech(seconds: 30)) == 1)
    }

    /// The lost window is not always the last one, and a take can come back as several results —
    /// the rule looks at every segment of every result.
    @Test func aLostWindowIsFoundWhereverItSits() {
        let samples = Self.speech(seconds: 55)
        #expect(Self.lostWindows([Self.spoken(from: 30, to: 55), Self.dead(from: 0, to: 30)], over: samples) == 1)
        #expect(Self.lostWindows([Self.dead(from: 0, to: 30), Self.spoken(from: 30, to: 55)], over: samples) == 1)
    }

    /// A segment that carries no usable timings cannot be measured. It counts: one needless decode
    /// is cheaper than losing half a minute of what the user said, which is the defect the retry
    /// exists for.
    @Test func aControlOnlyWindowWithNoTimingsCountsRatherThanBeingSkipped() {
        #expect(Self.lostWindows([Self.dead(from: 0, to: 0)], over: Self.speech(seconds: 30)) == 1)
        #expect(Self.lostWindows([Self.dead(from: 0, to: 30)], over: []) == 1)
        // Past the end of the take: also unmeasurable, also counted.
        #expect(Self.lostWindows([Self.dead(from: 90, to: 120)], over: Self.speech(seconds: 30)) == 1)
    }

    /// Nothing came back at all: there is no window to have lost, so no retry.
    @Test func noResultsIsNotALostWindow() {
        #expect(Self.lostWindows([], over: Self.speech(seconds: 30)) == 0)
    }

    /// The span measured is the segment's own, not the take's: a loud take with one quiet window
    /// still skips the retry for that window.
    @Test func theMeasuredSpanIsTheSegmentsOwn() {
        let samples = Self.speech(seconds: 20) + Self.silence(seconds: 20) + Self.speech(seconds: 20)
        #expect(
            WhisperKitModelCache.peakAmplitude(
                of: samples, fromSeconds: 20, toSeconds: 40, sampleRate: Self.sampleRate) == 0)
        #expect(
            (WhisperKitModelCache.peakAmplitude(
                of: samples, fromSeconds: 0, toSeconds: 20, sampleRate: Self.sampleRate) ?? 0) > 0.05)
        #expect(Self.lostWindows([Self.dead(from: 20, to: 40)], over: samples) == 0)
    }
}
