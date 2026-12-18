import Foundation
import VikyEngineCore
import VikyRust

private struct TurnReport: Equatable {
    var recorded: [String] = []
    var reads: [[Float]?] = []
    var readAfterNextStart: [Float]?
    var closed: [String] = []
}

private let pcm: [Float] = (0..<16_000).map { $0.isMultiple(of: 2) ? 0.5 : -0.5 }

@Sendable func runTurnScenario() async throws {
    for retains in [true, false] {
        let expected = TurnReport(
            recorded: ["turn.started(1)", "capturing", "turn.completed(1,empty)", "idle"],
            reads: retains ? [pcm, pcm] : [nil, nil],
            readAfterNextStart: nil,
            closed: ["turn.started(2)", "capturing", "turn.cancelled(2)", "idle"])
        var policy = SessionPolicy()
        policy.retainTakeAudio = retains

        let modules = { EngineModules(audio: NullAudioInput()) }
        let sessions: [(name: String, session: any ProbeSession)] = [
            ("VikyRust", try RustSession(modules: modules(), policy: policy)),
            ("EngineSession", try EngineSession(modules: modules(), policy: policy)),
        ]
        for (name, session) in sessions {
            let report = try await record(with: session)
            print("scenario=turn implementation=\(name) retained=\(retains)")
            print("trace=\((report.recorded + report.closed).joined(separator: " "))")
            print("samples=\(report.reads.map { $0?.count ?? 0 })")
            try expect(
                report == expected,
                "\(name) with retention \(retains) recorded \(report.recorded), closed \(report.closed), "
                    + "or returned different samples")
        }
    }
}

private func record(with session: any ProbeSession) async throws -> TurnReport {
    var report = TurnReport()
    var events = await session.events().makeAsyncIterator()

    await session.send(.startTurn(origin: .human, transcribe: false))
    await session.pushAudio(pcm)
    while let event = await events.next() {
        if let line = describe(event) { report.recorded.append(line) }
        if case .audioLevel = event { await session.send(.stopTurn) }
        if event == .sessionState(.idle) { break }
    }
    report.reads = [await session.takeAudio(for: 1), await session.takeAudio(for: 1)]
    if let take = report.reads.first ?? nil { try saveOnce(take) }

    await session.send(.startTurn(origin: .human, transcribe: false))
    report.readAfterNextStart = await session.takeAudio(for: 1)
    await session.shutdown()
    while let event = await events.next() {
        if let line = describe(event) { report.closed.append(line) }
    }
    return report
}

private func saveOnce(_ samples: [Float]) throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "viky-probe-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let data = samples.withUnsafeBytes { Data($0) }
    let file = directory.appending(path: "take.f32")
    try data.write(to: file, options: .withoutOverwriting)
    try expect(Data(contentsOf: file) == data, "the saved take differs from the capture")
    print("saved=1 bytes=\(data.count)")
}
