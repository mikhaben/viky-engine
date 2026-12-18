import VikyEngineCore
import VikyRust

private let played = ["started first", "ended first finished 0.1", "started second", "ended second finished 0.1"]

@Sendable func runSpeech() async throws {
    let reference = try await playWithEngineSession()
    let candidate = try await playWithRust()
    print("scenario=speech implementation=EngineSession trace=\(reference.joined(separator: ", "))")
    print("scenario=speech implementation=VikyRust trace=\(candidate.joined(separator: ", "))")
    try expect(reference == played, "EngineSession reported \(reference)")
    try expect(candidate == played, "VikyRust reported \(candidate)")
    try await checkMixedProviders()
}

private func playWithEngineSession() async throws -> [String] {
    let session = try EngineSession(modules: EngineModules(tts: NullTTS(), audioOutput: NullAudioOutput()))
    let events = await session.events()
    for request in ["first", "second"] {
        await session.send(
            .speak(text: request, voice: nil, request: TTSRequestID(rawValue: request), mode: .enqueue))
    }
    var trace: [String] = []
    for await event in events {
        switch event {
        case .speechStarted(let request, _):
            trace.append("started \(request.rawValue)")
        case .speechEnded(let request, let reason, let seconds, _):
            trace.append("ended \(request.rawValue) \(describe(reason)) \(seconds)")
            if request == "second" { await session.shutdown() }
        default:
            continue
        }
    }
    return trace
}

private func playWithRust() async throws -> [String] {
    let session = try RustSpeechSession(output: NullAudioOutput())
    let events = await session.events()
    for request in ["first", "second"] {
        let spoken = TTSRequest(id: TTSRequestID(rawValue: request), text: request)
        _ = try await session.speak(spoken, using: .engine(NullTTS()), mode: .enqueue)
    }
    var trace: [String] = []
    for await event in events {
        switch event {
        case .started(let request, _):
            trace.append("started \(request.rawValue)")
        case .ended(let request, let outcome):
            trace.append("ended \(request.rawValue) \(describe(outcome.reason)) \(outcome.playedSeconds)")
            if request == "second" { await session.shutdown() }
        case .firstFrameRendered(let request):
            throw ProbeFailure(description: "\(request.rawValue) claimed a rendered frame on an output without one")
        default:
            continue
        }
    }
    return trace
}

private func checkMixedProviders() async throws {
    let session = try RustSpeechSession(output: NullAudioOutput())
    let keyless = CloudSpeech(provider: .openAI, model: "gpt-4o-mini-tts", apiKey: "")
    let refused = try await session.speak(
        TTSRequest(id: "cloud", text: "no key"), using: .cloud(keyless), mode: .enqueue)
    let spoken = try await session.speak(
        TTSRequest(id: "local", text: "hello"), using: .engine(NullTTS()), mode: .enqueue)

    let failed = await refused.ended()
    try expect(describe(failed.reason) == "missing-api-key", "the keyless request ended \(describe(failed.reason))")
    try await spoken.opened()
    let finished = await spoken.ended()
    try expect(finished.reason == .finished, "the local request ended \(describe(finished.reason))")

    await session.shutdown()
    do {
        _ = try await session.speak(TTSRequest(id: "late", text: "late"), using: .engine(NullTTS()))
        throw ProbeFailure(description: "a closed session accepted a request")
    } catch let failure as EngineFailure {
        try expect(failure.code == "session-closed", "a closed session refused with \(failure.code)")
    }
    print("scenario=speech mixed=missing-api-key,finished closed=session-closed")
}

private func describe(_ reason: SpeechEndReason) -> String {
    switch reason {
    case .finished: "finished"
    case .cancelled: "cancelled"
    case .failed(let failure): failure.code
    }
}
