import Foundation
import NIOWebSocket
import Testing
import VikyEngineCore

@testable import VikyEngineServer

/// The facade against real sockets: every test here binds an ephemeral port, connects a real
/// WebSocket client, and asserts on bytes that crossed it.
///
/// Two rules keep them deterministic rather than merely usually-green. First, sequencing is on the
/// engine's own events, never on wall time — a test that needs a chunk of audio to have been folded
/// in waits for the `audio.level` frame that folding produces, exactly as `EngineSessionTests` does
/// in-process. Second, every wait is bounded by the test client, so a server that stops answering
/// fails a test instead of wedging the run.
@Suite struct EngineServerTests {

    // MARK: - Harness

    private func session(stt: any STTEngine = NullSTT(cannedText: "hello world")) -> EngineSession {
        try! EngineSession(
            modules: EngineModules(audio: NullAudioInput(), stt: stt)
        )
    }

    /// A second of audio well clear of the −45 dBFS silence floor and the 0.3 s minimum take, so a
    /// turn driven over the wire is transcribed rather than gated.
    private func loudSamples(seconds: Double = 1) -> [Float] {
        [Float](repeating: 0.5, count: Int(16_000 * seconds))
    }

    /// Starts a server on an ephemeral port and stops it however the body ends — a test that throws
    /// must not leave a listening socket behind for the next one.
    private func withServer<T>(
        _ session: EngineSession,
        configuration: EngineServer.Configuration = EngineServer.Configuration(),
        _ body: (EngineServer, Int) async throws -> T
    ) async throws -> T {
        let server = EngineServer(session: session, configuration: configuration)
        let port = try await server.start()
        do {
            let result = try await body(server, port)
            await server.stop()
            return result
        } catch {
            await server.stop()
            throw error
        }
    }

