import Foundation
import NIOCore
import NIOWebSocket
import VikyEngineCore

/// One upgraded socket: commands in, canonically stamped frames out.
///
/// Two tasks, one each way, and only one of them ever touches the socket. The reader turns text
/// frames into commands, answers the ones it cannot with a `server.error`, and hands its pongs to the
/// writer rather than writing them itself — because two producers on one socket have no ordering
/// relation, and a WebSocket's one ordering rule is that nothing may follow the close frame.
///
/// Which half ends first decides how the connection ends. The writer finishing means there is nothing
/// left to say, so the reader — which is only waiting on a socket — is cancelled. The reader finishing
/// means the peer is gone or has said goodbye, so the mailbox is closed and the writer is *awaited*,
/// to say goodbye back.
struct ClientConnection: Sendable {
    let session: any SessionEndpoint
    let broadcaster: FrameBroadcaster

    private enum Half { case writer, reader }

    func run(_ channel: NIOAsyncChannel<WebSocketFrame, WebSocketFrame>) async {
        // Registered before the loops start, so an event emitted between the upgrade completing and
        // the writer's first read is queued rather than missed.
        let mailbox = await broadcaster.register()
        do {
            try await channel.executeThenClose { inbound, outbound in
                await withTaskGroup(of: Half.self) { group in
                    group.addTask {
                        await write(mailbox, to: outbound, on: channel.channel)
                        return .writer
                    }
                    group.addTask {
                        await read(inbound, mailbox: mailbox)
                        return .reader
                    }

                    switch await group.next() {
                    case .writer:
                        group.cancelAll()
                    case .reader:
                        mailbox.close(code: .normalClosure, reason: "the client closed the connection")
                    case nil:
                        break
                    }
                }
            }
        } catch {
            // `executeThenClose` closing a socket that is already gone. Nothing here is actionable,
            // and none of it may reach the pump — which every other client is also being served by.
        }
        await broadcaster.unregister(mailbox.id)
    }

    // MARK: - Out

    private func write(
        _ mailbox: ClientMailbox,
        to outbound: NIOAsyncChannelOutboundWriter<WebSocketFrame>,
        on channel: any Channel
    ) async {
        do {
            for await frame in mailbox.frames {
                // A client dropped for overrunning its queue is not owed the backlog that overran it
                // — it has already demonstrated it cannot take it, and holding on to it is the memory
                // the cap exists to reclaim. Every other close still delivers what it queued.
                if mailbox.closure?.discardsBacklog == true { break }
                try await outbound.write(frame)
                mailbox.delivered()
            }

            // The queue only ends because this client is being closed, and the mailbox recorded why.
            guard let closure = mailbox.closure else { return }

            // The close frame is the one write that has to survive, so it goes to the channel with a
            // promise rather than through the async writer, which hands frames over with no promise
            // at all (`NIOAsyncChannelHandler` writes them on a later event-loop hop). Returning from
            // here makes `executeThenClose` close the channel, and closing fails everything still
            // pending — which is how a client ends up disconnected with no idea why.
            //
            // Ordering holds because both paths reach the channel through the same event loop in the
            // order they were queued, and NIO completes write promises in order: awaiting this one is
            // also the guarantee that every frame ahead of it made it out.
            try await channel.writeAndFlush(Self.closeFrame(closure))
        } catch {
            // The peer went away mid-write. It is already gone; there is nothing to tell it.
        }
    }

    /// Internal rather than private so the 125-byte control-frame budget is pinned by a test: the
    /// close frame is the one frame that has to arrive, and an oversized one arrives as a protocol
    /// error instead.
    static func closeFrame(_ closure: ClientMailbox.Closure) -> WebSocketFrame {
        // RFC 6455 caps a control frame's payload at 125 bytes, two of which are the code. A reason
        // long enough to overrun that would make the frame itself invalid — so it is trimmed on a
        // character boundary rather than allowed to become the problem it is describing.
        var reason = closure.reason
        while reason.utf8.count > 123 { reason.removeLast() }

        var payload = ByteBufferAllocator().buffer(capacity: 2 + reason.utf8.count)
        payload.write(webSocketErrorCode: closure.code)
        payload.writeString(reason)
        return WebSocketFrame(fin: true, opcode: .connectionClose, data: payload)
    }

    // MARK: - In

