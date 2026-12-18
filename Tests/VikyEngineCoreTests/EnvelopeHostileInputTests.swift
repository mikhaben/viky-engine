import Foundation
import Testing

@testable import VikyEngineCore

/// `EnvelopeTests` pins the happy path: well-formed fixtures round-tripping, forward tolerance for
/// types this build has never heard of. This suite asks the opposite question — what happens when
/// the bytes on the wire are wrong — because a socket consumer will eventually send this envelope
/// something its own encoder never would, and "throws a catchable error" is the only acceptable
/// answer to garbage input. Every case here either pins a throw that must keep happening, or pins a
/// tolerant decode that must keep succeeding; none of it duplicates `EnvelopeTests`.
@Suite struct EnvelopeHostileInputTests {

    // MARK: - Truncated / invalid JSON

    /// Not a well-formed JSON object at all: empty, `null`, a bare array or number, or a document
    /// cut off mid-object or mid-string. Both frame types must turn every one of these into a
    /// catchable `DecodingError` rather than crashing — once this envelope reaches a socket, a
    /// decoder that traps on truncated input is a denial-of-service surface, not a decode failure.
    static let notAWellFormedFrame: [String] = [
        "",
        "null",
        "[]",
        "1",
        #"{"v":1,"type":"session.st"#,
        #"{"v":1,"type":"session.state","seq":1,"at":0,"state":"id"#,
        "{",
        "not json at all",
    ]

