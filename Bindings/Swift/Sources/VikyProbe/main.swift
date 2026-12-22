import Foundation

let scenarios: [String: @Sendable () async throws -> Void] = [
    "activation": runActivation,
    "compare": runCompare,
    "long-take": runLongTake,
    "meeting": runMeeting,
    "models": runModels,
    "overlap": runOverlap,
    "perf-dictation": runPerfDictation,
    "perf-cloud": runPerfCloud,
    "perf-idle": runPerfIdle,
    "perf-meeting": runPerfMeeting,
    "perf-meeting-long": runPerfMeetingLong,
    "perf-realtime": runPerfRealtime,
    "perf-speech": runPerfSpeech,
    "perf-streaming": runPerfStreaming,
    "perf-transcript": runPerfTranscript,
    "pressure": runPressure,
    "socket": runSocketScenario,
    "speech": runSpeech,
    "transcript": runTranscript,
    "turn": runTurnScenario,
]

let requested = Array(CommandLine.arguments.dropFirst())
guard requested.count == 1, let name = requested.first, let scenario = scenarios[name] else {
    let known = scenarios.keys.sorted().joined(separator: ", ")
    FileHandle.standardError.write(
        Data("unknown scenario \(requested); usage: VikyProbe <scenario>, scenarios: \(known)\n".utf8))
    exit(2)
}

do {
    try await scenario()
    print("PASS \(name)")
} catch {
    FileHandle.standardError.write(Data("FAIL \(name): \(error)\n".utf8))
    exit(1)
}
