import Foundation
import NIOCore
import NIOHTTP1
import NIOWebSocket
import Testing
import VikyEngineCore

@testable import VikyEngineServer

/// The gates and the fan-out, attacked rather than demonstrated.
///
/// `WireTests` proves each of these does what it is for. This proves they cannot be talked out of
/// it: origins spelled to look local without being local, `Authorization` headers shaped in every
/// way a real HTTP stack might hand one over, and a fan-out asked to keep serving everyone while one
/// client is being dropped out from under it.
@Suite struct WireHostileTests {

    // MARK: - The origin gate

    /// Spellings designed to read as loopback to a careless parser.
    ///
    /// The suffix attacks are the ones that matter: `localhost.evil.example` and
    /// `127.0.0.1.evil.example` are hosts an attacker can actually own, and a `hasPrefix` or a
    /// `contains` in place of the exact host comparison would hand them the socket.
    @Test(
        arguments: [
            ("http://localhost.evil.example", false),
            ("http://127.0.0.1.evil.example:8080", false),
            ("http://evil.example/localhost", false),
            ("http://xlocalhost", false),
            ("http://localhost-evil.example", false),
            ("http://null", false),
            ("http://[::1].evil.example", false),
            ("http://[::1]x", false),
            ("http://localhost:3000@evil.example", false),
            ("http://[::1]@evil.example", false),
            ("nulll", false),
            ("nul", false),
            ("", false),
            ("localhost", false),
            ("//localhost", false),
            ("http://", false),
            ("NULL", false),
            ("Null", false),
            ("http://[::1]", true),
            ("FILE:///Users/someone/index.html", true),
        ] as [(String, Bool)]
    )
    func anOriginThatMerelyLooksLocalIsRefused(origin: String, expected: Bool) {
        #expect(UpgradeAuthorization.isLocalOrigin(origin, tokenConfigured: false) == expected)
    }

    /// `file://` is allowed by prefix rather than by host, so a `file:` URL with an authority in it
    /// is allowed too. That is deliberate and not a hole: a local page's origin serialises as `null`
    /// or as bare `file://`, so nothing a browser produces reaches this branch with a host attached.
    /// A sandboxed iframe is browser-reachable and serialises as `Origin: null`, which is why that
    /// origin now requires a configured bearer token.
    @Test func aFileURLIsAllowedByItsSchemeRatherThanItsHost() {
        #expect(UpgradeAuthorization.isLocalOrigin("file://evil.example/page.html", tokenConfigured: false))
    }

    @Test func nullOriginRefusedWithoutToken() {
        #expect(!UpgradeAuthorization.isLocalOrigin("null", tokenConfigured: false))
    }

    @Test func nullOriginAllowedWithToken() {
        #expect(UpgradeAuthorization.isLocalOrigin("null", tokenConfigured: true))
    }

    @Test func fileOriginStillAllowed() {
        #expect(UpgradeAuthorization.isLocalOrigin("file:///Users/someone/index.html", tokenConfigured: false))
    }

