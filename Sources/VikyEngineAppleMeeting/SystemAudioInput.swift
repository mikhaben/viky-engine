import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import VikyEngineCore

public enum SystemAudioEvent: Sendable, Equatable {
    case backend(MeetingCaptureBackend)
    case packet(MeetingCapturePacket)
}

public protocol SystemAudioInput: Sendable {
    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error>
    func stop() async
}

/// A non-reentrant gate held across an async backend start. A second start or stop waits for the
/// current lifecycle transaction, so a suspended starter cannot install a stale backend after its
/// successor has already returned.
private actor SystemAudioLifecycleGate {
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !held {
            held = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.resume()
        } else {
            held = false
        }
    }
}

private final class BackendPacketIterator: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<MeetingCapturePacket, Error>.AsyncIterator

    init(_ packets: AsyncThrowingStream<MeetingCapturePacket, Error>) {
        iterator = packets.makeAsyncIterator()
    }

    func next() async throws -> MeetingCapturePacket? { try await iterator.next() }
}

private actor SystemAudioPullSource {
    typealias Starter = AppleSystemAudioInput.BackendStarter

    private let starter: Starter
    private var iterator: BackendPacketIterator
    private var stopBackend: (@Sendable () async -> Void)?
    private var pendingBackend: MeetingCaptureBackend?
    private var rebuiltWithoutAudio = false
    private var processTapIsSilent = false
    private var stopped = false

    init(
        backend: MeetingCaptureBackend, packets: AsyncThrowingStream<MeetingCapturePacket, Error>,
        stopper: @escaping @Sendable () async -> Void, starter: @escaping Starter
    ) {
        self.starter = starter
        self.iterator = BackendPacketIterator(packets)
        self.stopBackend = stopper
        self.pendingBackend = backend
    }

    func next() async throws -> SystemAudioEvent? {
        if stopped { return nil }
        if let backend = pendingBackend {
            pendingBackend = nil
            return .backend(backend)
        }
        do {
            guard let packet = try await iterator.next() else { return nil }
            rebuiltWithoutAudio = false
            // A next() already in flight owns the packet it pulled. Stop finishes the backend and
            // prevents future pulls, but it must not silently discard this already-demanded audio.
            return .packet(packet)
        } catch {
            if stopped { return nil }
            guard !rebuiltWithoutAudio else { throw error }
            rebuiltWithoutAudio = true
            let oldStopper = stopBackend
            stopBackend = nil
            await oldStopper?()
            if (error as? EngineFailure)?.code == "meeting-process-tap-silent" { processTapIsSilent = true }
            let replacement = try await starter(processTapIsSilent)
            if stopped {
                await replacement.2()
                return nil
            }
            iterator = BackendPacketIterator(replacement.1)
            stopBackend = replacement.2
            pendingBackend = replacement.0
            return try await next()
        }
    }

    func stop() async {
        stopped = true
        let stopper = stopBackend
        stopBackend = nil
        await stopper?()
    }
}

public final class AppleSystemAudioInput: SystemAudioInput, @unchecked Sendable {
    public typealias BackendStarter =
        @Sendable (_ skippingProcessTap: Bool) async throws -> (
            MeetingCaptureBackend, AsyncThrowingStream<MeetingCapturePacket, Error>, @Sendable () async -> Void
        )

    private let starter: BackendStarter
    private let lock = NSLock()
    private let lifecycleGate = SystemAudioLifecycleGate()
    private var generation: UInt64 = 0
    private var pullSource: SystemAudioPullSource?

    public init() {
        self.starter = { skippingProcessTap in
            if !skippingProcessTap {
                if let started = try? await CoreAudioProcessTapBackend.startProduction() { return started }
            }
            return try await ScreenCaptureKitAudioBackend.startProduction()
        }
    }

    package init(starter: @escaping BackendStarter) { self.starter = starter }

    public func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        await lifecycleGate.acquire()
        do {
            try Task.checkCancellation()
            await stopCurrent()
            let generation = lock.withLock {
                self.generation &+= 1
                return self.generation
            }
            let started:
                (MeetingCaptureBackend, AsyncThrowingStream<MeetingCapturePacket, Error>, @Sendable () async -> Void)
            do {
                started = try await starter(false)
            } catch let failure as EngineFailure {
                throw failure
            } catch {
                throw EngineFailure(
                    module: .audioInput, kind: .recoverable, code: "meeting-system-audio-start-failed",
                    message: "system audio capture could not start", underlying: "\(error)")
            }
            let source = SystemAudioPullSource(
                backend: started.0, packets: started.1, stopper: started.2, starter: starter)
            let accepted = lock.withLock { self.generation == generation }
            guard accepted else {
                await source.stop()
                throw EngineFailure(
                    module: .audioInput, kind: .recoverable, code: "meeting-system-audio-stale-start",
                    message: "system audio start became stale before installation")
            }
            lock.withLock { pullSource = source }
            await lifecycleGate.release()
            return AsyncThrowingStream<SystemAudioEvent, Error>(unfolding: { [source] in
                try await source.next()
            })
        } catch {
            await lifecycleGate.release()
            throw error
        }
    }

    private func stopCurrent() async {
        let source = lock.withLock { () -> SystemAudioPullSource? in
            generation &+= 1
            let source = pullSource
            pullSource = nil
            return source
        }
        await source?.stop()
    }

    public func stop() async {
        await lifecycleGate.acquire()
        await stopCurrent()
        await lifecycleGate.release()
    }
}

extension NSLock {
    fileprivate func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

public enum ScreenCaptureKitAudioBackend {
    public static func startProduction() async throws -> (
        MeetingCaptureBackend, AsyncThrowingStream<MeetingCapturePacket, Error>, @Sendable () async -> Void
    ) {
        let backend = ScreenCaptureKitAudioCapture()
        let stream = try await backend.start()
        return (.screenCaptureKit, stream, { await backend.stop() })
    }
}
