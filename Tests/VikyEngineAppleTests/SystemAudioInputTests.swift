import AudioToolbox
import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite struct SystemAudioInputTests {
    @Test func injectedBackendPublishesBackendAndPacket() async throws {
        let input = AppleSystemAudioInput(starter: { _ in
            let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
            continuation.yield(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [1], startSample: 0), captureStartSeconds: 0,
                    captureEndSeconds: 0.0000625))
            continuation.finish()
            return (.screenCaptureKit, stream, {})
        })
        let stream = try await input.start()
        var events: [SystemAudioEvent] = []
        for try await event in stream { events.append(event) }
        #expect(events.count == 2)
        #expect(events.first == .backend(.screenCaptureKit))
        await input.stop()
    }

    @Test func stopFinishesTheOutwardStreamEvenWhenBackendIsStillOpen() async throws {
        let input = AppleSystemAudioInput(starter: { _ in
            let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
            continuation.yield(
                MeetingCapturePacket(
                    chunk: AudioChunk(samples: [1], startSample: 0), captureStartSeconds: 0,
                    captureEndSeconds: 0.0000625))
            return (.coreAudioProcessTap, stream, { continuation.finish() })
        })
        let stream = try await input.start()
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next() == .backend(.coreAudioProcessTap))
        await input.stop()
        var count = 1
        while (try await iterator.next()) != nil { count += 1 }
        #expect(count >= 1)
    }

    @Test func stopInvokesTheAcceptedBackendTeardown() async throws {
        let lifecycle = Lifecycle()
        let input = AppleSystemAudioInput(starter: { _ in
            let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
            return (
                .coreAudioProcessTap, stream,
                {
                    lifecycle.stopped += 1
                    continuation.finish()
                }
            )
        })
        _ = try await input.start()
        await input.stop()
        #expect(lifecycle.stopped == 1)
    }

    @Test func repeatedRuntimeFailureUsesOnlyOneGuardedRebuild() async throws {
        let attempts = AttemptCounter()
        let failure = EngineFailure(
            module: .audioInput, kind: .recoverable, code: "runtime-failed", message: "runtime failed")
        let input = AppleSystemAudioInput(starter: { _ in
            let attempt = await attempts.increment()
            let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
            continuation.finish(throwing: failure)
            return (attempt == 1 ? .coreAudioProcessTap : .screenCaptureKit, stream, {})
        })
        let stream = try await input.start()
        var backends: [MeetingCaptureBackend] = []
        do {
            for try await event in stream {
                if case .backend(let backend) = event { backends.append(backend) }
            }
        } catch let terminal as EngineFailure {
            #expect(terminal.code == "runtime-failed")
        }
        #expect(backends == [.coreAudioProcessTap, .screenCaptureKit])
        #expect(await attempts.value == 2)
    }

    @Test("each route change after recovered audio gets its own rebuild")
    func laterRouteChangesKeepSystemAudioRunning() async throws {
        let attempts = AttemptCounter()
        let input = AppleSystemAudioInput(starter: { _ in
            let attempt = await attempts.increment()
            let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
            continuation.yield(packet(second: attempt))
            if attempt < 4 { continuation.finish(throwing: routeChanged) } else { continuation.finish() }
            return (.coreAudioProcessTap, stream, {})
        })

        var captured: [MeetingCapturePacket] = []
        for try await event in try await input.start() {
            if case .packet(let packet) = event { captured.append(packet) }
        }
        await input.stop()

        #expect(captured == (1...4).map(packet(second:)))
        #expect(await attempts.value == 4)
    }

    @Test("a tap found silent stays skipped when its replacement later needs a rebuild")
    func aSilentTapIsNotRetriedByALaterRebuild() async throws {
        let skips = Mutex<[Bool]>([])
        let silent = EngineFailure(
            module: .audioInput, kind: .recoverable, code: "meeting-process-tap-silent", message: "no signal")
        let input = AppleSystemAudioInput(starter: { skippingProcessTap in
            let attempt = skips.withLock {
                $0.append(skippingProcessTap)
                return $0.count
            }
            let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
            continuation.yield(packet(second: attempt))
            switch attempt {
            case 1: continuation.finish(throwing: silent)
            case 2: continuation.finish(throwing: routeChanged)
            default: continuation.finish()
            }
            return (skippingProcessTap ? .screenCaptureKit : .coreAudioProcessTap, stream, {})
        })

        for try await _ in try await input.start() {}
        await input.stop()

        #expect(skips.withLock { $0 } == [false, true, true])
    }

    @Test("a silent process tap falls back to ScreenCaptureKit instead of retrying the tap")
    func aSilentProcessTapSwapsBackendsOnce() async throws {
        let silentFailure = EngineFailure(
            module: .audioInput,
            kind: .recoverable,
            code: "meeting-process-tap-silent",
            message: "Core Audio process tap delivered buffers for 15 s with no signal")
        let packet = MeetingCapturePacket(
            chunk: AudioChunk(samples: [0.5], startSample: 0),
            captureStartSeconds: 0,
            captureEndSeconds: 0.0000625)
        let input = AppleSystemAudioInput(starter: { skippingProcessTap in
            let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
            if skippingProcessTap {
                continuation.yield(packet)
                continuation.finish()
                return (.screenCaptureKit, stream, {})
            }
            continuation.finish(throwing: silentFailure)
            return (.coreAudioProcessTap, stream, {})
        })

        let stream = try await input.start()
        var events: [SystemAudioEvent] = []
        for try await event in stream { events.append(event) }
        await input.stop()

        #expect(events == [.backend(.coreAudioProcessTap), .backend(.screenCaptureKit), .packet(packet)])
    }

    @Test("a silent tap on an idle Mac keeps running and restarts its silence clock")
    func aSilentTapWithNothingPlayingKeepsRunning() async throws {
        let probe = ProbeCounter(answer: false)
        let capture = CoreAudioProcessTapCapture(otherProcessIsPlayingAudio: { probe.ask() })
        for second in 0...31 { capture.deliver(samples: zeros, hostTime: hostTicks(seconds: Double(second))) }
        await capture.stop()

        var packets = 0
        for try await _ in capture.packets() { packets += 1 }
        #expect(packets == 32)
        // Asked at 15 s, then again 15 s after the restarted clock (30 s), never in between.
        #expect(probe.asked == 2)
    }

    @Test func processTapRequiresAValidInputHostTimestamp() {
        var timestamp = AudioTimeStamp()
        timestamp.mHostTime = hostTicks(seconds: 4)
        #expect(CoreAudioProcessTapCapture.acquisitionHostTime(timestamp) == nil)
        timestamp.mFlags = .hostTimeValid
        #expect(CoreAudioProcessTapCapture.acquisitionHostTime(timestamp) == timestamp.mHostTime)
        timestamp.mHostTime = 0
        #expect(CoreAudioProcessTapCapture.acquisitionHostTime(timestamp) == nil)
    }

    @Test func processTapPacketSpansHeldOutputAndTheCurrentInput() async throws {
        let capture = CoreAudioProcessTapCapture()
        capture.deliver(samples: [0.5], hostTime: hostTicks(seconds: 4), lead: 0.001, inputEnd: 4.002)
        await capture.stop()

        var packets = capture.packets().makeAsyncIterator()
        let packet = try #require(try await packets.next())
        #expect(abs(packet.captureStartSeconds - 3.999) < 0.5 / 16_000)
        #expect(packet.captureEndSeconds == 4.002)
        #expect(packet.chunk.samples == [0.5])
    }

    @Test("a silent tap while another process plays audio fails as silent")
    func aSilentTapWhileSomethingPlaysFails() async throws {
        let probe = ProbeCounter(answer: true)
        let capture = CoreAudioProcessTapCapture(otherProcessIsPlayingAudio: { probe.ask() })
        for second in 0...16 { capture.deliver(samples: zeros, hostTime: hostTicks(seconds: Double(second))) }

        var packets = 0
        var failure: EngineFailure?
        do {
            for try await _ in capture.packets() { packets += 1 }
        } catch {
            failure = error as? EngineFailure
        }
        await capture.stop()
        #expect(failure?.code == "meeting-process-tap-silent")
        #expect(packets == 15)
        #expect(probe.asked == 1)
    }

    @Test("a cancelled start never launches a system backend")
    func cancelledStartLaunchesNothing() async {
        let attempts = AttemptCounter()
        let input = AppleSystemAudioInput(starter: { _ in
            _ = await attempts.increment()
            return (.coreAudioProcessTap, AsyncThrowingStream { $0.finish() }, {})
        })
        let opening = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await input.start()
        }
        await #expect(throws: CancellationError.self) { try await opening.value }
        #expect(await attempts.value == 0)
    }

    @Test func concurrentStartsLeaveOnlyTheNewestBackendRunning() async throws {
        let attempts = AttemptCounter()
        let lifecycle = Lifecycle()
        let firstEntered = AsyncStream<Void>.makeStream()
        let secondStarting = AsyncStream<Void>.makeStream()
        let input = AppleSystemAudioInput(starter: { _ in
            let attempt = await attempts.increment()
            if attempt == 1 {
                firstEntered.continuation.finish()
                for await _ in secondStarting.stream {}
            }
            let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
            return (
                .coreAudioProcessTap, stream,
                {
                    lifecycle.stopped += 1
                    continuation.finish()
                }
            )
        })
        let firstTask = Task { try await input.start() }
        for await _ in firstEntered.stream {}
        let secondTask = Task {
            secondStarting.continuation.finish()
            return try await input.start()
        }
        let first = try await firstTask.value
        let second = try await secondTask.value
        var iterator = first.makeAsyncIterator()
        #expect(try await iterator.next() == nil)
        var current = second.makeAsyncIterator()
        #expect(try await current.next() == .backend(.coreAudioProcessTap))
        #expect(lifecycle.stopped == 1)
        await input.stop()
        #expect(lifecycle.stopped == 2)
    }
}

private let routeChanged = EngineFailure(
    module: .audioInput, kind: .recoverable, code: "meeting-process-tap-route-changed", message: "route changed")

private func packet(second: Int) -> MeetingCapturePacket {
    MeetingCapturePacket(
        chunk: AudioChunk(samples: [0.5], startSample: 0), captureStartSeconds: Double(second),
        captureEndSeconds: Double(second) + 0.0000625)
}

private let zeros = [Float](repeating: 0, count: 160)

/// Mach host ticks for `seconds`, the clock the tap's IOProc timestamps use.
private func hostTicks(seconds: Double) -> UInt64 {
    var time = mach_timebase_info_data_t()
    mach_timebase_info(&time)
    return UInt64(seconds * 1_000_000_000 * Double(time.denom) / Double(time.numer))
}

private final class ProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let answer: Bool
    private var count = 0
    init(answer: Bool) { self.answer = answer }
    func ask() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return answer
    }
    var asked: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private actor AttemptCounter {
    private(set) var value = 0
    func increment() -> Int {
        value += 1
        return value
    }
}

private final class Lifecycle: @unchecked Sendable {
    var stopped = 0
}
