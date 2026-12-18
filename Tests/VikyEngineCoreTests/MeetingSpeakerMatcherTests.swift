import Testing
import VikyEngineCore

@Suite("Meeting speaker matcher")
struct MeetingSpeakerMatcherTests {
    private let voice: [Float] = [1, 0]

    @Test("the nearest profile within the distance wins")
    func nearestWithinDistanceWins() {
        let far = profile("far", similarity: 0.7)
        let near = profile("near", similarity: 0.9)
        #expect(MeetingSpeakerMatcher.bestMatch(for: voice, among: [far, near], excluding: [])?.id == "near")
        #expect(
            MeetingSpeakerMatcher.bestMatch(for: voice, among: [profile("edge", similarity: 0.66)], excluding: [])?.id
                == "edge")
    }

    @Test("a profile at distance 0.36 is rejected")
    func beyondDistanceIsRejected() {
        #expect(
            MeetingSpeakerMatcher.bestMatch(for: voice, among: [profile("x", similarity: 0.64)], excluding: []) == nil)
    }

    @Test("claimed, name-only and wrong-dimension profiles are skipped")
    func ineligibleProfilesAreSkipped() {
        let claimed = profile("claimed", similarity: 1)
        let nameOnly = MeetingSpeakerProfile(id: "name-only", name: "Ann", embedding: [])
        let wide = MeetingSpeakerProfile(id: "wide", embedding: [1, 0, 0])
        let eligible = profile("eligible", similarity: 0.8)
        #expect(
            MeetingSpeakerMatcher.bestMatch(
                for: voice, among: [claimed, nameOnly, wide], excluding: ["claimed"]) == nil)
        #expect(
            MeetingSpeakerMatcher.bestMatch(
                for: voice, among: [claimed, nameOnly, wide, eligible], excluding: ["claimed"])?.id == "eligible")
    }

    @Test("vectors that are not unit length compare by angle, not by dot product")
    func unnormalizedVectorsCompareByAngle() {
        let scaled = MeetingSpeakerProfile(id: "scaled", embedding: [0.64 * 5, 0.7684 * 5])
        #expect(MeetingSpeakerMatcher.bestMatch(for: [3, 0], among: [scaled], excluding: []) == nil)
        let near = MeetingSpeakerProfile(id: "near", embedding: [0.9 * 7, 0.4359 * 7])
        #expect(MeetingSpeakerMatcher.bestMatch(for: [3, 0], among: [scaled, near], excluding: [])?.id == "near")
    }

    private func profile(_ id: String, similarity: Float) -> MeetingSpeakerProfile {
        MeetingSpeakerProfile(id: id, embedding: [similarity, (1 - similarity * similarity).squareRoot()])
    }
}
