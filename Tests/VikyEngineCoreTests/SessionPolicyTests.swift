import Foundation
import Testing

@testable import VikyEngineCore

@Suite struct SessionPolicyTests {
    @Test func invalidFieldReportsTheFirstOutOfRangeValue() {
        var policy = SessionPolicy()
        #expect(policy.invalidField() == nil)

        for value in [1e300, .nan, -1, 86_401] {
            policy.maxTakeSeconds = value
            let violation = policy.invalidField()
            #expect(violation?.name == "maxTakeSeconds")
            #expect(violation?.value == value || (violation?.value.isNaN == true && value.isNaN))
            #expect(violation?.allowed == "0...86400 finite seconds")
        }

        policy.maxTakeSeconds = 86_400
        #expect(policy.invalidField() == nil)
        policy.maxTakeSeconds = 0
        #expect(policy.invalidField() == nil)
        policy.silenceFloorDBFS = -45
        #expect(policy.invalidField() == nil)

        policy.silenceFloorDBFS = .nan
        let floorViolation = policy.invalidField()
        #expect(floorViolation?.name == "silenceFloorDBFS")
        #expect(floorViolation?.value.isNaN == true)
        #expect(floorViolation?.allowed == "finite dBFS")
    }

    @Test func invalidPolicyIsRejectedAtSessionInit() throws {
        var policy = SessionPolicy()
        policy.maxTakeSeconds = 1e300
        #expect(throws: EngineFailure.self) {
            try EngineSession(
                modules: EngineModules(audio: NullAudioInput(), stt: NullSTT()), policy: policy)
        }
        do {
            _ = try EngineSession(
                modules: EngineModules(audio: NullAudioInput(), stt: NullSTT()), policy: policy)
            Issue.record("invalid policy was accepted")
        } catch let failure {
            #expect(failure.code == "invalid-value")
            #expect(failure.message.contains("maxTakeSeconds"))
            #expect(failure.message == SessionPolicy.rejectionMessage(for: policy.invalidField()!))
        }
    }

    @Test func decodingReadsTheNewSpeechFields() throws {
        let json = "{\"maxTakeSeconds\": 30, \"speechQueueLimit\": 8, \"sanitizeSpokenText\": true}"
            .data(using: .utf8)!
        let policy = try JSONDecoder().decode(SessionPolicy.self, from: json)
        #expect(policy.speechQueueLimit == 8)
        #expect(policy.sanitizeSpokenText == true)
    }

    @Test(arguments: [
        (0.0, 3_000.0, 330.0), (300.0, 3_000.0, 3_300.0), (300.0, 20.0, 330.0), (300.0, 1.0, 330.0),
        (300.0, 0.0, 330.0), (300.0, 600.0, 660.0), (300.0, 601.0, 990.0), (300.0, 7_200.0, 7_920.0),
    ])
    func theSTTWatchdogScalesPerStartedSpanOfAudio(span: Double, audio: Double, expected: Double) {
        var policy = SessionPolicy()
        policy.sttTimeoutSeconds = 330
        policy.sttTimeoutAudioSpanSeconds = span
        #expect(policy.sttTimeoutSeconds(forAudioSeconds: audio) == expected)
    }

    @Test func aPolicyWithoutTheSpanDecodesToAFlatWatchdog() throws {
        let json = Data(#"{"sttTimeoutSeconds": 330}"#.utf8)
        let policy = try JSONDecoder().decode(SessionPolicy.self, from: json)
        #expect(policy.sttTimeoutAudioSpanSeconds == 0)
        #expect(policy.sttTimeoutSeconds(forAudioSeconds: 3_000) == 330)

        var spanned = SessionPolicy()
        spanned.sttTimeoutAudioSpanSeconds = 300
        let decoded = try JSONDecoder().decode(SessionPolicy.self, from: JSONEncoder().encode(spanned))
        #expect(decoded.sttTimeoutAudioSpanSeconds == 300)
    }

    @Test func anOutOfRangeSpanIsRejected() {
        for value in [-1, 86_401, .nan, .infinity] as [Double] {
            var policy = SessionPolicy()
            policy.sttTimeoutAudioSpanSeconds = value
            #expect(policy.invalidField()?.name == "sttTimeoutAudioSpanSeconds")
        }
    }

    @Test func missingSpeechFieldsDecodeToTheirDefaults() throws {
        let json = "{\"maxTakeSeconds\": 30}".data(using: .utf8)!
        let policy = try JSONDecoder().decode(SessionPolicy.self, from: json)
        #expect(policy.speechQueueLimit == 16)
        #expect(policy.sanitizeSpokenText == false)
    }
}
