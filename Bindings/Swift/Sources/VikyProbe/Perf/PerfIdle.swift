import Foundation
import VikyEngineAppleAudio
import VikyEngineCore
import VikyRust

private let idleSeconds = 15

@Sendable func runPerfIdle() async throws {
    try await rest("without-engine")
    let before = try ProcessUsage.read()
    let started = ContinuousClock.now
    let input = AppleAudioInput()
    let output = AppleAudioOutput()
    let arbiter = try InputArbiter()
    let source = InputPacketSource(input)
    let sessions = try (0..<4).map { _ in
        try RustSession(
            modules: EngineModules(
                audio: try LeasedAudioInput(arbiter: arbiter, source: source, capacitySamples: 56_000), stt: NullSTT()))
    }
    let speech = try RustSpeechSession(output: output)
    let elapsed = ContinuousClock.now - started
    let after = try ProcessUsage.read()
    PerfRow("launch", "build-engine-objects", per: "launch", units: 1).report([
        ("wall_ms", rounded(elapsed / .milliseconds(1))),
        ("cpu_ms", rounded(Double(after.cpuNanoseconds - before.cpuNanoseconds) / 1_000_000)),
        ("footprint_added_kb", rounded((Double(after.footprint) - Double(before.footprint)) / 1_024)),
    ])
    try await rest("with-engine")
    for session in sessions { await session.shutdown() }
    await speech.shutdown()
}

private func rest(_ step: String) async throws {
    try await Task.sleep(for: .seconds(1))
    let before = try ProcessUsage.read()
    try await Task.sleep(for: .seconds(idleSeconds))
    let after = try ProcessUsage.read()
    PerfRow("idle", step, per: "second", units: Double(idleSeconds)).report([
        ("idle_wakeups", rounded(Double(after.idleWakeups - before.idleWakeups) / Double(idleSeconds))),
        ("interrupt_wakeups", rounded(Double(after.interruptWakeups - before.interruptWakeups) / Double(idleSeconds))),
        ("cpu_us", rounded(Double(after.cpuNanoseconds - before.cpuNanoseconds) / 1_000 / Double(idleSeconds))),
    ])
}