    @Test(arguments: notAWellFormedFrame)
    func malformedJSONThrowsForEventFrame(_ json: String) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test(arguments: notAWellFormedFrame)
    func malformedJSONThrowsForCommandFrame(_ json: String) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CommandFrame.self, from: Data(json.utf8))
        }
    }

    // MARK: - Envelope field type attacks

    /// One malformed envelope field per case: `v`, `seq`, `at`, or `type` given a value of the wrong
    /// JSON type, or dropped entirely. All four are load-bearing on every frame, so a `seq` that
    /// silently coerced from a string, or a negative number landing in the unsigned counter, would
    /// make the field's type an unenforced suggestion rather than a guarantee downstream code can
    /// rely on. `seq` beyond `UInt64.max` and `seq` as a float are here for the same reason — the
    /// counter is meant to be a bare non-negative integer, full stop.
    static let malformedEnvelopeField: [(name: String, json: String)] = [
        ("v as string", #"{"v":"1","type":"session.state","seq":1,"at":0,"state":"idle"}"#),
        ("v as bool", #"{"v":true,"type":"session.state","seq":1,"at":0,"state":"idle"}"#),
        ("v as null", #"{"v":null,"type":"session.state","seq":1,"at":0,"state":"idle"}"#),
        ("v absent", #"{"type":"session.state","seq":1,"at":0,"state":"idle"}"#),
        ("seq as string", #"{"v":1,"type":"session.state","seq":"1","at":0,"state":"idle"}"#),
        ("seq as float", #"{"v":1,"type":"session.state","seq":1.5,"at":0,"state":"idle"}"#),
        ("seq negative", #"{"v":1,"type":"session.state","seq":-1,"at":0,"state":"idle"}"#),
        (
            "seq beyond UInt64.max",
            #"{"v":1,"type":"session.state","seq":18446744073709551616,"at":0,"state":"idle"}"#
        ),
        ("at as string", #"{"v":1,"type":"session.state","seq":1,"at":"soon","state":"idle"}"#),
        ("at as bool", #"{"v":1,"type":"session.state","seq":1,"at":true,"state":"idle"}"#),
        ("type as number", #"{"v":1,"type":123,"seq":1,"at":0}"#),
        ("type as null", #"{"v":1,"type":null,"seq":1,"at":0}"#),
        ("type absent", #"{"v":1,"seq":1,"at":0}"#),
    ]

    @Test(arguments: malformedEnvelopeField)
    func malformedEnvelopeFieldThrows(_ fixture: (name: String, json: String)) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(fixture.json.utf8))
        }
    }

    /// `CommandFrame` reads `v` and `type` the same way `EventFrame` does; `type absent` is the one
    /// worth its own case, since ``CommandFrame`` throws its *own* "unrecognized type" error only
    /// once `type` is present as a string — a missing key must still fail before it gets there.
    @Test func typeAbsentThrowsForCommandFrame() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CommandFrame.self, from: Data(#"{"v":1,"seq":1,"at":0}"#.utf8))
        }
    }

    // MARK: - Payload field type attacks

    /// Wrong-typed and out-of-vocabulary payload fields, one representative per failure family
    /// rather than one per field — every field here decodes through the same handful of Codable
    /// primitives (`RawRepresentable` over `UInt64`, a `String`-backed enum, `Float`, a nested
    /// keyed type), so a bug in one instance of a family would show up in all of them.
    ///
    /// `rms` as `1e39` is the interesting one: it does not decode to `Float.infinity` the way an
    /// unwary reader might expect from a value that overflows `Float`. `JSONDecoder` rejects the
    /// literal before `EventFrame`'s own decoding logic ever runs, at the raw-number-parsing layer —
    /// the thrown error's `codingPath` is empty and its text ("The given data was not valid JSON")
    /// never names `rms`, because the failure happens before the keyed container attributes it to a
    /// field. That is `Foundation`'s behavior, not this file's, but a consumer building error
    /// messages from a decode failure needs to know a magnitude problem surfaces this way — nothing
    /// here points at which field misbehaved.
    @Test func turnAsStringThrows() {
        let json = #"{"v":1,"type":"turn.started","seq":1,"at":0,"turn":"abc","origin":"human"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func turnAsFloatThrows() {
        let json = #"{"v":1,"type":"turn.started","seq":1,"at":0,"turn":1.5,"origin":"human"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func unknownOriginValueThrowsForEvent() {
        let json = #"{"v":1,"type":"turn.started","seq":1,"at":0,"turn":1,"origin":"alien"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func unknownOriginValueThrowsForCommand() {
        let json = #"{"v":1,"type":"turn.start","origin":"alien"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CommandFrame.self, from: Data(json.utf8))
        }
    }

    @Test func unknownSTTResultStateValueThrows() {
        let json = #"{"v":1,"type":"stt.partial","seq":1,"at":0,"turn":1,"text":"hi","state":"weird"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func rmsBeyondFloatRangeThrowsRatherThanDecodingToInfinity() {
        let json = #"{"v":1,"type":"audio.level","seq":1,"at":0,"rms":1e39,"peak":0.1}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func textAsNumberThrows() {
        let json = #"{"v":1,"type":"stt.partial","seq":1,"at":0,"turn":1,"text":42,"state":"preview"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func transcriptAsScalarThrows() {
        let json = #"""
            {"v":1,"type":"turn.completed","seq":1,"at":0,"turn":1,"transcript":"nope","timing":{}}
            """#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func failureAsScalarThrows() {
        let json = #"{"v":1,"type":"turn.failed","seq":1,"at":0,"turn":1,"failure":42,"timing":{}}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func timingAsScalarThrows() {
        let json = #"""
            {"v":1,"type":"turn.completed","seq":1,"at":0,"turn":1,
             "transcript":{"text":"h","state":"final"},"timing":42}
            """#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    // MARK: - Numeric extremes on `at`

    /// `at` beyond `Double`'s representable range must throw rather than land on `.infinity` — and
    /// it does, for the same reason `rms` does above: the literal is rejected while `JSONDecoder`
    /// scans the raw number, before `EventFrame` sees it. There is no path from `1e400` to a decoded
    /// `EventFrame` at all, which rules out the failure mode this test set out looking for: a frame
    /// that decodes successfully and then throws on re-encode because its `at` came back infinite.
    @Test func atBeyondDoubleMaxThrows() {
        let json = #"{"v":1,"type":"session.state","seq":1,"at":1e400,"state":"idle"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    @Test func atBelowNegativeDoubleMaxThrows() {
        let json = #"{"v":1,"type":"session.state","seq":1,"at":-1e400,"state":"idle"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        }
    }

    /// The largest finite `Double`, one ULP inside the boundary that throws above, decodes and
    /// re-encodes losslessly — the envelope has no narrower range check of its own on `at`.
    @Test func atDoubleMaxRoundTrips() throws {
        let json = #"{"v":1,"type":"session.state","seq":1,"at":1.7976931348623157e308,"state":"idle"}"#
        let frame = try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        #expect(frame.at == Double.greatestFiniteMagnitude)
        let reencoded = try JSONEncoder().encode(frame)
        #expect(try JSONDecoder().decode(EventFrame.self, from: reencoded) == frame)
    }

    // MARK: - `v` values

    /// `v` carries no validation of its own — the envelope preserves whatever version a sender
    /// claims (see `EnvelopeTests.preservesDecodedEnvelopeVersion`), including values that are not
    /// `1`: zero, negative, and implausibly large all decode without complaint, for both frame
    /// types. Only its absence or wrong JSON type is rejected, pinned above.
    @Test(arguments: [0, -1, 999])
    func implausibleVersionValueStillDecodes(_ v: Int) throws {
        let eventJSON = "{\"v\":\(v),\"type\":\"session.state\",\"seq\":1,\"at\":0,\"state\":\"idle\"}"
        let event = try JSONDecoder().decode(EventFrame.self, from: Data(eventJSON.utf8))
        #expect(event.v == v)

        let commandJSON = "{\"v\":\(v),\"type\":\"turn.stop\"}"
        let command = try JSONDecoder().decode(CommandFrame.self, from: Data(commandJSON.utf8))
        #expect(command.v == v)
    }

    // MARK: - Dotted-type near-misses

    /// A near-miss of a real wire type — trailing/leading whitespace, wrong case, an empty string,
    /// a command's own name sent as an event, or a type string long enough to be unreasonable — must
    /// land as `.unknown` for events, exactly like a genuine future type would. `EventType` matching
    /// is an exact `RawRepresentable` lookup, so nothing here should ever partially match.
    static let dottedNearMissesAsEvents: [String] = [
        "turn.start ",
        " turn.start",
        "Turn.Start",
        "turn.start",  // this is a *command* type; events spell it "turn.started"
        "",
        String(repeating: "x", count: 5_000),
    ]

    @Test(arguments: dottedNearMissesAsEvents)
    func dottedNearMissLandsAsUnknownEvent(_ type: String) throws {
        let json = "{\"v\":1,\"type\":\(String(reflecting: type)),\"seq\":1,\"at\":0}"
        let frame = try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        #expect(frame.event == .unknown(type: type))
    }

    @Test func unknownInputDeviceSubtypeIsForwardCompatible() throws {
        let json = #"{"v":1,"type":"input.device","event":"gizmo-added","seq":1,"at":0}"#
        let frame = try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        #expect(frame.event == .unknown(type: "input.device.gizmo-added"))

        let event = try JSONDecoder().decode(
            AudioDeviceEvent.self,
            from: Data(#"{"case":"gizmo-added"}"#.utf8))
        #expect(event == .unknown(type: "gizmo-added"))
    }

    /// The same near-misses, plus an event's own name where a command's is expected, must all throw
    /// for `CommandFrame` — the opposite tolerance from events, and the whole reason
    /// `CommandType(rawValue:)` is a `guard let` rather than an optional-to-`.unknown` fallback.
    static let dottedNearMissesAsCommands: [String] = [
        "turn.start ",
        " turn.start",
        "Turn.Start",
        "turn.started",  // this is an *event* type; commands spell it "turn.start"
        "",
        String(repeating: "x", count: 5_000),
    ]

    @Test(arguments: dottedNearMissesAsCommands)
    func dottedNearMissThrowsForCommand(_ type: String) {
        let json = "{\"v\":1,\"type\":\(String(reflecting: type))}"
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CommandFrame.self, from: Data(json.utf8))
        }
    }

    // MARK: - Duplicate keys

    /// JSON permits duplicate keys in one object; Foundation's `JSONDecoder` resolves the ambiguity
    /// by keeping the *first* occurrence, both for an envelope field (`seq`) and for `type` itself.
    /// Nothing in `EventFrame` overrides that, so it inherits Foundation's choice — worth pinning
    /// explicitly, because a different decoder (or a future non-Foundation implementation behind the
    /// socket facade) could legally pick the last occurrence instead, and two implementations that
    /// disagree on which key wins would parse the same bytes into two different events.
    @Test func duplicateSeqKeyKeepsTheFirstValue() throws {
        let json = #"{"v":1,"type":"session.state","seq":1,"seq":2,"at":0,"state":"idle"}"#
        let frame = try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        #expect(frame.seq == 1)
    }

    @Test func duplicateTypeKeyKeepsTheFirstValue() throws {
        let json = #"""
            {"v":1,"type":"session.state","type":"audio.level","seq":1,"at":0,
             "state":"idle","rms":0.1,"peak":0.2}
            """#
        let frame = try JSONDecoder().decode(EventFrame.self, from: Data(json.utf8))
        #expect(frame.event == .sessionState(.idle))
    }

    // MARK: - Huge strings

    /// A ~1 MiB `text` must round-trip byte-for-byte on both frame types the string field appears
    /// on — nothing in the encode/decode path should truncate, corrupt, or choke on a payload this
    /// large, since neither `stt.partial` transcripts nor `speak` requests have any length ceiling
    /// of their own.
    @Test func megabyteTextRoundTripsOnSTTPartialEvent() throws {
        let huge = String(repeating: "a", count: 1 << 20)
        let event = EngineEvent.sttPartial(turn: 1, text: huge, state: .preview, language: nil)
        let frame = EventFrame(seq: 1, at: 0, event: event)
        let data = try JSONEncoder().encode(frame)
        #expect(try JSONDecoder().decode(EventFrame.self, from: data) == frame)
    }

    @Test func megabyteTextRoundTripsOnSpeakCommand() throws {
        let huge = String(repeating: "b", count: 1 << 20)
        let frame = CommandFrame(command: .speak(text: huge, voice: nil, request: "r-1"))
        let data = try JSONEncoder().encode(frame)
        #expect(try JSONDecoder().decode(CommandFrame.self, from: data) == frame)
    }

    // MARK: - Per-command malformed payloads

    /// One malformed payload per `CommandType`, all with a valid `type` — the failure has to come
    /// from the payload itself, not from the type dispatch tested above. `setInputDevice`'s case is
    /// the least obvious: `AudioDeviceSelection`'s synthesized `Decodable` expects its keyed object
    /// to hold exactly one key matching a known case name, so an unrecognized discriminator
    /// (`"unknownCase"`) is rejected the same way a wrong-typed value would be.
    static let malformedCommandPayload: [(type: CommandType, json: String)] = [
        (.configure, #"{"v":1,"type":"session.configure","policy":"nope"}"#),
        (.startTurn, #"{"v":1,"type":"turn.start","origin":"alien"}"#),
        (.cancelTurn, #"{"v":1,"type":"turn.cancel","reason":"alien"}"#),
        (.speak, #"{"v":1,"type":"speak","voice":"x","request":"r-1"}"#),  // missing required "text"
        (.cancelSpeech, #"{"v":1,"type":"speak.cancel"}"#),  // missing required "request"
        (.setInputDevice, #"{"v":1,"type":"audio.setInputDevice","device":{"unknownCase":{}}}"#),
    ]

    @Test(arguments: malformedCommandPayload)
    func malformedPayloadThrowsForKnownCommandType(_ fixture: (type: CommandType, json: String)) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(CommandFrame.self, from: Data(fixture.json.utf8))
        }
    }

    /// `turn.stop` is the one command with no payload at all. Unknown extra keys on its object
    /// (a stray `"junk"`, a stray `"seq"` that means nothing on a command) are simply ignored,
    /// the same tolerance any keyed `Decodable` container gives unrecognized keys — there is no
    /// payload to reject them from.
    @Test func stopTurnIgnoresJunkExtraKeys() throws {
        let json = #"{"v":1,"type":"turn.stop","junk":"data","seq":99}"#
        let frame = try JSONDecoder().decode(CommandFrame.self, from: Data(json.utf8))
        #expect(frame.command == .stopTurn)
    }

    // MARK: - Round trip through a non-sorted-keys encoder

    /// `EnvelopeTests`'s round-trip tests only ever encode with `.sortedKeys`, which is necessary
    /// for its byte-exact golden test but leaves one question unasked: does decodability depend on
    /// key order at all? It must not — `FrameKey`'s keyed containers read by name, never by
    /// position — so every fixture is re-checked here through a plain `JSONEncoder` with the
    /// default (unspecified, insertion-order-ish) key ordering.
    @Test(arguments: EnvelopeTests.eventFixtures)
    func eventFrameRoundTripsWithUnsortedKeys(_ frame: EventFrame) throws {
        let data = try JSONEncoder().encode(frame)
        #expect(try JSONDecoder().decode(EventFrame.self, from: data) == frame)
    }

    @Test(arguments: EnvelopeTests.commandFixtures)
    func commandFrameRoundTripsWithUnsortedKeys(_ frame: CommandFrame) throws {
        let data = try JSONEncoder().encode(frame)
        #expect(try JSONDecoder().decode(CommandFrame.self, from: data) == frame)
    }
}
