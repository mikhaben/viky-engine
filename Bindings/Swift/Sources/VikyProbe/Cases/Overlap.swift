import Synchronization
import VikyEngineAppleAudio
import VikyEngineCore
import VikyRust

private let overlapRounds = 200

@Sendable func runOverlap() async throws {
    let arbiter = try InputArbiter()
    try await checkHandoffOrder(arbiter)
    try await checkContention(arbiter)
    try await checkLateDevicePackets(arbiter)
}

private func checkHandoffOrder(_ arbiter: InputArbiter) async throws {
    let microphone = SyntheticMicrophone(deviceUID: "probe-a")
    let source = microphone.makeSource()
    let first = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)
    let second = try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 16_000)

    let firstAudio = try await first.start()
    let refusal = await startFailure(of: second)
    try expect(refusal?.code == "input-busy", "an overlapping take got \(refusal?.code ?? "the microphone")")
    microphone.send(160)
    microphone.setClock(samples: 240)
    try expect(first.setPaused(true), "the live take refused a pause")
    microphone.send(160)
    await first.stop()
    let secondAudio = try await second.start()
    await first.stop()
    await first.cancel()
    try expect(!first.setPaused(false), "a finished take accepted a resume")
    microphone.send(160)
    await second.stop()

    let firstRanges = await ranges(in: firstAudio)
    let secondRanges = await ranges(in: secondAudio)
    try expect(firstRanges == [0..<160, 160..<240], "the first take admitted \(firstRanges)")
    try expect(secondRanges == [320..<480], "the second take admitted \(secondRanges)")
    try expect(microphone.log == ["open", "stop", "open", "stop"], "the graph saw \(microphone.log)")
    print("scenario=overlap order=first,busy,first-stopped,second first=\(firstRanges) second=\(secondRanges)")
}

private func checkContention(_ arbiter: InputArbiter) async throws {
    for round in 0..<overlapRounds {
        let takes = try (0..<2).map { _ in
            try LeasedAudioInput(
                arbiter: arbiter, source: SyntheticMicrophone(deviceUID: "probe-a").makeSource(),
                capacitySamples: 1_600)
        }
        async let left = startFailure(of: takes[0])
        async let right = startFailure(of: takes[1])
        let failures = await [left, right].compactMap(\.self)
        try expect(
            failures.map(\.code) == ["input-busy"],
            "round \(round): two takes racing for one device failed with \(failures.map(\.code))")
        for take in takes { await take.stop() }
    }
    print("scenario=overlap contention=\(overlapRounds) admitted=1 refused=input-busy")
}

private func checkLateDevicePackets(_ arbiter: InputArbiter) async throws {
    let microphone = SyntheticMicrophone(deviceUID: "probe-a")
    let input = try LeasedAudioInput(arbiter: arbiter, source: microphone.makeSource(), capacitySamples: 16_000)
    let audio = try await input.start()
    microphone.send(160)
    microphone.rebuild(on: "probe-b")
    microphone.send(160)
    microphone.send(160, lateFrom: "probe-a")
    microphone.send(160)
    await input.stop()

    let admitted = await ranges(in: audio)
    let outcome = input.captureOutcome
    try expect(admitted == [0..<160, 160..<320, 480..<640], "the switched take admitted \(admitted)")
    try expect(outcome == CaptureOutcome(lostSamples: 160), "the switched take reported \(outcome)")
    print("scenario=overlap switched=\(admitted) lateSamplesRejected=\(outcome.lostSamples)")
}

func startFailure(of input: LeasedAudioInput) async -> EngineFailure? {
    do throws(EngineFailure) {
        _ = try await input.start()
        return nil
    } catch {
        return error
    }
}

func ranges(in audio: AsyncStream<AudioChunk>) async -> [Range<Int64>] {
    var ranges: [Range<Int64>] = []
    for await chunk in audio {
        ranges.append(chunk.startSample..<chunk.startSample + Int64(chunk.samples.count))
    }
    return ranges
}

final class SyntheticMicrophone: Sendable {
    private struct State {
        var deviceUID: String
        var epoch: UInt64 = 0
        var nextSample: Int64 = 0
        var now: UInt64 = 0
        var packets: InputPacketSource.Packets.Continuation?
        var log: [String] = []
    }

    private static let sampleNanoseconds: UInt64 = 62_500
    private let state: Mutex<State>

    init(deviceUID: String) {
        state = Mutex(State(deviceUID: deviceUID))
    }

    var log: [String] { state.withLock { $0.log } }

    func makeSource() -> InputPacketSource {
        InputPacketSource(
            devices: { () async throws(EngineFailure) in [] },
            observeDevices: { _ in return {} },
            route: { _ throws(EngineFailure) in
                InputPacketSource.Route(deviceUID: self.state.withLock { $0.deviceUID }) { _ throws(EngineFailure) in
                    self.open()
                }
            },
            select: { _ in },
            stop: { self.close() },
            now: { self.state.withLock { $0.now } })
    }

    func setClock(samples: UInt64) {
        state.withLock { $0.now = samples * Self.sampleNanoseconds }
    }

    func rebuild(on deviceUID: String) {
        state.withLock { state in
            state.deviceUID = deviceUID
            state.epoch += 1
        }
    }

    func send(_ count: Int, amplitude: Float = 0.5, lateFrom deviceUID: String? = nil) {
        state.withLock { state in
            let captured = UInt64(state.nextSample) * Self.sampleNanoseconds
            state.packets?.yield(
                TimestampedInputPacket(
                    samples: Array(repeating: amplitude, count: count), startSample: state.nextSample,
                    captureNanoseconds: captured,
                    graphEpoch: deviceUID == nil ? state.epoch : state.epoch - 1,
                    deviceUID: deviceUID ?? state.deviceUID))
            state.nextSample += Int64(count)
            state.now = max(state.now, UInt64(state.nextSample) * Self.sampleNanoseconds)
        }
    }

    private func open() -> InputPacketSource.Packets {
        let (stream, packets) = InputPacketSource.Packets.makeStream()
        state.withLock { state in
            state.log.append("open")
            state.epoch += 1
            state.packets = packets
        }
        return stream
    }

    private func close() {
        let packets = state.withLock { state in
            state.log.append("stop")
            defer { state.packets = nil }
            return state.packets
        }
        packets?.finish()
    }
}