    private func decode(_ json: String) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return try #require(object as? [String: Any])
    }

    /// Reads frames until one of the wanted `type` arrives, returning it and everything skipped on
    /// the way — which is what lets a test assert on the sequence as well as the frame.
    private func read(
        from client: TestWebSocketClient,
        until type: String,
        within seconds: Double = 10
    ) async throws -> (matched: [String: Any], all: [[String: Any]]) {
        var seen: [[String: Any]] = []
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            let frame = try decode(try await client.nextText(within: seconds, "a `\(type)` frame"))
            seen.append(frame)
            if frame["type"] as? String == type { return (frame, seen) }
        }
        throw TestFailure("no `\(type)` frame in \(seconds)s; saw \(seen.compactMap { $0["type"] as? String })")
    }

    private struct TestFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: - A turn over the wire

    /// The flagship: a whole dictation turn started and stopped from the socket, arriving as
    /// canonically stamped frames.
    ///
    /// The audio is pushed in-process on purpose — `pushAudio` is not a wire command, and the host
    /// owning the microphone is the arrangement this facade is built for.
    @Test(.timeLimit(.minutes(1)))
    func aTurnDrivenFromTheWireArrivesAsStampedFrames() async throws {
        let session = session()
        try await withServer(session) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            let started = try await read(from: client, until: "turn.started")
            #expect(started.matched["turn"] as? Int == 1)
            #expect(started.matched["origin"] as? String == "human")

            // The stop rides on `audio.level`: that frame exists only once the machine has folded
            // the chunk in, so the take is guaranteed to clear the duration gate by the time it is
            // gated.
            await session.pushAudio(loudSamples())
            _ = try await read(from: client, until: "audio.level")

            client.send(text: #"{"v":1,"type":"turn.stop"}"#)
            let completed = try await read(from: client, until: "turn.completed")

            let transcript = try #require(completed.matched["transcript"] as? [String: Any])
            #expect(transcript["text"] as? String == "hello world")
            #expect(transcript["state"] as? String == "final")

            // Every frame of the turn, in the envelope the library promises.
            let frames = started.all + completed.all
            #expect(frames.allSatisfy { $0["v"] as? Int == 1 })

            let sequence = frames.compactMap { $0["seq"] as? Int }
            #expect(sequence.count == frames.count)
            #expect(sequence.first == 1, "the first frame a client sees is the server's first frame")
            #expect(sequence == sequence.sorted(), "seq is monotonic")
            #expect(Set(sequence).count == sequence.count, "and never repeats")

            let stamps = frames.compactMap { $0["at"] as? Double }
            #expect(stamps.count == frames.count)
            #expect(stamps == stamps.sorted(), "`at` never goes backwards")

            await client.close()
        }
    }

    /// One encode, the same bytes to everyone: two consumers' transcripts have to be comparable
    /// byte for byte, which is the property multi-client debugging is built on.
    @Test(.timeLimit(.minutes(1)))
    func everyClientGetsByteIdenticalFrames() async throws {
        let session = session()
        try await withServer(session) { server, port in
            let first = try await TestWebSocketClient.connect(port: port)
            let second = try await TestWebSocketClient.connect(port: port)
            try await awaitRegistration(of: 2, on: server)

            // Only one of them drives the turn — the other is a bystander, and must still see every
            // byte of it.
            var firstFrames: [String] = []
            func readFirst(until isTheOne: (String) -> Bool) async throws {
                while true {
                    let text = try await first.nextText(within: 10, "the first client's frames")
                    firstFrames.append(text)
                    if isTheOne(text) { return }
                }
            }

            first.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            // Audio pushed before the session has handled `turn.start` goes nowhere — the capture
            // stream does not exist yet — so the push waits for the frame that says it does.
            try await readFirst { $0.contains(#""type":"turn.started""#) }

            await session.pushAudio(loudSamples())
            try await readFirst { $0.contains(#""type":"audio.level""#) }

            first.send(text: #"{"v":1,"type":"turn.stop"}"#)
            try await readFirst { $0.contains(#""type":"session.state""#) && $0.contains(#""state":"idle""#) }

            var secondFrames: [String] = []
            for _ in firstFrames {
                secondFrames.append(try await second.nextText(within: 10, "the second client's frames"))
            }

            #expect(firstFrames == secondFrames)
            #expect(firstFrames.count >= 5)

            await first.close()
            await second.close()
        }
    }

    // MARK: - The bearer gate

    @Test(.timeLimit(.minutes(1)))
    func aWrongOrMissingTokenIsRefusedWithAPlain401BeforeTheUpgrade() async throws {
        let configuration = EngineServer.Configuration(token: "s3cret")
        try await withServer(session(), configuration: configuration) { _, port in
            let missing = try await RawHTTP.upgradeRequest(port: port)
            #expect(missing.hasPrefix("HTTP/1.1 401 Unauthorized"))
            #expect(missing.contains("WWW-Authenticate: Bearer"))
            // Nothing was upgraded, so nothing that follows can be a frame.
            #expect(!missing.contains("101 Switching Protocols"))

            let wrong = try await RawHTTP.upgradeRequest(port: port, token: "guess")
            #expect(wrong.hasPrefix("HTTP/1.1 401 Unauthorized"))

            // And a real client is told, by its own upgrade machinery, that it was refused.
            await #expect(throws: TestWebSocketClient.Failure.self) {
                _ = try await TestWebSocketClient.connect(port: port)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func theRightTokenUpgradesAndTheSocketWorks() async throws {
        let session = session()
        let configuration = EngineServer.Configuration(token: "s3cret")
        try await withServer(session, configuration: configuration) { _, port in
            let client = try await TestWebSocketClient.connect(port: port, token: "s3cret")
            client.send(text: #"{"v":1,"type":"turn.start","origin":"api"}"#)
            let started = try await read(from: client, until: "turn.started")
            #expect(started.matched["origin"] as? String == "api")
            await client.close()
        }
    }

    /// A browser, a health check, a curl. It is told what the port is for rather than left hanging.
    @Test(.timeLimit(.minutes(1)))
    func aPlainHTTPRequestIsToldToUpgrade() async throws {
        try await withServer(session()) { _, port in
            let response = try await RawHTTP.plainGet(port: port)
            #expect(response.hasPrefix("HTTP/1.1 426 Upgrade Required"))
            #expect(response.contains("Upgrade: websocket"))
        }
    }

    /// The drive-by case: a page on some other site opening `ws://127.0.0.1:<port>`. A WebSocket
    /// handshake is exempt from the same-origin policy, so loopback alone would not stop it — and
    /// with no token configured, nothing else would either.
    @Test(.timeLimit(.minutes(1)))
    func aRemoteWebOriginIsRefusedEvenWithNoTokenConfigured() async throws {
        try await withServer(session()) { _, port in
            let refused = try await RawHTTP.upgradeRequest(port: port, origin: "https://evil.example")
            #expect(refused.hasPrefix("HTTP/1.1 403 Forbidden"))
            #expect(!refused.contains("101 Switching Protocols"))

            // An Electron renderer or a local dev server is not the drive-by case.
            let allowed = try await RawHTTP.upgradeRequest(port: port, origin: "http://localhost:3000")
            #expect(allowed.hasPrefix("HTTP/1.1 101 Switching Protocols"))
        }
    }

    // MARK: - Frames the server cannot use

    @Test(.timeLimit(.minutes(1)))
    func anOutOfRangeSessionPolicyIsRejectedAtTheWireBoundary() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(text: #"{"v":1,"type":"session.configure","policy":{"maxTakeSeconds":1e300}}"#)
            let error = try decode(try await client.nextText())
            #expect(error["type"] as? String == "server.error")
            #expect(error["code"] as? String == "invalid-value")
            #expect(
                error["message"] as? String
                    == "session.configure rejected: maxTakeSeconds=1e+300, allowed 0...86400 finite seconds")

            await client.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func malformedJSONIsReportedAndTheConnectionStaysUsable() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(text: "this is not JSON at all")
            let error = try decode(try await client.nextText())
            #expect(error["type"] as? String == "server.error")
            #expect(error["code"] as? String == "bad-json")
            #expect(error["v"] as? Int == 1)
            #expect(error["seq"] as? Int == 1)

            client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            let started = try await read(from: client, until: "turn.started")
            // The error frame consumed a number from the one sequence space every frame shares.
            #expect((started.matched["seq"] as? Int ?? 0) > 1)

            await client.close()
        }
    }

    /// A well-formed frame naming a command this build does not have. The message is Core's own,
    /// which means it lists the commands that do exist.
    @Test(.timeLimit(.minutes(1)))
    func anUnknownCommandIsReportedWithTheVocabularyThatDoesExist() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(text: #"{"v":1,"type":"turn.teleport"}"#)
            let error = try decode(try await client.nextText())
            #expect(error["code"] as? String == "unknown-command")
            let message = error["message"] as? String ?? ""
            #expect(message.contains("turn.teleport"))
            #expect(message.contains("turn.start"))

            await client.close()
        }
    }

    /// The wire proving the in-process-only rule: `pushAudio` is not in the command vocabulary, so a
    /// frame shaped like one is not a command at all. Audio has its own project.
    @Test(.timeLimit(.minutes(1)))
    func aPushAudioShapedFrameIsNotACommand() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(text: #"{"v":1,"type":"audio.push","samples":[0.1,0.2]}"#)
            let error = try decode(try await client.nextText())
            #expect(error["code"] as? String == "unknown-command")

            await client.close()
        }
    }

    /// A command this build *does* know, missing a field it needs. The name was fine; the shape was
    /// not — which is `bad-json`, not `unknown-command`.
    @Test(.timeLimit(.minutes(1)))
    func aKnownCommandWithTheWrongShapeIsBadJSONRatherThanUnknown() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(text: #"{"v":1,"type":"turn.start"}"#)
            let error = try decode(try await client.nextText())
            #expect(error["code"] as? String == "bad-json")

            await client.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aBinaryFrameIsReportedAndTheConnectionStaysUsable() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(binary: [0x01, 0x02, 0x03])
            let error = try decode(try await client.nextText())
            #expect(error["code"] as? String == "binary-frame")

            client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            _ = try await read(from: client, until: "turn.started")

            await client.close()
        }
    }

    /// Fragmented messages are not reassembled — no command in the vocabulary is big enough to need
    /// it — but the fragments are not silently swallowed either. One error, not one per fragment,
    /// and the connection lives.
    @Test(.timeLimit(.minutes(1)))
    func aFragmentedMessageIsReportedOnceAndTheConnectionStaysUsable() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(opcode: .text, fin: false, text: #"{"v":1,"type":"tur"#)
            client.send(opcode: .continuation, fin: false, text: #"n.st"#)
            client.send(opcode: .continuation, fin: true, text: #"art","origin":"human"}"#)

            let error = try decode(try await client.nextText())
            #expect(error["code"] as? String == "bad-json")
            #expect((error["message"] as? String ?? "").contains("fragmented"))

            // One error for the message, not one per fragment: the next frame is the answer to a
            // whole command, not a second complaint about the same one.
            client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            let started = try await read(from: client, until: "turn.started")
            #expect(!started.all.contains { $0["type"] as? String == "server.error" })

            await client.close()
        }
    }

    /// A well-formed frame carrying an opcode this build has no meaning for. It is closed on
    /// deliberately, with the code the RFC reserves for it — not dropped into an abnormal closure the
    /// consumer has to guess at.
    @Test(.timeLimit(.minutes(1)))
    func aReservedOpcodeIsClosedOnWithAProtocolError() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            let reserved = try #require(WebSocketOpcode(encodedWebSocketOpcode: 0x3))
            client.send(opcode: reserved, text: "nonsense")

            let closure = try await client.closure(within: 10)
            #expect(closure.code == .protocolError)
            #expect(closure.reason.contains("opcode"))

            await client.close()
        }
    }

    /// Pings are answered and never initiated: whether a connection needs a keepalive is the
    /// consumer's call to make.
    @Test(.timeLimit(.minutes(1)))
    func aPingIsAnswered() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.ping("are you there")
            let pong = try await client.next(within: 5, "a pong")
            #expect(pong.opcode == .pong)
            #expect(String(buffer: pong.unmaskedData) == "are you there")

            await client.close()
        }
    }

    // MARK: - Backpressure

    /// The cap, proven against a socket that is genuinely blocked rather than merely behind.
    ///
    /// The client completes its upgrade and then stops reading. The cap is 64 frames of about 16 KiB
    /// each, so filling it means a megabyte the socket would not take — a threshold scheduling
    /// jitter cannot reach, which is the difference between testing backpressure and testing a race.
    ///
    /// Receipt for the traffic this needs: with the client's `SO_RCVBUF` pinned to 4 KiB (which also
    /// switches off Darwin's receive-buffer autotuning) the bytes that can be in flight are the
    /// client's async-channel buffer — ten frames — plus that 4 KiB plus the server's send buffer
    /// (`net.inet.tcp.sendspace`, measured at 128 KiB, and unable to grow against a stalled window).
    /// Call it 300 KiB, or about 19 frames; 64 more fill the queue. 256 partials is four times what
    /// that costs, and the wait is bounded, so a machine whose buffers are bigger than measured
    /// fails this with a timeout rather than hanging.
    ///
    /// Knowing *when* the client has overrun is the whole difficulty: release its reads too early and
    /// it drains, catches up, and is never closed. The fan-out drops a client at the moment its cap
    /// fires, so waiting for that — rather than for a duration somebody guessed — is what makes this
    /// a test of backpressure instead of a coin toss.
    ///
    /// The turn is sequenced on the session's own events because this client, by construction, is not
    /// reading the ones it is sent.
    @Test(.timeLimit(.minutes(1)))
    func aClientThatStopsReadingIsClosedWithTheCapNamed() async throws {
        let session = session(stt: FloodSTT(partials: 256, charactersEach: 16_384))
        let configuration = EngineServer.Configuration(maxQueuedFramesPerClient: 64)
        try await withServer(session, configuration: configuration) { server, port in
            let client = try await TestWebSocketClient.connect(
                port: port,
                holdReads: true,
                receiveBufferBytes: 4_096
            )

            // Zero connected clients has to mean "dropped", not "not registered yet".
            try await awaitRegistration(of: 1, on: server)

            let events = await session.events()
            client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)

            var stopped = false
            var terminal: EngineEvent?
            for await event in events {
                switch event {
                case .turnStarted:
                    await session.pushAudio(loudSamples())
                case .audioLevel where !stopped:
                    stopped = true
                    client.send(text: #"{"v":1,"type":"turn.stop"}"#)
                case .turnCompleted, .turnCancelled, .turnFailed:
                    terminal = event
                default:
                    break
                }
                if terminal != nil { break }
            }
            // The flood only exists if the take was actually transcribed.
            guard case .turnCompleted = try #require(terminal) else {
                Issue.record("the turn had to complete for the flood to be produced, got \(terminal!)")
                return
            }

            try await waitUntil("the fan-out drops the client that stopped reading") {
                await server.connectedClients == 0
            }

            // Now give the backlog somewhere to go, and look for the door.
            client.startReading()
            let closure = try await client.closure(within: 30)

            #expect(closure.code == .policyViolation)
            #expect(closure.reason.contains("slow-consumer"))
            #expect(closure.reason.contains("64"))

            await client.close()
        }
    }

    /// Waits until the server has wired up `count` connections.
    ///
    /// A client's upgrade completes on the socket before the server-side task has registered it with
    /// the fan-out, so "connect returned" is not "this client is receiving". Real consumers connect
    /// and then drive, which closes the window; a test that pushes audio the microsecond a client
    /// appears does not, and would miss the one event it is waiting for.
    private func awaitRegistration(
        of count: Int,
        on server: EngineServer,
        within seconds: Double = 10
    ) async throws {
        try await waitUntil("the server to register \(count) client(s)", within: seconds) {
            await server.connectedClients == count
        }
    }

    /// Polls a condition to a deadline. A test that waits for something that never happens has to
    /// say what it was waiting for.
    private func waitUntil(
        _ what: String,
        within seconds: Double = 20,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure("waited \(seconds)s for \(what) and it never happened")
    }

    // MARK: - Teardown

    @Test(.timeLimit(.minutes(1)))
    func stoppingTheServerClosesEveryClientCleanly() async throws {
        let session = session()
        let server = EngineServer(session: session)
        let port = try await server.start()

        let first = try await TestWebSocketClient.connect(port: port)
        let second = try await TestWebSocketClient.connect(port: port)

        await server.stop()

        for client in [first, second] {
            let closure = try await client.closure(within: 10)
            #expect(closure.code == .normalClosure)
            #expect(closure.reason == "the server was stopped")
            await client.close()
        }

        // Stopping is idempotent, and the port is not being listened on any more.
        await server.stop()
        await #expect(throws: (any Error).self) {
            _ = try await TestWebSocketClient.connect(port: port)
        }

        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func commandsAfterStopDoNotReachSession() async throws {
        let session = session(stt: FloodSTT(partials: 256, charactersEach: 16_384))
        let controlEvents = await session.events()
        let recordedEvents = await session.events()
        let recorded = Task { () -> [EngineEvent] in
            var events: [EngineEvent] = []
            for await event in recordedEvents { events.append(event) }
            return events
        }
        let server = EngineServer(session: session)
        let port = try await server.start()
        let client = try await TestWebSocketClient.connect(
            port: port, holdReads: true, receiveBufferBytes: 4_096)
        try await awaitRegistration(of: 1, on: server)

        client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
        var partialCount = 0
        for await event in controlEvents {
            switch event {
            case .turnStarted(let turn, _) where turn == TurnID(rawValue: 1):
                await session.pushAudio(loudSamples())
            case .audioLevel:
                await session.send(.stopTurn)
            case .sttPartial:
                partialCount += 1
            default:
                break
            }
            if partialCount == 256 { break }
        }

        let afterStop = Task {
            await server.stop()
            client.send(text: #"{"v":1,"type":"turn.start","origin":"api"}"#)
            // Drain and ignore the server close frame. The socket reader stays alive while the
            // server's wedged writer is the only half still waiting on this client.
            client.startReading()
            _ = try? await client.closure(within: 10)
            await client.close()
        }
        await afterStop.value
        await session.shutdown()

        let events = await recorded.value
        #expect(
            !events.contains {
                if case .turnStarted(let turn, _) = $0 { return turn == TurnID(rawValue: 2) }
                return false
            })
    }

    /// The session ending is the other way a connection ends — and the server is a view, not an
    /// owner: it closes its clients and stops accepting without ever touching the session.
    @Test(.timeLimit(.minutes(1)))
    func theSessionEndingClosesEveryClientAndStopsAccepting() async throws {
        let session = session()
        let server = EngineServer(session: session)
        let port = try await server.start()
        let client = try await TestWebSocketClient.connect(port: port)

        await session.shutdown()

        let closure = try await client.closure(within: 10)
        #expect(closure.code == .normalClosure)
        #expect(closure.reason == "the engine session ended")

        // The listening socket goes down before the close frames go out, so by the time a client has
        // been told, nobody else can arrive.
        await #expect(throws: (any Error).self) {
            _ = try await TestWebSocketClient.connect(port: port)
        }

        await client.close()
        await server.stop()
    }

    /// A client that walks off mid-turn is one connection's problem and nobody else's: the pump is
    /// shared, and a write that failed on one socket must not reach it.
    @Test(.timeLimit(.minutes(1)))
    func aClientThatDisconnectsMidTurnLeavesTheRestRunning() async throws {
        let session = session()
        try await withServer(session) { _, port in
            let leaving = try await TestWebSocketClient.connect(port: port)
            let staying = try await TestWebSocketClient.connect(port: port)

            staying.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            _ = try await read(from: staying, until: "turn.started")
            await leaving.close()

            await session.pushAudio(loudSamples())
            _ = try await read(from: staying, until: "audio.level")
            staying.send(text: #"{"v":1,"type":"turn.stop"}"#)

            let completed = try await read(from: staying, until: "turn.completed")
            let transcript = try #require(completed.matched["transcript"] as? [String: Any])
            #expect(transcript["text"] as? String == "hello world")

            await staying.close()
        }
    }

    /// A client that connects mid-turn sees the rest of it and nothing before it — `events()` does
    /// not replay, and the sequence number it arrives on is how it can tell what it missed.
    @Test(.timeLimit(.minutes(1)))
    func aLateClientSeesNoReplayAndASequenceThatSaysSo() async throws {
        let session = session()
        try await withServer(session) { server, port in
            let early = try await TestWebSocketClient.connect(port: port)
            try await awaitRegistration(of: 1, on: server)
            early.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            _ = try await read(from: early, until: "turn.started")

            let late = try await TestWebSocketClient.connect(port: port)
            try await awaitRegistration(of: 2, on: server)
            await session.pushAudio(loudSamples())

            let level = try await read(from: late, until: "audio.level")
            #expect(
                (level.matched["seq"] as? Int ?? 0) > 1,
                "a late client's first frame carries the count of what it missed"
            )
            #expect(
                !level.all.contains { $0["type"] as? String == "turn.started" },
                "and none of what it missed"
            )

            await early.close()
            await late.close()
        }
    }

    // MARK: - Protocol edges

    /// Control frames threaded through a fragmented message. RFC 6455 lets a ping land between any
    /// two fragments, so the reader has to answer it without losing its place in the sequence it is
    /// refusing — and it still owes exactly one complaint about that message, not one per piece.
    @Test(.timeLimit(.minutes(1)))
    func pingsInsideAFragmentedMessageAreAnsweredAndTheComplaintStaysSingular() async throws {
        try await withServer(session()) { _, port in
            let client = try await TestWebSocketClient.connect(port: port)

            client.send(opcode: .text, fin: false, text: #"{"v":1,"type":"tur"#)
            client.ping("mid-fragment")
            client.send(opcode: .continuation, fin: false, text: #"n.st"#)
            client.ping("still here")
            client.send(opcode: .continuation, fin: true, text: #"art","origin":"human"}"#)

            var pongs: [String] = []
            var errors: [[String: Any]] = []
            while pongs.count < 2 || errors.isEmpty {
                let frame = try await client.next(within: 10, "a pong or an error")
                switch frame.opcode {
                case .pong: pongs.append(String(buffer: frame.unmaskedData))
                case .text: errors.append(try decode(String(buffer: frame.unmaskedData)))
                default: Issue.record("unexpected \(frame.opcode) frame")
                }
            }
            #expect(pongs == ["mid-fragment", "still here"], "answered in order, and not swallowed")
            #expect(errors.first?["code"] as? String == "bad-json")

            // The fragments were refused whole rather than half-executed: this is turn *one*.
            client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            let started = try await read(from: client, until: "turn.started")
            #expect(started.matched["turn"] as? Int == 1)
            #expect(
                !started.all.contains { $0["type"] as? String == "server.error" },
                "one complaint for the fragmented message, not one per fragment"
            )

            await client.close()
        }
    }

    /// A client that sends a command and says goodbye right behind it. Both frames leave through the
    /// one writer, so the command is on the wire ahead of the close — and the engine is not the
    /// connection's to cancel, so the turn it asked for starts and outlives the socket that asked.
    @Test(.timeLimit(.minutes(1)))
    func aCommandIsCarriedOutEvenWhenItsSenderSaysGoodbyeRightBehindIt() async throws {
        let session = session()
        try await withServer(session) { server, port in
            let events = await session.events()
            let client = try await TestWebSocketClient.connect(port: port)
            try await awaitRegistration(of: 1, on: server)

            client.send(text: #"{"v":1,"type":"turn.start","origin":"api"}"#)
            client.send(opcode: .connectionClose, text: "")

            var started: EngineEvent?
            for await event in events {
                if case .turnStarted = event {
                    started = event
                    break
                }
            }
            #expect(started == .turnStarted(turn: 1, origin: .api))

            try await waitUntil("the departed client to leave the fan-out") {
                await server.connectedClients == 0
            }
            await session.send(.cancelTurn(reason: .user))
            await client.close()
        }
    }

    /// Clients arriving and leaving while a turn is in flight.
    ///
    /// The fan-out is iterated for every frame and mutated by every arrival and departure, so this
    /// is the shape that finds an iteration invalidated mid-broadcast. The turn belongs to the
    /// session rather than to any connection, so it has to finish regardless of who is still there.
    @Test(.timeLimit(.minutes(1)))
    func clientsChurningThroughALiveTurnDisturbNeitherTheTurnNorTheSurvivor() async throws {
        let session = session()
        try await withServer(session) { server, port in
            let staying = try await TestWebSocketClient.connect(port: port)
            try await awaitRegistration(of: 1, on: server)

            staying.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
            _ = try await read(from: staying, until: "turn.started")

            for _ in 0..<10 {
                let passer = try await TestWebSocketClient.connect(port: port)
                await session.pushAudio(loudSamples(seconds: 0.05))
                await passer.close()
            }

            await session.pushAudio(loudSamples())
            _ = try await read(from: staying, until: "audio.level")
            staying.send(text: #"{"v":1,"type":"turn.stop"}"#)

            let completed = try await read(from: staying, until: "turn.completed")
            let transcript = try #require(completed.matched["transcript"] as? [String: Any])
            #expect(transcript["text"] as? String == "hello world")

            try await waitUntil("the fan-out to settle back to the one client that stayed") {
                await server.connectedClients == 1
            }
            await staying.close()
        }
    }

    /// `stop()` landing while the pump is mid-fan-out. The frames it was in the middle of must not
    /// become a crash or a truncated close: the client is told why it is going, in a close frame
    /// that arrives after whatever was already queued for it.
    @Test(.timeLimit(.minutes(1)))
    func stoppingWhileTheFanOutIsBusyStillClosesEveryClientWithAReason() async throws {
        let session = session(stt: FloodSTT(partials: 200, charactersEach: 512))
        let server = EngineServer(session: session)
        let port = try await server.start()
        let client = try await TestWebSocketClient.connect(port: port)
        try await awaitRegistration(of: 1, on: server)

        client.send(text: #"{"v":1,"type":"turn.start","origin":"human"}"#)
        _ = try await read(from: client, until: "turn.started")
        await session.pushAudio(loudSamples())
        _ = try await read(from: client, until: "audio.level")
        client.send(text: #"{"v":1,"type":"turn.stop"}"#)

        // The first partial means the flood is under way and the pump is inside its broadcast.
        _ = try await read(from: client, until: "stt.partial")
        await server.stop()

        let closure = try await client.closure(within: 20)
        #expect(closure.code == .normalClosure)
        #expect(closure.reason == "the server was stopped")

        await client.close()
        await session.shutdown()
    }
}

/// An STT engine that answers with a flood: `partials` preview results of `charactersEach`
/// characters before its final one.
///
/// It exists for one test — overrunning a client that has stopped reading needs more bytes than a
/// socket can hold, and nothing else in the engine's vocabulary produces them on demand.
private struct FloodSTT: STTEngine {
    let id = ModuleID(rawValue: "flood-stt")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)

    let partials: Int
    let charactersEach: Int

    func isAvailable() async -> Bool { true }

    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { continuation in
            let filler = String(repeating: "x", count: charactersEach)
            for _ in 0..<partials {
                continuation.yield(STTResult(text: filler, state: .preview))
            }
            continuation.yield(STTResult(text: "done", state: .final))
            continuation.finish()
        }
    }
}
