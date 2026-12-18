import Foundation
import Network
import VikyEngineCore
import VikyEngineServer
import VikyRust

private struct WireVoice: TTSEngine {
    static let heldLine = "held"

    let id = ModuleID(rawValue: "wire-voice")
    let capabilities = TTSCapabilities(voices: [], streamingAudioOut: true, outputSampleRate: 16_000)

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func cancel(_ id: TTSRequestID) async {}

    func synthesize(_ request: TTSRequest) -> AsyncThrowingStream<TTSChunk, Error> {
        AsyncThrowingStream { chunks in
            chunks.yield(TTSChunk(samples: [Float](repeating: 0.25, count: 1_600), sampleRate: 16_000))
            if request.text != Self.heldLine { chunks.finish() }
        }
    }
}

@Sendable func runSocketScenario() async throws {
    let bearer = UUID().uuidString
    let cannedText = "synthetic socket turn"
    var policy = SessionPolicy()
    policy.retainTakeAudio = true
    let modules = EngineModules(
        audio: NullAudioInput(), stt: NullSTT(cannedText: cannedText), tts: WireVoice(),
        audioOutput: NullAudioOutput())
    let session = try RustSession(modules: modules, policy: policy)
    let server = EngineServer(endpoint: session, configuration: .init(token: bearer))
    let client = URLSession(configuration: .ephemeral)
    defer { client.invalidateAndCancel() }

    do {
        let port = try await server.start()
        try await checkRejectedUpgrade(port: port)
        print("scenario=socket implementation=VikyRust invalidUpgrade=401")

        guard let url = URL(string: "ws://127.0.0.1:\(port)/") else {
            throw ProbeFailure(description: "cannot form the loopback WebSocket URL for port \(port)")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let socket = client.webSocketTask(with: request)
        socket.resume()
        try await withinSocketDeadline("the authenticated turn") {
            try await withTaskCancellationHandler {
                try await checkWireTurn(socket, session: session, cannedText: cannedText)
            } onCancel: {
                socket.cancel()
            }
        }
        try await withinSocketDeadline("speech over a live turn") {
            try await withTaskCancellationHandler {
                try await checkWireSpeech(socket)
            } onCancel: {
                socket.cancel()
            }
        }

        await server.stop()
        try await checkHostAfterStop(session)
    } catch {
        await server.stop()
        await session.shutdown()
        throw error
    }
    await session.shutdown()
}

private func checkRejectedUpgrade(port: Int) async throws {
    guard let rawPort = UInt16(exactly: port), let endpointPort = NWEndpoint.Port(rawValue: rawPort) else {
        throw ProbeFailure(description: "invalid bound loopback port \(port)")
    }
    let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: .tcp)
    let request = [
        "GET / HTTP/1.1",
        "Host: 127.0.0.1:\(port)",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
        "Sec-WebSocket-Version: 13",
        "Authorization: Bearer incorrect",
        "",
        "",
    ].joined(separator: "\r\n")
    let expected = Data("HTTP/1.1 401 ".utf8)
    connection.start(queue: .global())
    defer { connection.cancel() }

    try await withinSocketDeadline("the invalid-token upgrade response") {
        let status: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.send(
                    content: Data(request.utf8),
                    completion: .contentProcessed { error in
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        connection.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) {
                            data, _, _, error in
                            if let error {
                                continuation.resume(throwing: error)
                            } else {
                                continuation.resume(returning: data ?? Data())
                            }
                        }
                    })
            }
        } onCancel: {
            connection.cancel()
        }
        try expect(
            status == expected,
            "invalid-token upgrade expected HTTP 401, got \(String(decoding: status, as: UTF8.self))")
    }
}

