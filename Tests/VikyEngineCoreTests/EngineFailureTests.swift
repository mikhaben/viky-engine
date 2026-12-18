import Foundation
import Testing
import VikyEngineCore

struct EngineFailureTests {

    @Test func localizedDescriptionIsTheMessageNotTheGenericFallback() {
        let failure = EngineFailure(
            module: .stt, kind: .recoverable, code: "http-401",
            message: "provider rejected the API key")
        #expect(failure.localizedDescription == "provider rejected the API key")
        #expect((failure as any Error).localizedDescription == "provider rejected the API key")
    }

    @Test(arguments: [
        ("http-401", 401 as Int?),
        ("http-503", 503 as Int?),
        ("stt-timeout", nil as Int?),
        ("http-", nil as Int?),
        ("http-abc", nil as Int?),
    ])
    func httpStatusParsesOnlyRealHTTPCodes(code: String, expected: Int?) {
        let failure = EngineFailure(module: .stt, kind: .recoverable, code: code, message: "m")
        #expect(failure.httpStatus == expected)
    }

    /// A payload from a consumer or a history file written before the retry fields existed must
    /// still decode, with both fields unclassified rather than a decode error.
    @Test func aPayloadWithoutTheRetryFieldsDecodesWithBothUnset() throws {
        let json = #"{"module":"stt","kind":"recoverable","code":"http-503","message":"m","underlying":"u"}"#
        let failure = try JSONDecoder().decode(EngineFailure.self, from: Data(json.utf8))
        #expect(failure.code == "http-503")
        #expect(failure.underlying == "u")
        #expect(failure.retryAfterSeconds == nil)
        #expect(failure.retryable == nil)
    }

    @Test func theRetryFieldsSurviveARoundTrip() throws {
        let failure = EngineFailure(
            module: .stt, kind: .recoverable, code: "http-429", message: "m", retryAfterSeconds: 7.5,
            retryable: false)
        let decoded = try JSONDecoder().decode(EngineFailure.self, from: JSONEncoder().encode(failure))
        #expect(decoded == failure)
        #expect(decoded.retryAfterSeconds == 7.5)
        #expect(decoded.retryable == false)
    }
}