    /// Loopback spellings the gate does not recognise. None of them is a security hole — refusing is
    /// the safe direction — but each one is a consumer that would be turned away, so the list is
    /// pinned rather than discovered in a bug report.
    @Test func loopbackSpellingsOutsideTheAllowListAreRefused() {
        #expect(
            !UpgradeAuthorization.isLocalOrigin("http://[0:0:0:0:0:0:0:1]", tokenConfigured: false),
            "long-form IPv6 loopback")
        #expect(
            !UpgradeAuthorization.isLocalOrigin("http://[::ffff:127.0.0.1]", tokenConfigured: false),
            "IPv4-mapped loopback")
        #expect(
            !UpgradeAuthorization.isLocalOrigin("http://127.0.0.2", tokenConfigured: false), "the rest of 127.0.0.0/8")
        #expect(!UpgradeAuthorization.isLocalOrigin("http://127.1", tokenConfigured: false), "the shorthand form")
        #expect(
            !UpgradeAuthorization.isLocalOrigin("chrome-extension://abcdefghijklmnop", tokenConfigured: false),
            "a browser extension")
    }

    // MARK: - The bearer gate

    /// Header *names* are case-insensitive in HTTP, and an HTTP/2 client lowercases all of them. A
    /// gate that looked the name up case-sensitively would refuse every one of those clients.
    @Test(arguments: ["Authorization", "authorization", "AUTHORIZATION", "AuThOrIzAtIoN"])
    func theHeaderNameIsMatchedCaseInsensitively(name: String) {
        var headers = HTTPHeaders()
        headers.add(name: name, value: "Bearer s3cret")
        #expect(UpgradeAuthorization.isAuthorized(headers, token: "s3cret"))
    }

    /// Header *values* are not normalised beyond the split, and the token is everything after the
    /// first space. These pin exactly where that line falls, because it is not where a reader would
    /// guess: leading whitespace is skipped (the split omits empty pieces) while a *second* space
    /// between the scheme and the credentials is not (the split stops after one, so the extra space
    /// stays on the token).
    ///
    /// RFC 7235 permits `1*SP` there, so `Bearer<space><space>token` is a legal header this gate
    /// refuses. It is left refused: no client sends it, refusing is the safe direction, and the
    /// alternative is trimming a token whose exact bytes are the whole point of comparing it.
    @Test(
        arguments: [
            ("Bearer s3cret", true),
            (" Bearer s3cret", true),  // leading whitespace: the split skips it, and OWS is legal
            ("Bearer  s3cret", false),  // a second space stays on the token
            ("Bearer s3cret ", false),  // trailing whitespace is not trimmed
            ("Bearer\ts3cret", false),  // a tab is not a space
            ("Bearer\ns3cret", false),
            ("Bearer ", false),
            ("Bearer s3cretx", false),
            ("Bearers3cret", false),
        ] as [(String, Bool)]
    )
    func theTokenIsEverythingAfterTheSchemeAndOneSpace(header: String, expected: Bool) {
        var headers = HTTPHeaders()
        headers.add(name: "Authorization", value: header)
        #expect(UpgradeAuthorization.isAuthorized(headers, token: "s3cret") == expected)
    }

    /// Two `Authorization` headers on one request. The first wins, which is the only answer that
    /// does not let a second header override a first — and a client sending two is malformed anyway.
    @Test func onlyTheFirstAuthorizationHeaderIsConsulted() {
        var good = HTTPHeaders()
        good.add(name: "Authorization", value: "Bearer s3cret")
        good.add(name: "Authorization", value: "Bearer wrong")
        #expect(UpgradeAuthorization.isAuthorized(good, token: "s3cret"))

        var bad = HTTPHeaders()
        bad.add(name: "Authorization", value: "Bearer wrong")
        bad.add(name: "Authorization", value: "Bearer s3cret")
        #expect(!UpgradeAuthorization.isAuthorized(bad, token: "s3cret"))
    }

    /// An empty configured token is still a token: it is compared, and only an empty one matches.
    /// The `nil` case is the one that waves everything through, and the two must not be conflated.
    @Test func anEmptyConfiguredTokenIsComparedRatherThanIgnored() {
        var headers = HTTPHeaders()
        headers.add(name: "Authorization", value: "Bearer ")
        #expect(!UpgradeAuthorization.isAuthorized(HTTPHeaders(), token: ""))
        #expect(!UpgradeAuthorization.isAuthorized(headers, token: ""), "`Bearer ` is one word, not two")
    }

    // MARK: - The fan-out

    /// One client exactly at its cap, one keeping up. The frame that overruns the first must reach
    /// the second, and dropping the first must not disturb the fan-out mid-iteration.
    @Test func aClientDroppedAtItsCapDoesNotTakeTheOthersWithIt() async {
        let broadcaster = FrameBroadcaster(capacityPerClient: 2)
        let slow = await broadcaster.register()
        let fast = await broadcaster.register()

        // Two frames each. `fast` accepts both off its queue; `slow` never does.
        await broadcaster.broadcast(.sessionState(.capturing))
        await broadcaster.broadcast(.audioLevel(rms: 0.1, peak: 0.2, source: .capture))
        fast.delivered()
        fast.delivered()

        #expect(await broadcaster.clientCount == 2, "exactly at the cap is a client that is merely behind")
        #expect(slow.closure == nil)

        // The frame after the cap closes `slow` — and is still owed to `fast`.
        await broadcaster.broadcast(.turnStarted(turn: 1, origin: .human))

        #expect(await broadcaster.clientCount == 1)
        #expect(slow.closure?.code == .policyViolation)
        #expect(slow.closure?.discardsBacklog == true)
        #expect(fast.closure == nil)

        // The survivor is still being addressed after the drop.
        await broadcaster.broadcast(.sessionState(.idle))
        await broadcaster.closeAll(reason: "done")

        var delivered: [String] = []
        for await frame in fast.frames { delivered.append(String(buffer: frame.data)) }
        #expect(delivered.count == 4, "two before the drop, one during it, one after")
    }

    /// An error addressed to a client that is no longer there. It must not be delivered to anyone
    /// else, and it must not throw the fan-out off — the id came from a connection that has since
    /// gone away, which is the ordinary way this happens.
    @Test func anErrorAddressedToADepartedClientReachesNobody() async {
        let broadcaster = FrameBroadcaster(capacityPerClient: 8)
        let present = await broadcaster.register()
        let departed = await broadcaster.register()
        await broadcaster.unregister(departed.id)

        await broadcaster.sendError(to: departed.id, code: .badJSON, message: "gone")
        await broadcaster.broadcast(.sessionState(.idle))
        await broadcaster.closeAll(reason: "done")

        var texts: [String] = []
        for await frame in present.frames {
            texts.append(String(buffer: frame.data))
        }
        #expect(texts.count == 1, "only the broadcast, never somebody else's error")
        #expect(texts.first?.contains(#""type":"session.state""#) == true)
    }

    /// The one event that cannot be encoded. `EngineEvent.unknown` exists only as a decoding
    /// outcome, so a session never emits one — but the fan-out is the last thing standing between an
    /// impossible value and every connected client, and skipping it has to be what happens rather
    /// than the transport going down for everyone.
    @Test func anEventThatRefusesToEncodeIsSkippedRatherThanFatal() async {
        let broadcaster = FrameBroadcaster(capacityPerClient: 8)
        let client = await broadcaster.register()

        await broadcaster.broadcast(.unknown(type: "x-cannot-encode"))
        await broadcaster.broadcast(.sessionState(.idle))
        await broadcaster.closeAll(reason: "done")

        var texts: [String] = []
        for await frame in client.frames { texts.append(String(buffer: frame.data)) }

        #expect(texts.count == 1, "the unencodable frame is dropped, the next one is not")
        // The sequence space still counted it: `seq` numbers what the server produced, and a gap is
        // how a consumer can tell something was not sent to it.
        #expect(texts.first?.contains(#""seq":2"#) == true)
    }

    /// A client whose handshake finished while the server was closing. It gets a mailbox that is
    /// already closed rather than one nobody will ever write to — the window is real, because an
    /// upgrade completes on the socket before the connection has registered here.
    @Test func aClientArrivingAfterTheServerClosedGetsAnAlreadyClosedMailbox() async {
        let broadcaster = FrameBroadcaster(capacityPerClient: 8)
        await broadcaster.closeAll(reason: "the server was stopped")

        let late = await broadcaster.register()
        #expect(late.closure?.code == .normalClosure)
        #expect(late.closure?.reason == "the server was stopped")
        #expect(await broadcaster.clientCount == 0, "and is never addressed by the fan-out")

        // Its stream is finished, so its writer sends the close frame and returns rather than
        // waiting on a queue nothing will ever arrive in.
        var delivered = 0
        for await _ in late.frames { delivered += 1 }
        #expect(delivered == 0)
    }
}
