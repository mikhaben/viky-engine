import Testing

@testable import VikyEngineCore

@Suite("Meeting hallucination filter")
struct MeetingHallucinationFilterTests {
    @Test("a filler phrase is dropped only when the audio behind it was near-silent")
    func energyGatesThePhraseList() {
        #expect(MeetingHallucinationFilter.keeps(text: "Thank you for watching.", meanAbs: 0.001) == false)
        #expect(MeetingHallucinationFilter.keeps(text: "Thank you for watching.", meanAbs: 0.01))
        #expect(MeetingHallucinationFilter.keeps(text: "Okay.", meanAbs: 0.01))
        #expect(MeetingHallucinationFilter.keeps(text: "好的", meanAbs: 0.001))
    }
}