private func checkWireTurn(_ socket: URLSessionWebSocketTask, session: RustSession, cannedText: String) async throws {
    try await socket.send(.string(#"{"v":1,"type":"turn.start","origin":"human"}"#))
    let started = try await receiveEvent(socket)
    try expect(started.event == .turnStarted(turn: 1, origin: .human), "wire did not deliver the first human turn")
    let capturing = try await receiveEvent(socket)
    try expect(capturing.event == .sessionState(.capturing), "wire did not report capture starting")

    let samples = [Float](repeating: 0.5, count: 16_000)
    await session.pushAudio(samples)
    let level = try await receiveEvent(socket)
    guard case .audioLevel(_, let peak, .capture) = level.event, peak == 0.5 else {
        throw ProbeFailure(description: "wire did not report the injected audio level")
    }

    try await socket.send(.string(#"{"v":1,"type":"turn.stop"}"#))
    let transcribing = try await receiveEvent(socket)
    try expect(transcribing.event == .sessionState(.transcribing), "wire did not report transcription starting")
    let completed = try await receiveEvent(socket)
    guard case .turnCompleted(let turn, let transcript, _) = completed.event,
        turn == 1, transcript.state == .final, transcript.text == cannedText
    else {
        throw ProbeFailure(description: "wire did not report the first turn completing with the expected final result")
    }
    let idle = try await receiveEvent(socket)
    try expect(idle.event == .sessionState(.idle), "wire did not report idle after completion")

    let frames = [started, capturing, level, transcribing, completed, idle]
    try expect(frames.allSatisfy { $0.v == 1 && $0.at.isFinite && $0.at >= 0 }, "invalid v1 frame version or timestamp")
    try expect(started.seq == 1, "the first wire event should have sequence 1, got \(started.seq)")
    let stampsInOrder = zip(frames, frames.dropFirst()).allSatisfy { previous, next in
        previous.seq < next.seq && previous.at <= next.at
    }
    try expect(stampsInOrder, "wire stamps are out of order or a sequence number repeated")
    let retained = await session.takeAudio(for: turn)
    try expect(retained == samples, "host retained a different take after wire completion")
    let trace = frames.map { describe($0.event) ?? "audio.level" }.joined(separator: " ")
    print("wire=\(trace) samples=\(retained?.count ?? 0)")
}

private func checkWireSpeech(_ socket: URLSessionWebSocketTask) async throws {
    let steps: [(commands: [String], events: [String])] = [
        (
            [#"{"v":1,"type":"turn.start","origin":"human","transcribe":false}"#],
            ["turn.started(2)", "capturing"]
        ),
        (
            [#"{"v":1,"type":"speak","text":"held","request":"r1"}"#],
            ["speaking", "speech.started(r1)"]
        ),
        (
            [
                #"{"v":1,"type":"speak","text":"held","request":"r2","mode":"interrupt"}"#,
                #"{"v":1,"type":"speak","text":"held","request":"r3","mode":"enqueue"}"#,
                #"{"v":1,"type":"speak.cancel","request":"r3"}"#,
                #"{"v":1,"type":"speak.cancel","request":"r2"}"#,
            ],
            [
                "speech.ended(r1,cancelled)", "speech.started(r2)", "speech.ended(r3,cancelled)",
                "speech.ended(r2,cancelled)", "capturing",
            ]
        ),
        (
            [#"{"v":1,"type":"speak","text":"short","request":"r4"}"#],
            ["speaking", "speech.started(r4)", "speech.ended(r4,finished)", "capturing"]
        ),
        (
            [#"{"v":1,"type":"turn.cancel","reason":"user"}"#],
            ["turn.cancelled(2)", "idle"]
        ),
    ]
    for (commands, expected) in steps {
        for command in commands { try await socket.send(.string(command)) }
        var received: [String] = []
        for _ in expected {
            let event = try await receiveEvent(socket).event
            received.append(describeSpeech(event) ?? describe(event) ?? "audio.level")
        }
        try expect(received == expected, "wire speech expected \(expected), got \(received)")
    }
    let trace = steps.flatMap { $0.events }.joined(separator: " ")
    print("wireSpeech=\(trace)")
}

private func describeSpeech(_ event: EngineEvent) -> String? {
    switch event {
    case .speechStarted(let request, _): "speech.started(\(request.rawValue))"
    case .speechEnded(let request, .finished, _, _): "speech.ended(\(request.rawValue),finished)"
    case .speechEnded(let request, .cancelled, _, _): "speech.ended(\(request.rawValue),cancelled)"
    case .speechEnded(let request, .failed(let failure), _, _): "speech.ended(\(request.rawValue),\(failure.code))"
    default: nil
    }
}

private func receiveEvent(_ socket: URLSessionWebSocketTask) async throws -> EventFrame {
    guard case .string(let text) = try await socket.receive() else {
        throw ProbeFailure(description: "expected a v1 JSON text frame")
    }
    return try JSONDecoder().decode(EventFrame.self, from: Data(text.utf8))
}

private func checkHostAfterStop(_ session: RustSession) async throws {
    let events = await session.events()
    await session.send(.startTurn(origin: .human, transcribe: false))
    await session.send(.cancelTurn(reason: .user))

    try await withinSocketDeadline("the in-process turn after server stop") {
        let expected: [EngineEvent] = [
            .turnStarted(turn: 3, origin: .human),
            .sessionState(.capturing),
            .turnCancelled(turn: 3, reason: .user, verdict: nil),
            .sessionState(.idle),
        ]
        var iterator = events.makeAsyncIterator()
        for event in expected {
            let actual = await iterator.next()
            try expect(actual == event, "host after server stop expected \(event), got \(String(describing: actual))")
        }
        print("hostAfterServerStop=\(expected.compactMap(describe).joined(separator: " "))")
    }
}

private func withinSocketDeadline(
    _ outcome: String, _ operation: @escaping @Sendable () async throws -> Void
) async throws {
    let seconds = 10
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw ProbeFailure(description: "timed out after \(seconds)s waiting for \(outcome)")
        }
        defer { group.cancelAll() }
        _ = try await group.next()
    }
}
