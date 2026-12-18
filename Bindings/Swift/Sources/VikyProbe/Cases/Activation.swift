import VikyEngineCore
import VikyRust

@Sendable func runActivation() async throws {
    let microphone = SyntheticMicrophone(deviceUID: "probe-a")
    let policy = ActivationPolicy(
        speechThresholdDBFS: -40, windowSamples: 800, attackSamples: 3_200, hangoverSamples: 24_000)
    let monitor = try SpeechMonitor(
        arbiter: InputArbiter(), source: microphone.makeSource(), capacitySamples: 160_000, policy: policy)
    var edges = try await monitor.arm(on: .systemDefault).makeAsyncIterator()

    microphone.send(2_400)
    microphone.send(800, amplitude: 0)
    microphone.send(4_800)
    microphone.send(24_000, amplitude: 0)
    let triggered = try await nextStart(&edges)
    try expect(triggered.atSample == 6_400, "speech started at \(triggered.atSample), expected 6400")
    let silenceEnd = try await nextEnd(&edges, because: .silence)
    try expect(silenceEnd == 32_000, "silence ended speech at \(silenceEnd), expected 32000")
    let triggeredAudio = try await triggered.utterance.start()
    await triggered.utterance.stop()
    let triggeredRanges = await ranges(in: triggeredAudio)
    try expect(
        triggeredRanges == [6_400..<8_000, 8_000..<32_000], "the first utterance carried \(triggeredRanges)")
    print("scenario=activation rejected=0..<2400 triggered=\(triggeredRanges) end=silence")

    microphone.send(3_200)
    let rearmed = try await nextStart(&edges)
    try expect(rearmed.atSample == 35_200, "rearmed speech started at \(rearmed.atSample), expected 35200")
    microphone.send(1_600)
    let rearmedAudio = try await rearmed.utterance.start()
    await monitor.disarm()
    let disarmedEnd = try await nextEnd(&edges, because: .disarmed)
    await rearmed.utterance.stop()
    let rearmedRanges = await ranges(in: rearmedAudio)
    try expect(disarmedEnd == 36_800, "disarming ended speech at \(disarmedEnd), expected 36800")
    try expect(rearmedRanges == [35_200..<36_800], "the second utterance carried \(rearmedRanges)")
    try expect(await edges.next() == nil, "a disarmed monitor reported another edge")
    try expect(microphone.log == ["open", "stop"], "one armed monitor opened the graph as \(microphone.log)")
    print("scenario=activation rearmed=\(rearmedRanges) end=disarmed graphs=1")
}

private func nextStart(
    _ edges: inout AsyncStream<SpeechEdge>.Iterator
) async throws -> (utterance: SpeechUtterance, atSample: Int64) {
    guard case .started(let utterance, let atSample) = await edges.next() else {
        throw ProbeFailure(description: "expected speech to start")
    }
    return (utterance, atSample)
}

private func nextEnd(
    _ edges: inout AsyncStream<SpeechEdge>.Iterator, because expected: SpeechEndCause
) async throws -> Int64 {
    guard case .ended(let atSample, let cause) = await edges.next(), cause == expected else {
        throw ProbeFailure(description: "expected speech to end because of \(expected)")
    }
    return atSample
}
