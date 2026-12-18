import AVFoundation
import AudioToolbox
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

private let microphone = AudioDevice(id: "mic-a", name: "Mic", modelID: "model-a")
private let returnedMicrophone = AudioDevice(id: "mic-b", name: "Mic", modelID: "model-a")
private let builtIn = AudioDevice(id: "built-in", name: "Built-in", modelID: "built-in-model")
private let pin = AudioDeviceSelection.device(uid: "mic-a", modelID: "model-a")

@Suite("Timestamped input")
struct TimestampedInputTests {
    private let unboundEpochs = EpochLog()

    private func route(
        uid: String = "mic-a", selection: AudioDeviceSelection = pin, capacitySamples: Int = 16_000
    ) -> TimestampedInputRoute {
        TimestampedInputRoute(
            device: ResolvedInputDevice(uid: uid, selection: selection, match: .exact),
            capacitySamples: capacitySamples,
            onUnboundGraph: { [unboundEpochs] in unboundEpochs.append($0) })
    }

    private func tap(_ route: TimestampedInputRoute, _ graph: TimestampedInputRoute.Graph) throws -> CaptureTap {
        let (_, sink) = AsyncStream<AudioChunk>.makeStream()
        return CaptureTap(
            outFormat: try format(), sink: sink, startSample: 0, timestampSink: route.sink(for: graph),
            countsLostAudio: true)
    }

    private func format() throws -> AVAudioFormat {
        try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    }

    private func buffer(_ value: Float, frames: Int = 1_600) throws -> AVAudioPCMBuffer {
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: try format(), frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let data = try #require(buffer.floatChannelData)
        for index in 0..<frames { data[0][index] = value }
        return buffer
    }

    private func hostTime(milliseconds: UInt64) -> UInt64 {
        AudioConvertNanosToHostTime(1_000_000_000 + milliseconds * 1_000_000)
    }

    @Test("a packet carries its device, graph, position and capture time")
    func packetIdentity() async throws {
        let route = route()
        let graph = try route.graph(boundUID: "mic-a", isStillBound: { true })
        let tap = try tap(route, graph)
        let captured = hostTime(milliseconds: 0)
        tap.consume(try buffer(0.5), hostTime: captured)
        route.activate(graph, followsDefault: false)
        tap.consume(try buffer(0.5))
        route.finish()

        let first = try #require(try await route.next())
        #expect(first.samples == Array(repeating: 0.5, count: 1_600))
        #expect(first.startSample == 0)
        #expect(first.captureNanoseconds == AudioConvertHostTimeToNanos(captured))
        #expect(first.graphEpoch == graph.epoch)
        #expect(first.deviceUID == "mic-a")
        let second = try #require(try await route.next())
        #expect(second.startSample == 1_600)
        #expect(second.captureNanoseconds == nil)
    }

    @Test("audio from a device that moved is blocked before its notification, and only a new graph reopens input")
    func wrongDeviceAheadOfNotification() async throws {
        let route = route()
        let isBound = Mutex(true)
        let first = try route.graph(boundUID: "mic-a", isStillBound: { isBound.withLock { $0 } })
        route.activate(first, followsDefault: false)
        let oldTap = try tap(route, first)
        oldTap.consume(try buffer(0.9), hostTime: hostTime(milliseconds: 0))
        isBound.withLock { $0 = false }

        let delivered = Task { try await route.next() }
        await unboundEpochs.waitForFirst()
        #expect(unboundEpochs.epochs == [first.epoch])
        oldTap.consume(try buffer(0.9), hostTime: hostTime(milliseconds: 100))

        let second = try route.graph(boundUID: "mic-a", isStillBound: { true })
        #expect(second.epoch > first.epoch)
        let newTap = try tap(route, second)
        newTap.consume(try buffer(0.8), hostTime: hostTime(milliseconds: 150))
        route.activate(second, followsDefault: false)
        oldTap.consume(try buffer(0.9), hostTime: hostTime(milliseconds: 200))
        newTap.consume(try buffer(0.2), hostTime: hostTime(milliseconds: 250))

        let packet = try #require(try await delivered.value)
        #expect(packet.graphEpoch == second.epoch)
        #expect(packet.samples == Array(repeating: 0.8, count: 1_600))
        #expect(packet.startSample == 0)
        #expect(packet.captureNanoseconds == AudioConvertHostTimeToNanos(hostTime(milliseconds: 150)))
        route.finish()
        let next = try #require(try await route.next())
        #expect(next.graphEpoch == second.epoch)
        #expect(next.samples == Array(repeating: 0.2, count: 1_600))
        #expect(next.startSample == 1_600)
        #expect(try await route.next() == nil)
    }

