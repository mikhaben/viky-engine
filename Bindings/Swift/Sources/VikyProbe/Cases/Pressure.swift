import VikyEngineCore
import VikyRust

private let packetSamples = 160
private let capacitySamples = 1_600
private let sharedSamples = 4_000

@Sendable func runPressure() async throws {
    let arbiter = try InputArbiter()
    let shared = try AudioSampleBudget(limitSamples: sharedSamples)
    let source = SyntheticMicrophone(deviceUID: "probe-a")
    let input = try LeasedAudioInput(
        arbiter: arbiter, source: source.makeSource(), capacitySamples: capacitySamples, within: shared)

    try await checkKeepingUp(input, source, shared)
    try await checkStalledReader(input, source, shared)
    try await checkSharedLimit(arbiter, shared)
}

private func checkKeepingUp(
    _ input: LeasedAudioInput, _ microphone: SyntheticMicrophone, _ shared: AudioSampleBudget
) async throws {
    let packets = 1_000
    var reader = try await input.start().makeAsyncIterator()
    var peak = 0
    for packet in 0..<packets {
        microphone.send(packetSamples)
        peak = max(peak, shared.usedSamples)
        let chunk = await reader.next()
        try expect(chunk?.samples.count == packetSamples, "packet \(packet) did not arrive whole")
    }
    await input.stop()
    try expect(await reader.next() == nil, "a stopped take delivered more audio")
    try expect(input.captureOutcome == CaptureOutcome(), "a read take reported \(input.captureOutcome)")
    try expect(peak <= capacitySamples + packetSamples, "a read take held \(peak) samples")
    try expect(shared.usedSamples == 0, "a read take kept \(shared.usedSamples) samples reserved")
    print("scenario=pressure reader=steady samples=\(packets * packetSamples) peak=\(peak) retained=0")
}

private func checkStalledReader(
    _ input: LeasedAudioInput, _ microphone: SyntheticMicrophone, _ shared: AudioSampleBudget
) async throws {
    let audio = try await input.start()
    for _ in 0..<(capacitySamples / packetSamples + 1) { microphone.send(packetSamples) }
    await input.stop()

    let failure = input.captureOutcome.failure
    let limit =
        "max_buffered_samples=\(capacitySamples), buffered_samples=\(capacitySamples), "
        + "asked_samples=\(packetSamples)"
    try expect(failure?.code == "input-audio-overflow", "a stalled reader reported \(failure?.code ?? "nothing")")
    try expect(failure?.message == limit, "the overflow said \(failure?.message ?? "nothing")")
    let kept = await ranges(in: audio).reduce(0) { $0 + $1.count }
    try expect(kept == capacitySamples, "a stalled reader recovered \(kept) samples, expected \(capacitySamples)")
    try expect(shared.usedSamples == 0, "a stalled take kept \(shared.usedSamples) samples reserved")
    print("scenario=pressure reader=stalled accepted=\(kept) failure=input-audio-overflow \(limit)")
}

private func checkSharedLimit(_ arbiter: InputArbiter, _ shared: AudioSampleBudget) async throws {
    let first = try LeasedAudioInput(
        arbiter: arbiter, source: SyntheticMicrophone(deviceUID: "probe-a").makeSource(),
        capacitySamples: 2_400, within: shared)
    let second = try LeasedAudioInput(
        arbiter: arbiter, source: SyntheticMicrophone(deviceUID: "probe-b").makeSource(),
        capacitySamples: 2_400, within: shared)
    _ = try await first.start()
    let refusal = await startFailure(of: second)
    let limit = "max_buffered_samples=\(sharedSamples), buffered_samples=2400, asked_samples=2400"
    try expect(refusal?.message == limit, "a take past the shared limit got \(refusal?.message ?? "a microphone")")
    await first.cancel()
    try expect(shared.usedSamples == 0, "cancelled takes kept \(shared.usedSamples) samples reserved")
    print("scenario=pressure shared=refused-before-opening \(limit)")
}
