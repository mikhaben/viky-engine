import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite("Meeting enhancer")
struct MeetingEnhancerTests {

    @Test("each speaker turn is decoded separately and carries its own speaker")
    func turnsBecomeSegmentsWithSpeakers() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 2.5)

        let decoded = DecodeRecorder()
        let enhancer = MeetingEnhancer(
            makeDecoder: { TurnEngine { samples in decoded.record(samples) } },
            maxTurnSeconds: 60,
            backend: scriptedBackend([.init(0, 0.25, 0.75), .init(1, 1.25, 1.75)], seconds: 2.5))

        let result = try await enhancer.run(
            MeetingEnhancementRequest(archives: [.system: archiveURL], diarizerRootDirectory: root),
            progress: { _, _ in })

        #expect(decoded.counts == [8_000, 8_000])
        #expect(result.segments.map(\.text) == ["turn-1", "turn-2"])
        #expect(result.segments.map(\.startSeconds) == [0.25, 1.25])
        #expect(result.segments.map(\.endSeconds) == [0.75, 1.75])
        let ids = result.segments.compactMap(\.speakerID)
        #expect(ids.count == 2)
        #expect(Set(ids).count == 2)
    }

    @Test("a 700 s archive is read in three blocks through one diarizer, keeping ids across block edges")
    func idsStayStableAcrossBlocks() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 700)
        let microphoneURL = try await writeArchive(at: root, seconds: 30, name: "microphone.caf")

        let diarizers = DiarizerLog()
        let script: [ScriptedVoice] = [.init(0, 5, 350), .init(1, 350, 700)]
        let enhancer = MeetingEnhancer(
            makeDecoder: { TurnEngine { _ in "x" } },
            maxTurnSeconds: 60,
            backend: { _, _ in
                MeetingLabellingBackend(
                    makeDiarizer: {
                        let diarizer = ScriptedDiarizer(script: script, seconds: 700, lagSeconds: 4)
                        diarizers.add(diarizer)
                        return diarizer
                    },
                    makeEmbedder: nil)
            })

        let result = try await enhancer.run(
            MeetingEnhancementRequest(
                archives: [.system: archiveURL, .microphone: microphoneURL], diarizerRootDirectory: root),
            progress: { _, _ in })

        let all = diarizers.all
        #expect(all.count == 2)
        #expect(await all.first?.appendCalls == 3)
        let system = result.segments.filter { $0.source == .system }
        #expect(system.allSatisfy { $0.endSeconds - $0.startSeconds <= 60 })
        let first = system.filter { $0.endSeconds <= 350 }
        let second = system.filter { $0.startSeconds >= 350 }
        #expect(first.count + second.count == system.count)
        #expect(Set(first.map(\.speakerID)).count == 1)
        #expect(Set(second.map(\.speakerID)).count == 1)
        #expect(first.first?.speakerID != second.first?.speakerID)
        #expect(first.contains { $0.startSeconds < 300 && $0.endSeconds > 300 })
        #expect(second.contains { $0.startSeconds < 600 && $0.endSeconds > 600 })
        #expect(
            result.segments.filter { $0.source == .microphone }.allSatisfy {
                $0.speakerID == MeetingSpeakerProfile.selfID
            })
    }

    @Test("two same-speaker pieces touching at 30.0 are re-decoded once as one segment")
    func seamIsRepairedWithOneDecode() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 90)
        let decoded = DecodeRecorder()
        let enhancer = MeetingEnhancer(
            makeDecoder: { TurnEngine { samples in decoded.record(samples) } }, maxTurnSeconds: 60)
        let first = try segment(20, 30, "x", "one")
        let second = try segment(30, 45, "x", "two")

        let repaired = await enhancer.repairSeams(
            [second, first], archives: [.system: archiveURL], gridSeconds: 30)

        #expect(decoded.counts == [25 * 16_000])
        #expect(repaired.count == 1)
        #expect(repaired.first?.id == first.id)
        #expect(repaired.first?.startSeconds == 20)
        #expect(repaired.first?.endSeconds == 45)
        #expect(repaired.first?.text == "turn-1")
        #expect(repaired.first?.speakerID == "x")
    }

    @Test(
        "a run the grid cuts 0.2 s from its end keeps both pieces live, and seam repair rejoins them",
        arguments: [
            SeamCase(script: [.init(0, 0, 30.2), .init(1, 30.2, 50)], expected: [(0, 30.2, "v1"), (30.2, 50, "v2")]),
            SeamCase(script: [.init(1, 0, 29.8), .init(0, 29.8, 50)], expected: [(0, 29.8, "v1"), (29.8, 50, "v2")]),
        ])
    func shortSeamPieceSurvivesToSeamRepair(_ seam: SeamCase) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 60)
        let decoded = DecodeRecorder()
        let parakeetLike: MeetingEnhancer.DecoderFactory = {
            TurnEngine { samples in
                guard samples.count >= 4_800 else {
                    throw EngineFailure(
                        module: .stt, kind: .recoverable, code: "stt-audio-too-short", message: "scripted")
                }
                return decoded.record(samples)
            }
        }
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .live(gridSeconds: 30),
            diarizer: ScriptedDiarizer(script: seam.script, seconds: 60, lagSeconds: 1),
            embedder: nil, decoder: MeetingTurnDecoder(makeDecoder: parakeetLike, vocabulary: []),
            knownSpeakers: [], makeID: SequentialIDs().next)
        var outputs: [MeetingLabellerOutput] = []
        for _ in 0..<60 { outputs += try await labeller.append([Float](repeating: 0.1, count: 16_000)) }
        outputs += try await labeller.finish()
        let live = outputs.flatMap { output -> [MeetingTranscriptSegment] in
            if case .window(let window) = output { return window.segments }
            return []
        }

        let repaired = await MeetingEnhancer(makeDecoder: parakeetLike, maxTurnSeconds: 60)
            .repairSeams(live, archives: [.system: archiveURL], gridSeconds: 30)

        #expect(repaired.map(\.startSeconds) == seam.expected.map(\.start))
        #expect(repaired.map(\.endSeconds) == seam.expected.map(\.end))
        #expect(repaired.map(\.speakerID) == seam.expected.map(\.speaker))
    }

    @Test("cancelling a pass while a turn decodes ends it without waiting for the decode")
    func cancellingAPassStopsTheLabellersDecode() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 60)
        let decoding = Mutex(false)
        let enhancer = MeetingEnhancer(
            makeDecoder: {
                TurnEngine { _ in
                    decoding.withLock { $0 = true }
                    try await Task.sleep(for: .seconds(3_600))
                    return "never"
                }
            },
            blockSeconds: 30, maxTurnSeconds: 60,
            backend: scriptedBackend([.init(0, 0, 10), .init(1, 10, 50)], seconds: 60))
        let ended = Mutex(false)
        let pass = Task {
            defer { ended.withLock { $0 = true } }
            return try await enhancer.run(
                MeetingEnhancementRequest(archives: [.system: archiveURL], diarizerRootDirectory: root),
                progress: { _, _ in })
        }
        #expect(await poll { decoding.withLock { $0 } })

        pass.cancel()

        let endedPromptly = await poll { ended.withLock { $0 } }
        #expect(endedPromptly, "the pass was still waiting for its decode 5 s after cancel")
        guard endedPromptly else { return }
        await #expect(throws: CancellationError.self) { try await pass.value }
    }

    @Test("a chain across two edges collapses into one decode")
    func chainCollapses() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 90)
        let decoded = DecodeRecorder()
        let enhancer = MeetingEnhancer(
            makeDecoder: { TurnEngine { samples in decoded.record(samples) } }, maxTurnSeconds: 60)

        let repaired = await enhancer.repairSeams(
            [try segment(25, 30, "x", "a"), try segment(30, 60, "x", "b"), try segment(60, 70, "x", "c")],
            archives: [.system: archiveURL], gridSeconds: 30)

        #expect(decoded.counts == [45 * 16_000])
        #expect(repaired.map(\.startSeconds) == [25])
        #expect(repaired.map(\.endSeconds) == [70])
    }

    @Test("different speakers at an edge, and same speakers touching off the grid, are untouched")
    func onlyGridSeamsOfOneSpeakerAreRepaired() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 90)
        let decoded = DecodeRecorder()
        let enhancer = MeetingEnhancer(
            makeDecoder: { TurnEngine { samples in decoded.record(samples) } }, maxTurnSeconds: 60)
        let input = [
            try segment(20, 30, "x", "one"), try segment(30, 40, "y", "two"),
            try segment(40, 47, "y", "three"), try segment(47, 55, "y", "four"),
        ]

        let repaired = await enhancer.repairSeams(input, archives: [.system: archiveURL], gridSeconds: 30)

        #expect(decoded.counts.isEmpty)
        #expect(repaired == input)
    }

    @Test("a failing decoder leaves the pieces as they were")
    func failedRedecodeKeepsPieces() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 90)
        let enhancer = MeetingEnhancer(
            makeDecoder: {
                TurnEngine { _ in
                    throw EngineFailure(module: .stt, kind: .recoverable, code: "scripted", message: "scripted")
                }
            },
            maxTurnSeconds: 60)
        let input = [try segment(20, 30, "x", "one"), try segment(30, 45, "x", "two")]

        let repaired = await enhancer.repairSeams(input, archives: [.system: archiveURL], gridSeconds: 30)

        #expect(repaired == input)
    }

    @Test("an archive that ends inside a cross-grid chain keeps every live piece of that chain")
    func archiveEndingInsideAChainKeepsThePieces() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 35)
        let decoded = DecodeRecorder()
        let enhancer = MeetingEnhancer(
            makeDecoder: { TurnEngine { samples in decoded.record(samples) } }, maxTurnSeconds: 60)
        let input = [
            try segment(25, 30, "x", "before the edge"), try segment(30, 45, "x", "words after the archive ended"),
            try segment(60, 62, "y", "later"),
        ]

        let repaired = await enhancer.repairSeams(input, archives: [.system: archiveURL], gridSeconds: 30)

        #expect(decoded.counts.isEmpty)
        #expect(repaired == input)
    }

    @Test("a chain that starts after the archive ends reads nothing and keeps its pieces")
    func chainPastTheArchiveKeepsThePieces() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let archiveURL = try await writeArchive(at: root, seconds: 20)
        let decoded = DecodeRecorder()
        let enhancer = MeetingEnhancer(
            makeDecoder: { TurnEngine { samples in decoded.record(samples) } }, maxTurnSeconds: 60)
        let input = [
            try segment(25, 30, "x", "one"), try segment(30, 60, "x", "two"), try segment(60, 70, "x", "three"),
        ]

        let repaired = await enhancer.repairSeams(input, archives: [.system: archiveURL], gridSeconds: 30)

        #expect(decoded.counts.isEmpty)
        #expect(repaired == input)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "viky-enhancer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeArchive(at root: URL, seconds: Double, name: String = "system.caf") async throws -> URL {
        let url = root.appending(path: name)
        let source: MeetingAudioSource = name.hasPrefix("microphone") ? .microphone : .system
        let archive =
            source == .system
            ? MeetingAudioArchive(systemURL: url)
            : MeetingAudioArchive(systemURL: root.appending(path: "unused.caf"), microphoneURL: url)
        let total = Int((seconds * 16_000).rounded())
        var written = 0
        while written < total {
            let count = min(160_000, total - written)
            try await archive.append(
                AudioChunk(samples: [Float](repeating: 0.1, count: count), startSample: Int64(written)),
                source: source)
            written += count
        }
        _ = await archive.finish()
        return url
    }

    private func segment(_ start: Double, _ end: Double, _ speaker: String, _ text: String) throws
        -> MeetingTranscriptSegment
    {
        try #require(
            MeetingTranscriptSegment(
                source: .system, startSeconds: start, endSeconds: end, text: text, speakerID: speaker))
    }

    private func scriptedBackend(_ script: [ScriptedVoice], seconds: Double) -> MeetingLabellingBackend.Loader {
        { _, _ in
            MeetingLabellingBackend(
                makeDiarizer: { ScriptedDiarizer(script: script, seconds: seconds, lagSeconds: 0) },
                makeEmbedder: nil)
        }
    }
}

/// Re-checks `condition` until it holds or five seconds pass; returns whether it held.
private func poll(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// Records each decoded turn's sample count and answers "turn-<n>".
private final class DecodeRecorder: Sendable {
    private let state = Mutex<[Int]>([])
    var counts: [Int] { state.withLock { $0 } }

    func record(_ samples: [Float]) -> String {
        state.withLock {
            $0.append(samples.count)
            return "turn-\($0.count)"
        }
    }
}

private final class DiarizerLog: Sendable {
    private let state = Mutex<[ScriptedDiarizer]>([])
    var all: [ScriptedDiarizer] { state.withLock { $0 } }
    func add(_ diarizer: ScriptedDiarizer) { state.withLock { $0.append(diarizer) } }
}

struct SeamCase: Sendable, CustomTestStringConvertible {
    let script: [ScriptedVoice]
    let expected: [(start: Double, end: Double, speaker: String)]
    var testDescription: String { "seam at \(script[0].end)" }
}
