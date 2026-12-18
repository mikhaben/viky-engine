import Testing

@testable import VikyEngineAppleAudio

struct UtteranceAssemblerTests {
    @Test func floorEmitsOnlyAtTheCoalescingBoundary() {
        var assembler = UtteranceAssembler(sampleRate: 10, coalesceSeconds: 1.0)
        #expect(assembler.append([0, 1, 2, 3, 4, 5, 6, 7, 8]) == nil)
        #expect(assembler.append([9]) == Array(0...9).map(Float.init))
    }

    @Test func appendEmitsTheWholeAccumulationPastTheFloor() {
        var assembler = UtteranceAssembler(sampleRate: 10, coalesceSeconds: 1.0)
        let samples = Array(repeating: Float(1), count: 13)
        #expect(assembler.append(samples) == samples)
    }

    @Test func finishReturnsTheSubFloorTail() {
        var assembler = UtteranceAssembler(sampleRate: 10, coalesceSeconds: 1.0)
        #expect(assembler.append([1, 2, 3]) == nil)
        #expect(assembler.finish() == [1, 2, 3])
        #expect(assembler.finish() == nil)
    }

    @Test func zeroBufferUtteranceDrainsImmediately() {
        var assembler = UtteranceAssembler(sampleRate: 16_000)
        #expect(assembler.finish() == nil)
        #expect(assembler.markFinished() == .drained)
        #expect(assembler.markFinished() == .alreadyReported)
    }

    @Test func completionBeforeFinishedDrainsExactlyOnce() {
        var assembler = UtteranceAssembler(sampleRate: 10)
        assembler.bufferScheduled(frames: 4)
        #expect(assembler.bufferCompleted(frames: 4) == .notYet)
        #expect(assembler.markFinished() == .drained)
        #expect(assembler.bufferCompleted(frames: 1) == .alreadyReported)
    }

    @Test func finishedBeforeCompletionDrainsExactlyOnce() {
        var assembler = UtteranceAssembler(sampleRate: 10)
        assembler.bufferScheduled(frames: 4)
        #expect(assembler.markFinished() == .notYet)
        #expect(assembler.bufferCompleted(frames: 4) == .drained)
        #expect(assembler.markFinished() == .alreadyReported)
    }

    @Test func invalidateRejectsStragglerCallbacks() {
        var assembler = UtteranceAssembler(sampleRate: 10)
        assembler.bufferScheduled(frames: 4)
        #expect(assembler.invalidate() == .alreadyReported)
        #expect(assembler.bufferCompleted(frames: 4) == .alreadyReported)
        #expect(assembler.markFinished() == .alreadyReported)
    }

    @Test func completedFramesClampAtScheduledFrames() {
        var assembler = UtteranceAssembler(sampleRate: 10)
        assembler.bufferScheduled(frames: 4)
        #expect(assembler.bufferCompleted(frames: 7) == .notYet)
        #expect(assembler.renderedSeconds == 0.4)
    }

    @Test func renderedSecondsUsesConfirmedCompletedFrames() {
        var assembler = UtteranceAssembler(sampleRate: 20)
        assembler.bufferScheduled(frames: 10)
        _ = assembler.bufferCompleted(frames: 3)
        #expect(assembler.renderedSeconds == 0.15)
        _ = assembler.bufferCompleted(frames: 2)
        #expect(assembler.renderedSeconds == 0.25)
    }

    @Test func invalidatedAssemblerDoesNotAcceptNewSamples() {
        var assembler = UtteranceAssembler(sampleRate: 10)
        _ = assembler.append([1, 2])
        _ = assembler.invalidate()
        #expect(assembler.append([3, 4, 5]) == nil)
        #expect(assembler.finish() == nil)
    }

    @Test func tinyAndInvalidCoalescingValuesStillUseOneFrame() {
        var tiny = UtteranceAssembler(sampleRate: 10, coalesceSeconds: 0.0001)
        #expect(tiny.append([1]) == [1])

        var invalid = UtteranceAssembler(sampleRate: 10, coalesceSeconds: .nan)
        #expect(invalid.append([2]) == [2])
    }

    @Test func hugeCoalescingValueSaturatesWithoutTrapping() {
        var assembler = UtteranceAssembler(
            sampleRate: .greatestFiniteMagnitude, coalesceSeconds: .greatestFiniteMagnitude)
        #expect(assembler.append([1]) == nil)
    }

    @Test func postFinishAppendsAndSchedulingAreIgnoredButCallbacksStillDrain() {
        var assembler = UtteranceAssembler(sampleRate: 10)
        assembler.bufferScheduled(frames: 2)
        #expect(assembler.markFinished() == .notYet)
        #expect(assembler.append([1, 2, 3]) == nil)
        assembler.bufferScheduled(frames: 10)
        #expect(assembler.bufferCompleted(frames: 2) == .drained)
    }

    @Test func frameCountersSaturateOnHugeCallbacks() {
        var assembler = UtteranceAssembler(sampleRate: 10)
        assembler.bufferScheduled(frames: Int.max)
        assembler.bufferScheduled(frames: Int.max)
        #expect(assembler.markFinished() == .notYet)
        #expect(assembler.bufferCompleted(frames: Int.max) == .drained)
        #expect(assembler.renderedSeconds == Double(Int.max) / 10)
    }
}
