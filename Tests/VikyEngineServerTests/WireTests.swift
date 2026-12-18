import Foundation
import NIOCore
import NIOHTTP1
import NIOWebSocket
import Testing

@testable import VikyEngineServer

/// The parts of the facade that have nothing to do with a socket: the shape of the frame the wire
/// grows for transport errors, the bearer gate, and the per-client queue whose cap is the promise
/// that a stalled consumer cannot make the engine hold its history in memory.
///
/// These are here rather than folded into the socket suite because each one has an edge that a real
/// connection can only reach by accident — exactly at the cap, a reason too long for a control
/// frame, an `Authorization` header with the wrong number of words.
@Suite struct WireTests {

    // MARK: - server.error

    /// A golden, for the same reason `EnvelopeTests` keeps one: a round trip agrees with itself, and
    /// this frame has no decoder in this build to disagree with. A renamed key would otherwise reach
    /// a consumer before it reached a test.
    @Test func theServerErrorFrameHasAPinnedWireShape() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let frame = ServerErrorFrame(seq: 7, at: 1234.5, code: .unknownCommand, message: "no such thing")
        let json = String(decoding: try encoder.encode(frame), as: UTF8.self)

        #expect(
            json
                == #"{"at":1234.5,"code":"unknown-command","message":"no such thing","seq":7,"type":"server.error","v":1}"#
        )
    }

    @Test func everyErrorCodeIsSpelledTheWayTheDecisionRecordSpellsIt() {
        #expect(ServerErrorFrame.Code.badJSON.rawValue == "bad-json")
        #expect(ServerErrorFrame.Code.unknownCommand.rawValue == "unknown-command")
        #expect(ServerErrorFrame.Code.binaryFrame.rawValue == "binary-frame")
        #expect(ServerErrorFrame.Code.invalidValue.rawValue == "invalid-value")
        #expect(ServerErrorFrame.type == "server.error")
    }

    // MARK: - The bearer gate

    @Test(
        arguments: [
            ("Bearer s3cret", true),
            ("bearer s3cret", true),  // RFC 7235 makes the scheme case-insensitive
            ("BEARER s3cret", true),
            ("Bearer wrong", false),
            ("Bearer", false),
            ("s3cret", false),
            ("Basic s3cret", false),
            ("Bearer s3cret extra", false),  // maxSplits 1: the token is everything after the scheme
            ("", false),
        ]
    )
    func theBearerGateAcceptsOnlyTheConfiguredToken(header: String, expected: Bool) {
        var headers = HTTPHeaders()
        headers.add(name: "Authorization", value: header)
        #expect(UpgradeAuthorization.isAuthorized(headers, token: "s3cret") == expected)
    }

    @Test func aMissingHeaderIsRefusedAndAnUnconfiguredTokenWavesEverythingThrough() {
        #expect(!UpgradeAuthorization.isAuthorized(HTTPHeaders(), token: "s3cret"))
        #expect(UpgradeAuthorization.isAuthorized(HTTPHeaders(), token: nil))
    }

    /// The comparison is constant-time, so it is worth proving it still gets the answer right at the
    /// lengths where an early return would have been the tempting shortcut.
    @Test func theConstantTimeComparisonIsStillACorrectComparison() {
        #expect(UpgradeAuthorization.constantTimeEquals("", ""))
        #expect(UpgradeAuthorization.constantTimeEquals("abc", "abc"))
        #expect(!UpgradeAuthorization.constantTimeEquals("abc", "abd"))
        #expect(!UpgradeAuthorization.constantTimeEquals("abc", "abcd"))
        #expect(!UpgradeAuthorization.constantTimeEquals("abcd", "abc"))
        #expect(!UpgradeAuthorization.constantTimeEquals("", "a"))
    }

    // MARK: - The origin gate

    /// Loopback is not a boundary against a web page — a WebSocket handshake skips the same-origin
    /// policy entirely — so a remote origin is refused whether or not a token is configured, and the
    /// local ones every legitimate consumer sends are not.
    @Test(
        arguments: [
            ("https://evil.example", false),
            ("http://evil.example:8080", false),
            ("https://sub.evil.example", false),
            ("http://127.0.0.1.evil.example", false),
            ("file:///Users/someone/app/index.html", true),
            ("null", false),
            ("http://localhost:3000", true),
            ("http://127.0.0.1:5173", true),
            ("http://[::1]:5173", true),
            ("HTTP://LOCALHOST:3000", true),
        ]
    )
    func onlyLocalOriginsMayUpgrade(origin: String, expected: Bool) {
        var headers = HTTPHeaders()
        headers.add(name: "Origin", value: origin)
        #expect(UpgradeAuthorization.isOriginAllowed(headers, tokenConfigured: false) == expected)
    }

    /// No `Origin` at all is a native client: the header is something a browser attaches, and
    /// refusing its absence would refuse every consumer that is not a web page.
    @Test func anAbsentOriginIsANativeClientAndIsAllowed() {
        #expect(UpgradeAuthorization.isOriginAllowed(HTTPHeaders(), tokenConfigured: false))
    }

    /// Origin is checked before the token, so a hostile page cannot use the 401 to learn whether a
    /// token is configured at all.
    @Test func theOriginIsRefusedBeforeTheTokenIsEvenLookedAt() {
        var headers = HTTPHeaders()
        headers.add(name: "Origin", value: "https://evil.example")
        headers.add(name: "Authorization", value: "Bearer s3cret")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: headers)

        #expect(UpgradeAuthorization.refusal(for: head, token: "s3cret") == .forbiddenOrigin)
    }

    // MARK: - The per-client queue

    private func mailbox(capacity: Int) -> ClientMailbox {
        ClientMailbox(id: ClientID(rawValue: 1), capacity: capacity)
    }

    private var frame: WebSocketFrame {
        WebSocketFrame(fin: true, opcode: .text, data: ByteBuffer(string: #"{"v":1}"#))
    }

    private func frame(_ text: String) -> WebSocketFrame {
        WebSocketFrame(fin: true, opcode: .text, data: ByteBuffer(string: text))
    }

    /// The edge the cap is defined by: a queue holding exactly `capacity` frames is a client that is
    /// merely behind, and the frame after it is the one that closes them.
    @Test func exactlyAtTheCapIsFineAndOnePastItCloses() throws {
        let mailbox = mailbox(capacity: 2)

        #expect(mailbox.enqueue(frame))
        #expect(mailbox.enqueue(frame))
        #expect(mailbox.closure == nil)

        #expect(!mailbox.enqueue(frame))

        let closure = try #require(mailbox.closure)
        #expect(closure.code == .policyViolation)
        #expect(closure.reason.contains("slow-consumer"))
        // The reason names the number, so a consumer that hits it can tell what it hit.
        #expect(closure.reason.contains("2"))
        // And the backlog that overran the queue is not delivered on the way out — holding it is
        // the memory the cap exists to reclaim.
        #expect(closure.discardsBacklog)
    }

    @Test func theCapCountsWhatIsStillOwedRatherThanWhatWasEverSent() {
        let mailbox = mailbox(capacity: 1)

        #expect(mailbox.enqueue(frame))
        mailbox.delivered()
        #expect(mailbox.enqueue(frame))
        mailbox.delivered()
        #expect(mailbox.enqueue(frame))
        #expect(mailbox.closure == nil)
    }

    @Test func closingIsIdempotentAndKeepsTheReasonThatGotThereFirst() {
        let mailbox = mailbox(capacity: 8)

        mailbox.close(code: .normalClosure, reason: "the server was stopped")
        mailbox.close(code: .goingAway, reason: "something else entirely")

        #expect(mailbox.closure?.code == .normalClosure)
        #expect(mailbox.closure?.reason == "the server was stopped")
        #expect(mailbox.closure?.discardsBacklog == false)
        // A closed client is refused, which is what makes the fan-out drop it.
        #expect(!mailbox.enqueue(frame))
    }

    /// A normal close lets what is already queued go out first — the frames were stamped before the
    /// decision to close, and a consumer that is merely being disconnected is still owed them.
    @Test func aClosedMailboxDeliversItsBacklogAndThenEnds() async {
        let mailbox = mailbox(capacity: 8)
        #expect(mailbox.enqueue(frame("one")))
        #expect(mailbox.enqueue(frame("two")))
        mailbox.close(code: .normalClosure, reason: "done")

        var delivered: [String] = []
        for await frame in mailbox.frames { delivered.append(String(buffer: frame.data)) }

        #expect(delivered == ["one", "two"])
    }

    /// RFC 6455 caps a control frame's payload at 125 bytes. A reason long enough to break that would
    /// make the close frame itself invalid — the one frame that has to arrive.
    @Test func aCloseReasonTooLongForAControlFrameIsTrimmedToFit() {
        let closure = ClientMailbox.Closure(
            code: .policyViolation,
            reason: String(repeating: "x", count: 400),
            discardsBacklog: true
        )
        let frame = ClientConnection.closeFrame(closure)

        #expect(frame.opcode == .connectionClose)
        #expect(frame.fin)
        #expect(frame.data.readableBytes == 125)
    }
}
