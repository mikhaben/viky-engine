import Testing

@testable import VikyEngineCore

@Suite("Meeting echo deduplication edges")
struct MeetingEchoDedupEdgeTests {
    private struct Line {
        var remote: String?
        var local: String?
        var localOffset = 0.4
        var duration = 1.0
        var localDuration: Double?
    }

    private func echo(_ number: Int) -> Line {
        let text = "remote sentence number \(number) is being discussed"
        return Line(remote: text, local: text)
    }

    private func reply(_ number: Int) -> Line {
        Line(remote: "remote topic \(number) needs another review", local: "my reply \(number) moves forward")
    }

    private func session(_ lines: [Line], spacing: Double = 100) throws -> [MeetingTranscriptSegment] {
        var segments: [MeetingTranscriptSegment] = []
        for (index, line) in lines.enumerated() {
            let start = 50 + Double(index) * spacing
            if let remote = line.remote {
                segments.append(
                    try #require(
                        MeetingTranscriptSegment(
                            source: .system, startSeconds: start, endSeconds: start + line.duration, text: remote)))
            }
            if let local = line.local {
                segments.append(
                    try #require(
                        MeetingTranscriptSegment(
                            source: .microphone, startSeconds: start + line.localOffset,
                            endSeconds: start + line.localOffset + (line.localDuration ?? line.duration),
                            text: local)))
            }
        }
        return segments
    }

    private func keptMicrophone(_ segments: [MeetingTranscriptSegment]) -> [String] {
        MeetingEchoDedup.apply(segments).filter { $0.source == .microphone }.map(\.text)
    }

    private func isolated(_ echoes: Int, among total: Int) -> [Line] {
        (0..<total).map { $0 < echoes * 2 && $0.isMultiple(of: 2) ? echo($0) : reply($0) }
    }

    @Test("empty input and single-lane sessions come back unchanged")
    func trivialInputs() throws {
        #expect(MeetingEchoDedup.apply([]).isEmpty)
        let localOnly = try session((0..<5).map { Line(remote: nil, local: echo($0).local) })
        #expect(MeetingEchoDedup.apply(localOnly) == localOnly)
        let remoteOnly = try session((0..<5).map { Line(remote: echo($0).remote, local: nil) })
        #expect(MeetingEchoDedup.apply(remoteOnly) == remoteOnly)
    }

    @Test("a system line ending exactly 2.0 s before the microphone line still counts, 2.01 s does not")
    func twoSecondWindowIsClosed() throws {
        func lines(gap: Double) -> [Line] {
            (0..<4).map { index in
                var line = echo(index)
                line.localOffset = 1 + gap
                return line
            }
        }
        #expect(keptMicrophone(try session(lines(gap: 2.0))).isEmpty)
        #expect(keptMicrophone(try session(lines(gap: 2.01))).count == 4)
    }

    @Test("the window covers the whole microphone range, not only its start")
    func windowFollowsMicrophoneEnd() throws {
        func lines(endGap: Double) -> [Line] {
            (1...4).map { index in
                var line = echo(index)
                line.localOffset = -30
                line.localDuration = 30 - endGap
                return line
            }
        }
        #expect(keptMicrophone(try session(lines(endGap: 2.0))).isEmpty)
        #expect(keptMicrophone(try session(lines(endGap: 2.01))).count == 4)
    }

    @Test("containment needs at least 10 normalized characters in the shorter line")
    func containmentStartsAtTenCharacters() throws {
        func lines(_ local: String) -> [Line] {
            (0..<4).map { Line(remote: "we will ship \(local) today after review number \($0)", local: local) }
        }
        #expect(keptMicrophone(try session(lines("ship these"))).isEmpty)
        #expect(keptMicrophone(try session(lines("ship this"))).count == 4)
    }

    @Test("similarity of exactly 0.80 matches and 0.70 does not")
    func similarityBoundary() throws {
        func lines(_ local: String) -> [Line] {
            (0..<4).map { _ in Line(remote: "abcdefghij", local: local) }
        }
        #expect(keptMicrophone(try session(lines("abcdefghxy"))).isEmpty)
        #expect(keptMicrophone(try session(lines("abcdefgxyz"))).count == 4)
    }

    @Test("punctuation and case are ignored when comparing lanes")
    func normalizationIgnoresPunctuationAndCase() throws {
        let lines = (0..<4).map {
            Line(remote: "Don't ship the build-\($0) yet!", local: "dont ship   THE build\($0) yet")
        }
        #expect(keptMicrophone(try session(lines)).isEmpty)
    }

    @Test("Cyrillic and CJK letters take part in matching")
    func unicodeLettersMatch() throws {
        let lines = (0..<4).map {
            Line(remote: "Мы обсуждаем бюджет номер \($0)", local: "мы обсуждаем бюджет номер \($0)")
        }
        #expect(keptMicrophone(try session(lines)).isEmpty)
        let cjk = (0..<4).map { Line(remote: "我们明天讨论预算方案第\($0)号", local: "我们明天讨论预算方案第\($0)号") }
        #expect(keptMicrophone(try session(cjk)).isEmpty)
    }

    @Test("three isolated strong echoes are kept and four are removed")
    func strongCountThreeVersusFour() throws {
        #expect(keptMicrophone(try session(isolated(3, among: 10))).count == 10)
        #expect(keptMicrophone(try session(isolated(4, among: 10))).count == 6)
    }

    @Test("four strong echoes need a 15 percent share: 6 of 40 is systemic, 6 of 41 is not")
    func strongShareGate() throws {
        #expect(keptMicrophone(try session(isolated(6, among: 40))).count == 34)
        #expect(keptMicrophone(try session(isolated(6, among: 41))).count == 41)
        #expect(keptMicrophone(try session(isolated(4, among: 30))).count == 30)
    }

    @Test("twenty strong echoes are systemic at any share, nineteen are not")
    func twentyStrongAlwaysSystemic() throws {
        #expect(keptMicrophone(try session(isolated(20, among: 200))).count == 180)
        #expect(keptMicrophone(try session(isolated(19, among: 200))).count == 200)
    }

    @Test("a systemic session also removes short echoes that are not strong")
    func systemicRemovesShortEchoes() throws {
        var lines = isolated(4, among: 10)
        lines.append(Line(remote: "yes", local: "Yes."))
        #expect(keptMicrophone(try session(lines)).count == 6)
    }

    @Test("a run of three echoes with system lines between them is removed in a healthy session")
    func runOfThreeWithInterleavedSystemLines() throws {
        let lines = [reply(0), echo(1), echo(2), echo(3), reply(4), reply(5), reply(6), reply(7), reply(8), reply(9)]
        let kept = keptMicrophone(try session(lines, spacing: 3))
        #expect(kept == [0, 4, 5, 6, 7, 8, 9].map { "my reply \($0) moves forward" })
    }

    @Test("a short microphone line inside a run neither breaks nor joins it")
    func shortLineDoesNotBreakRun() throws {
        let short = Line(remote: nil, local: "Okay.")
        let lines = [echo(0), short, echo(1), echo(2)] + (3..<20).map(reply)
        let kept = keptMicrophone(try session(lines, spacing: 3))
        #expect(kept.first == "Okay.")
        #expect(kept.count == 18)
    }

    @Test("a microphone line with no letters inside a run is ignored")
    func emptyTextLineIsIgnored() throws {
        let noise = Line(remote: nil, local: "...")
        let lines = [echo(0), noise, echo(1), echo(2)] + (3..<20).map(reply)
        let kept = keptMicrophone(try session(lines, spacing: 3))
        #expect(kept == ["..."] + (3..<20).map { "my reply \($0) moves forward" })
    }

    @Test("a substantial own line splits two echoes from the next one and all are kept")
    func substantialLineBreaksRun() throws {
        let own = Line(remote: nil, local: "my own separate point here")
        let lines = [echo(0), echo(1), own, echo(2)] + (3..<20).map(reply)
        #expect(keptMicrophone(try session(lines, spacing: 3)).count == 21)
    }

    @Test("identical text without a run or systemic share is kept")
    func identicalTextAloneIsKept() throws {
        let lines = [echo(0), echo(1), reply(2), reply(3)]
        #expect(keptMicrophone(try session(lines, spacing: 3)).count == 4)
    }

    @Test("coarse 60 second segments match across lanes")
    func coarseSegments() throws {
        let lines =
            (0..<3).map { index in
                Line(
                    remote: "remote paragraph \(index) covers the roadmap budget and the hiring plan in detail",
                    local: "remote paragraph \(index) covers the road map budget and the hiring plan in detail",
                    localOffset: 1, duration: 60)
            } + (3..<20).map(reply)
        #expect(keptMicrophone(try session(lines, spacing: 61)).count == 17)
    }

    @Test("output keeps input order and original ids for unsorted input")
    func unsortedInputKeepsOrder() throws {
        let segments = try session(isolated(0, among: 6)).reversed()
        #expect(MeetingEchoDedup.apply(Array(segments)) == Array(segments))
    }
}