    private func read(
        _ inbound: NIOAsyncChannelInboundStream<WebSocketFrame>,
        mailbox: ClientMailbox
    ) async {
        // Set after a fragment has been reported, so a message split into a hundred pieces produces
        // one error rather than a hundred.
        var skippingFragments = false

        do {
            readLoop: for try await frame in inbound {
                switch frame.opcode {
                case .text where frame.fin:
                    skippingFragments = false
                    guard !mailbox.isClosing else { break readLoop }
                    await ingest(frame.unmaskedData, from: mailbox.id)

                case .text, .continuation:
                    // Not reassembled, and not silently swallowed either: every command in the
                    // vocabulary is a few dozen bytes, so a fragmented one is a client doing
                    // something no engine command needs, and it is told rather than half-executed.
                    if !skippingFragments {
                        skippingFragments = true
                        await broadcaster.sendError(
                            to: mailbox.id,
                            code: .badJSON,
                            message:
                                "fragmented messages are not reassembled; send each command as one text frame"
                        )
                    }
                    if frame.fin { skippingFragments = false }

                case .binary:
                    await broadcaster.sendError(
                        to: mailbox.id,
                        code: .binaryFrame,
                        message: "binary frames carry nothing in v1; commands are JSON text frames"
                    )

                case .ping:
                    // Answered, never initiated: whether this connection needs a keepalive is the
                    // consumer's call, and a server that pings on its own has made it for them. The
                    // pong goes through the mailbox so that the writer stays the only writer.
                    _ = mailbox.enqueue(WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData))

                case .connectionClose:
                    // The peer said goodbye. Returning closes the mailbox, and the writer sends the
                    // reply — with our own code rather than an echo of theirs, because RFC 6455
                    // forbids some codes on the wire that a peer is free to hand us.
                    return

                case .pong:
                    break

                default:
                    // A reserved opcode. NIO's protocol-error handler owns malformed frames; a
                    // well-formed frame this build has no meaning for is closed on deliberately, with
                    // the code the RFC reserves for exactly that.
                    mailbox.close(
                        code: .protocolError,
                        reason: "unsupported opcode \(frame.opcode); v1 speaks text, ping, pong and close"
                    )
                    return
                }
            }
        } catch {
            // A socket error, or a protocol violation NIO already closed on.
        }
    }

    /// One text frame is one command. The connection stays usable whatever arrives — a client that
    /// sent nonsense is told so and can go on sending sense.
    private func ingest(_ payload: ByteBuffer, from client: ClientID) async {
        do {
            // A decoder per frame: commands arrive at human speed, and one shared instance would be
            // mutable state reachable from every connection at once.
            let frame = try JSONDecoder().decode(CommandFrame.self, from: Data(payload.readableBytesView))
            if case .configure(let policy) = frame.command, let violation = policy.invalidField() {
                await broadcaster.sendError(
                    to: client,
                    code: .invalidValue,
                    // The server rejects before the actor so the socket client gets an immediate response;
                    // EngineSession repeats the check for in-process callers and broadcasts engine.error.
                    message: SessionPolicy.rejectionMessage(for: violation)
                )
                return
            }
            await session.send(frame.command)
        } catch let error as DecodingError {
            let (code, message) = Self.classify(error)
            await broadcaster.sendError(to: client, code: code, message: message)
        } catch {
            await broadcaster.sendError(to: client, code: .badJSON, message: "\(error)")
        }
    }

    /// Tells the two decode failures apart structurally rather than by matching Core's message text:
    /// `CommandFrame` rejects an unrecognized `type` with `dataCorrupted` *at the `type` key*, and
    /// nothing else in that decode does. A known command missing a field therefore lands in
    /// `bad-json`, which is what it is — the frame's shape is wrong, not its name.
    private static func classify(_ error: DecodingError) -> (ServerErrorFrame.Code, String) {
        switch error {
        case .dataCorrupted(let context) where context.codingPath.last?.stringValue == "type":
            // Core's own message lists every command type this build knows, so it goes out verbatim.
            return (.unknownCommand, context.debugDescription)
        case .dataCorrupted(let context),
            .keyNotFound(_, let context),
            .typeMismatch(_, let context),
            .valueNotFound(_, let context):
            return (.badJSON, describe(context))
        @unknown default:
            return (.badJSON, "\(error)")
        }
    }

    private static func describe(_ context: DecodingError.Context) -> String {
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        return path.isEmpty ? context.debugDescription : "\(context.debugDescription) (at \"\(path)\")"
    }
}