    @Test("a pinned capture never opens on another device, while the system default follows its device")
    func boundDeviceAuthorization() throws {
        let pinned = route()
        pinned.activate(try pinned.graph(boundUID: "mic-a", isStillBound: { true }), followsDefault: false)
        #expect(throws: TimestampedInputFailure.deviceChanged(expected: "mic-a", bound: "built-in")) {
            try pinned.graph(boundUID: "built-in", isStillBound: { true })
        }
        #expect(throws: TimestampedInputFailure.unidentifiedDevice) {
            try pinned.graph(boundUID: nil, isStillBound: { true })
        }
        pinned.authorize(
            ResolvedInputDevice(
                uid: "built-in", selection: .device(uid: "built-in", modelID: nil), match: .exact),
            isNewSelection: true)
        #expect(try pinned.graph(boundUID: "built-in", isStillBound: { true }).deviceUID == "built-in")

        let following = route(uid: "built-in", selection: .systemDefault)
        #expect(throws: TimestampedInputFailure.deviceChanged(expected: "built-in", bound: "headset")) {
            try following.graph(boundUID: "headset", isStillBound: { true })
        }
        following.activate(
            try following.graph(boundUID: "built-in", isStillBound: { true }), followsDefault: true)
        #expect(try following.graph(boundUID: "headset", isStillBound: { true }).deviceUID == "headset")
    }

    @Test("repeating a pin that went missing mid-capture never moves the capture to the system default")
    func repeatedMissingPin() throws {
        let route = route()
        let fallback = ResolvedInputDevice(uid: "built-in", selection: pin, match: .systemDefault)
        route.authorize(fallback, isNewSelection: false)
        route.authorize(nil, isNewSelection: false)
        #expect(throws: TimestampedInputFailure.deviceChanged(expected: "mic-a", bound: "built-in")) {
            try route.graph(boundUID: "built-in", isStillBound: { true })
        }

        let returned = ResolvedInputDevice(uid: "mic-b", selection: pin, match: .sameModel)
        route.authorize(returned, isNewSelection: false)
        #expect(try route.graph(boundUID: "mic-b", isStillBound: { true }).deviceUID == "mic-b")
    }

    @Test("a missing pin reports the lost device instead of choosing another one")
    func missingPin() {
        let uid = "viky-engine-no-such-device"
        let selection = AudioDeviceSelection.device(uid: uid, modelID: nil)
        #expect(throws: TimestampedInputFailure.deviceLost(uid)) {
            try route(uid: uid, selection: selection).deviceToPin(for: selection)
        }
    }

    @Test("a stalled reader gets the accepted audio, then the limit that was hit", arguments: [true, false])
    func overflow(duringStart: Bool) async throws {
        let route = route(capacitySamples: 2_000)
        let graph = try route.graph(boundUID: "mic-a", isStillBound: { true })
        if !duringStart { route.activate(graph, followsDefault: false) }
        let tap = try tap(route, graph)
        tap.consume(try buffer(0.5), hostTime: hostTime(milliseconds: 0))
        tap.consume(try buffer(0.5), hostTime: hostTime(milliseconds: 100))
        if duringStart { route.activate(graph, followsDefault: false) }
        tap.consume(try buffer(0.5, frames: 160), hostTime: hostTime(milliseconds: 200))
        route.finish()

        #expect(try await route.next()?.startSample == 0)
        await #expect(
            throws: TimestampedInputFailure.overflow(capacity: 2_000, buffered: 1_600, asked: 1_600)
        ) { try await route.next() }
    }

    @Test("a refused graph cannot publish its startup PCM or overflow after the input selection changes")
    func refusedStartup() async throws {
        let route = route(capacitySamples: 2_000)
        let refused = try route.graph(boundUID: "mic-a", isStillBound: { false })
        let refusedTap = try tap(route, refused)
        refusedTap.consume(try buffer(0.9))
        refusedTap.consume(try buffer(0.9))
        route.discardOpening(refused)

        route.authorize(
            ResolvedInputDevice(
                uid: "built-in", selection: .device(uid: "built-in", modelID: nil), match: .exact),
            isNewSelection: true)
        let replacement = try route.graph(boundUID: "built-in", isStillBound: { true })
        let replacementTap = try tap(route, replacement)
        replacementTap.consume(try buffer(0.4))
        route.activate(refused, followsDefault: false)
        refusedTap.consume(try buffer(0.9))
        route.discardOpening(refused)
        route.activate(replacement, followsDefault: false)
        route.finish()

        let packet = try #require(try await route.next())
        #expect(packet.deviceUID == "built-in")
        #expect(packet.graphEpoch == replacement.epoch)
        #expect(packet.samples == Array(repeating: 0.4, count: 1_600))
        #expect(try await route.next() == nil)
    }

    @Test("Stop discards audio from a graph that has yet to be verified")
    func stopDuringStartup() async throws {
        let route = route()
        let checked = Mutex(false)
        let graph = try route.graph(boundUID: "mic-a") {
            checked.withLock { $0 = true }
            return true
        }
        try tap(route, graph).consume(buffer(0.5))
        route.finish()
        route.activate(graph, followsDefault: false)
        #expect(try await route.next() == nil)
        #expect(checked.withLock { $0 } == false)
    }

    @Test("stopping drains verified audio and reports audio it could not attribute", arguments: [true, false])
    func stopping(isBound: Bool) async throws {
        let route = route()
        let graph = try route.graph(boundUID: "mic-a", isStillBound: { isBound })
        route.activate(graph, followsDefault: false)
        let tap = try tap(route, graph)
        tap.consume(try buffer(0.5), hostTime: hostTime(milliseconds: 0))
        route.finish()
        tap.consume(try buffer(0.5), hostTime: hostTime(milliseconds: 100))

        if isBound {
            #expect(try await route.next()?.startSample == 0)
            #expect(try await route.next() == nil)
        } else {
            await #expect(throws: TimestampedInputFailure.deviceLost("mic-a")) { try await route.next() }
        }
    }

    @Test("a buffer the tap cannot convert leaves a hole in the sample positions")
    func lostBuffersMovePositions() async throws {
        let route = route()
        let graph = try route.graph(boundUID: "mic-a", isStillBound: { true })
        route.activate(graph, followsDefault: false)
        let tap = try tap(route, graph)
        let integers = try #require(
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 2, interleaved: true))
        let unreadable = try #require(AVAudioPCMBuffer(pcmFormat: integers, frameCapacity: 1_600))
        unreadable.frameLength = 1_600
        tap.consume(unreadable, hostTime: hostTime(milliseconds: 0))
        tap.consume(try buffer(0.5), hostTime: hostTime(milliseconds: 100))
        #expect(try await route.next()?.startSample == 1_600)
    }

    @Test("stop ends the packets, and a second capture tells the first it was replaced")
    func captureLifetime() async throws {
        let input = AppleAudioInput(permission: {}, opensGraph: false)
        let device = ResolvedInputDevice(uid: "built-in", selection: .systemDefault, match: .systemDefault)
        var first = try await input.startTimestamped(on: device, capacitySamples: 16_000).makeAsyncIterator()
        var second = try await input.startTimestamped(on: device, capacitySamples: 16_000).makeAsyncIterator()
        await input.stop()
        do {
            _ = try await first.next()
            Issue.record("a replaced capture ended as if it had finished")
        } catch {
            #expect(error as? EngineFailure == TimestampedInputFailure.superseded)
        }
        #expect(try await second.next() == nil)
    }

    @Test("a capture without room for a sample is refused by name")
    func invalidCapacity() async {
        let input = AppleAudioInput(permission: {}, opensGraph: false)
        let device = ResolvedInputDevice(uid: "built-in", selection: .systemDefault, match: .systemDefault)
        await #expect(throws: TimestampedInputFailure.invalidCapacity(0)) {
            _ = try await input.startTimestamped(on: device, capacitySamples: 0)
        }
    }

    @Test("resolution tells an exact pin, a returned microphone and the system default apart")
    func resolution() {
        func resolve(
            _ selection: AudioDeviceSelection, _ devices: [AudioDevice], default defaultUID: String? = "built-in"
        ) -> ResolvedInputDevice? {
            AudioDeviceCatalog.resolvedInput(for: selection, devices: devices, defaultUID: defaultUID)
        }
        #expect(
            resolve(pin, [builtIn, returnedMicrophone, microphone])
                == ResolvedInputDevice(uid: "mic-a", selection: pin, match: .exact))
        #expect(
            resolve(pin, [builtIn, returnedMicrophone])
                == ResolvedInputDevice(uid: "mic-b", selection: pin, match: .sameModel))
        #expect(
            resolve(pin, [builtIn]) == ResolvedInputDevice(uid: "built-in", selection: pin, match: .systemDefault))
        #expect(
            resolve(.systemDefault, [builtIn, microphone])
                == ResolvedInputDevice(uid: "built-in", selection: .systemDefault, match: .systemDefault))
        #expect(resolve(pin, [], default: nil) == nil)
    }
}

private final class EpochLog: Sendable {
    private let state = Mutex<(epochs: [UInt64], waiter: CheckedContinuation<Void, Never>?)>(([], nil))

    var epochs: [UInt64] { state.withLock { $0.epochs } }

    func append(_ epoch: UInt64) {
        let waiter = state.withLock { state in
            state.epochs.append(epoch)
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func waitForFirst() async {
        await withCheckedContinuation { waiter in
            let isReady = state.withLock { state in
                guard state.epochs.isEmpty else { return true }
                state.waiter = waiter
                return false
            }
            if isReady { waiter.resume() }
        }
    }
}
