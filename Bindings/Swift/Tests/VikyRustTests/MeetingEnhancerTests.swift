import Foundation
import Synchronization
import Testing
import VikyEngineAppleMeeting
import VikyEngineCore
import VikyRust
import VikyRustAppleMeeting

@Suite("Rust meeting enhancer", .timeLimit(.minutes(1)))
struct MeetingEnhancerTests {
    @Test("saved lanes are read in blocks, labelled by voice and corrected with the meeting's vocabulary")
    func savedLanesAreLabelled() async throws {
        let recording = try await SavedMeeting(
            system: [(0.1, 12), (0.2, 8)], microphone: [(0.1, 5)])
        defer { recording.remove() }
        let bea = MeetingSpeakerProfile(id: "stored-bea", name: "Bea", embedding: [0, 1])
        let enhancer = RustMeetingEnhancer(
            makeDecoder: { TextEngine { _ in " write the code x now " } }, blockSeconds: 15, maxTurnSeconds: 60,
            makeLabelling: { LevelLabelling(modules: $0) })
        let progress = ProgressLog()

        let result = try await enhancer.run(
            recording.request(knownSpeakers: [bea], vocabulary: ["Codex"])
        ) { progress.record($0, $1) }

        let text = "write the Codex now"
        #expect(
            result.segments.map { SegmentSummary($0) } == [
                SegmentSummary(.microphone, 0, 5, text),
                SegmentSummary(.system, 0, 12, text),
                SegmentSummary(.system, 12, 20, text),
            ])
        let voices = result.segments.map(\.speakerID)
        #expect(voices.first == MeetingSpeakerProfile.selfID)
        #expect(voices.last == bea.id)
        #expect(result.speakers.map(\.id) == [voices[1], bea.id])
        #expect(result.speakers.map(\.name) == [nil, "Bea"])
        #expect(result.speakers.map(\.embedding) == [[1, 0], [0, 1]])
        #expect(
            progress.entries == [
                ProgressEntry(stage: .diarizing, fraction: 0.6), ProgressEntry(stage: .diarizing, fraction: 0.8),
                ProgressEntry(stage: .diarizing, fraction: 1), ProgressEntry(stage: .transcribing, fraction: 1),
            ])
    }

    @Test("a meeting without archives finishes before any model loads")
    func nothingToLabel() async throws {
        let enhancer = RustMeetingEnhancer(
            makeDecoder: { TextEngine { _ in "unused" } }, maxTurnSeconds: 60,
            makeLabelling: { _ in ScriptedLabelling(failure: meetingFailure("loaded")) })
        let result = try await enhancer.run(
            MeetingEnhancementRequest(archives: [:], diarizerRootDirectory: URL(filePath: "/synthetic"))
        ) { _, _ in }
        #expect(result.segments.isEmpty)
        #expect(result.speakers.isEmpty)
    }

    @Test("a pass that fails names the lane and keeps the native reason")
    func failuresNameTheLane() async throws {
        let recording = try await SavedMeeting(system: [(0.1, 5), (0.2, 5)])
        defer { recording.remove() }

        let unloaded = RustMeetingEnhancer(
            makeDecoder: { TextEngine { _ in "unused" } }, maxTurnSeconds: 60,
            makeLabelling: { _ in ScriptedLabelling(failure: meetingFailure("missing")) })
        await #expect {
            try await unloaded.run(recording.request()) { _, _ in }
        } throws: {
            isEnhancementFailure($0, "meeting enhancement failed: synthetic meeting failure")
        }

        let undecodable = RustMeetingEnhancer(
            makeDecoder: { TextEngine { _ in throw NativeReason() } }, maxTurnSeconds: 60,
            makeLabelling: { LevelLabelling(modules: $0) })
        await #expect {
            try await undecodable.run(recording.request()) { _, _ in }
        } throws: {
            isEnhancementFailure($0, "meeting enhancement failed for system lane: the decoder lost its model")
        }

        try Data("not audio".utf8).write(to: recording.systemURL)
        await #expect {
            try await undecodable.run(recording.request()) { _, _ in }
        } throws: {
            isEnhancementFailure($0, "meeting enhancement failed for system lane: ")
        }
    }

    @Test("a failure that already explains the enhancement is not wrapped again")
    func wrappedFailuresPassThrough() async throws {
        let recording = try await SavedMeeting(system: [(0.1, 5), (0.2, 5)])
        defer { recording.remove() }
        let explained = EngineFailure(
            module: .stt, kind: .fatal, code: "meeting-enhancement-failed", message: "already explained",
            underlying: "native reason")
        let enhancer = RustMeetingEnhancer(
            makeDecoder: { TextEngine { _ in throw explained } }, maxTurnSeconds: 60,
            makeLabelling: { LevelLabelling(modules: $0) })
        await #expect(throws: explained) { try await enhancer.run(recording.request()) { _, _ in } }
    }

    @Test("cancelling a pass while a turn decodes ends it with a cancellation")
    func cancellationReachesTheDecode() async throws {
        let recording = try await SavedMeeting(system: [(0.1, 5), (0.2, 5)])
        defer { recording.remove() }
        let engine = ScriptedRecognizer("hanging", streaming: false, .hangs)
        let enhancer = RustMeetingEnhancer(
            makeDecoder: { engine }, maxTurnSeconds: 60, makeLabelling: { LevelLabelling(modules: $0) })
        let request = recording.request()
        let pass = Task { try await enhancer.run(request) { _, _ in } }
        for await _ in engine.began { break }
        pass.cancel()
        await #expect(throws: CancellationError.self) { try await pass.value }
    }

    @Test("seam repair matches the Swift reference", arguments: SeamCase.all)
    func seamsMatchTheReference(_ seam: SeamCase) async throws {
        let recording = try await SavedMeeting(system: [(0.1, seam.archiveSeconds)])
        defer { recording.remove() }
        let pieces = try seam.pieces.map { try $0.segment() }
        let makeDecoder: RustMeetingEnhancer.DecoderFactory = {
            TextEngine { samples in
                guard seam.decodes else { throw NativeReason() }
                return "code x for \(samples.count)"
            }
        }
        let archives = [MeetingAudioSource.system: recording.systemURL]

        let repaired = await RustMeetingEnhancer(makeDecoder: makeDecoder, maxTurnSeconds: 60).repairSeams(
            pieces, archives: archives, gridSeconds: 30, vocabulary: ["Codex"])
        let reference = await MeetingEnhancer(makeDecoder: makeDecoder, maxTurnSeconds: 60).repairSeams(
            pieces, archives: archives, gridSeconds: 30, vocabulary: ["Codex"])

        #expect(repaired == reference)
        #expect(repaired.map { SegmentSummary($0) } == seam.expected)
        #expect(Set(repaired.map(\.id)).isSubset(of: Set(pieces.map(\.id))))
    }

    @Test("malformed saved segments stay as saved while the chains around them are repaired")
    func malformedSegmentsCostNoIndependentRepair() async throws {
        let recording = try await SavedMeeting(system: [(0.1, 70)])
        defer { recording.remove() }
        let reversed = try savedSegment(.system, 5, 1, "reversed")
        let padded = try savedSegment(.system, 10, 12, "  padded ")
        let otherLane = try savedSegment(.microphone, 30, 29, "other lane")
        let before = try SeamPiece(25, 30).segment()
        let after = try SeamPiece(30, 45).segment()
        let pieces = [after, otherLane, padded, before, reversed]
        let makeDecoder: RustMeetingEnhancer.DecoderFactory = { TextEngine { _ in "joined" } }
        let archives = [MeetingAudioSource.system: recording.systemURL]

        let repaired = await RustMeetingEnhancer(makeDecoder: makeDecoder, maxTurnSeconds: 60).repairSeams(
            pieces, archives: archives, gridSeconds: 30)
        let reference = await MeetingEnhancer(makeDecoder: makeDecoder, maxTurnSeconds: 60).repairSeams(
            pieces, archives: archives, gridSeconds: 30)

        let joined = try #require(
            MeetingTranscriptSegment(
                id: before.id, source: .system, startSeconds: 25, endSeconds: 45, text: "joined", speakerID: "x"))
        #expect(repaired == [reversed, padded, joined, otherLane])
        #expect(repaired == reference)
    }

    @Test("no turn is joined across a malformed segment")
    func malformedSegmentsSeparateTurns() async throws {
        let recording = try await SavedMeeting(system: [(0.1, 70)])
        defer { recording.remove() }
        let blank = try savedSegment(.system, 30, 30, " ")
        let before = try SeamPiece(25, 30).segment()
        let after = try SeamPiece(30, 45).segment()
        let next = try [SeamPiece(55, 60).segment(), SeamPiece(60, 65).segment()]

        let repaired = await RustMeetingEnhancer(
            makeDecoder: { TextEngine { _ in "joined" } }, maxTurnSeconds: 60
        ).repairSeams(
            [after, blank, before] + next, archives: [.system: recording.systemURL], gridSeconds: 30)

        #expect(Array(repaired.prefix(3)) == [before, blank, after])
        #expect(repaired.dropFirst(3).map { SegmentSummary($0) } == [SegmentSummary(.system, 55, 65, "joined")])
        #expect(repaired.last?.id == next.first?.id)
    }
}

private func savedSegment(
    _ source: MeetingAudioSource, _ start: Double, _ end: Double, _ text: String
) throws -> MeetingTranscriptSegment {
    let saved = """
        {"id":"\(UUID().uuidString)","source":"\(source.rawValue)","startSeconds":\(start),
        "endSeconds":\(end),"text":"\(text)","speakerID":"x"}
        """
    return try JSONDecoder().decode(MeetingTranscriptSegment.self, from: Data(saved.utf8))
}

struct SeamPiece: Sendable {
    let start: Double
    let end: Double
    let speaker: String

    init(_ start: Double, _ end: Double, _ speaker: String = "x") {
        self.start = start
        self.end = end
        self.speaker = speaker
    }

    var summary: SegmentSummary { SegmentSummary(.system, start, end, "piece") }

    func segment() throws -> MeetingTranscriptSegment {
        try #require(
            MeetingTranscriptSegment(
                source: .system, startSeconds: start, endSeconds: end, text: "piece", speakerID: speaker))
    }
}

struct SeamCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let pieces: [SeamPiece]
    let archiveSeconds: Int
    let decodes: Bool
    let expected: [SegmentSummary]

    static let all: [SeamCase] = {
        let cut = [SeamPiece(30, 45), SeamPiece(25, 30)]
        let whole = [SeamPiece(25, 30).summary, SeamPiece(30, 45).summary]
        let untouched = [SeamPiece(20, 30), SeamPiece(30, 40, "y"), SeamPiece(40, 47, "y"), SeamPiece(47, 55, "y")]
        return [
            SeamCase(
                testDescription: "a cut turn is joined", pieces: cut, archiveSeconds: 70, decodes: true,
                expected: [SegmentSummary(.system, 25, 45, "Codex for 320000")]),
            SeamCase(
                testDescription: "a chain longer than one decode is joined in spans",
                pieces: [SeamPiece(0, 30), SeamPiece(30, 60), SeamPiece(60, 70)], archiveSeconds: 70, decodes: true,
                expected: [
                    SegmentSummary(.system, 0, 60, "Codex for 960000"), SeamPiece(60, 70).summary,
                ]),
            SeamCase(
                testDescription: "other touches are not seams", pieces: untouched, archiveSeconds: 70, decodes: true,
                expected: untouched.map(\.summary)),
            SeamCase(
                testDescription: "a short archive keeps the pieces", pieces: cut, archiveSeconds: 35, decodes: true,
                expected: whole),
            SeamCase(
                testDescription: "a failed decode keeps the pieces", pieces: cut, archiveSeconds: 70, decodes: false,
                expected: whole),
        ]
    }()
}

private struct SavedMeeting {
    let root: URL
    let systemURL: URL
    let microphoneURL: URL?

    init(system: [(level: Float, seconds: Int)], microphone: [(level: Float, seconds: Int)] = []) async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "viky-enhancer-\(UUID().uuidString)")
        systemURL = root.appending(path: "system.caf")
        microphoneURL = microphone.isEmpty ? nil : root.appending(path: "microphone.caf")
        let archive = MeetingAudioArchive(systemURL: systemURL, microphoneURL: microphoneURL)
        for (source, spans) in [(MeetingAudioSource.system, system), (MeetingAudioSource.microphone, microphone)] {
            var cursor: Int64 = 0
            for span in spans {
                let samples = [Float](repeating: span.level, count: span.seconds * 16_000)
                try await archive.append(AudioChunk(samples: samples, startSample: cursor), source: source)
                cursor += Int64(samples.count)
            }
        }
        _ = await archive.finish()
    }

    func request(
        knownSpeakers: [MeetingSpeakerProfile] = [], vocabulary: [String] = []
    ) -> MeetingEnhancementRequest {
        var archives = [MeetingAudioSource.system: systemURL]
        archives[.microphone] = microphoneURL
        return MeetingEnhancementRequest(
            archives: archives, diarizerRootDirectory: root, knownSpeakers: knownSpeakers, vocabulary: vocabulary)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private struct LevelLabelling: RustMeetingLabelling, RustMeetingLabeller {
    let decoder: MeetingTurnDecoder

    init(modules: MeetingLabellingModules) {
        decoder = MeetingTurnDecoder(makeDecoder: modules.makeDecoder, vocabulary: modules.vocabulary)
    }

    func load() -> any RustMeetingLabeller { self }
    func makeDiarizer(for source: MeetingAudioSource) -> any RustMeetingDiarizer { LevelDiarizer() }
    func decodeTurn(_ samples: [Float]) async throws -> String { try await decoder.decode(samples) }
}

private struct LevelDiarizer: RustMeetingDiarizer {
    let slotCount = 2
    let frameSeconds = 0.5
    let embedsVoices = true

    func append(_ samples: [Float]) -> [Float] {
        stride(from: 0, to: samples.count, by: 8_000).flatMap { start -> [Float] in
            samples[start] == 0.1 ? [0.9, 0] : [0, 0.9]
        }
    }

    func finish() -> [Float] { [] }
    func embedding(for samples: [Float]) -> [Float] { samples.first == 0.1 ? [1, 0] : [0, 1] }
}

private struct TextEngine: STTEngine {
    let id = ModuleID(rawValue: "scripted-turn-text")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    let text: @Sendable ([Float]) throws -> String

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}

    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, any Error> {
        AsyncThrowingStream { continuation in
            do {
                if case .samples(let samples, _) = audio {
                    continuation.yield(STTResult(text: try text(samples), state: .final))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }
}

private struct NativeReason: LocalizedError {
    var errorDescription: String? { "the decoder lost its model" }
}

private struct ProgressEntry: Equatable {
    let stage: MeetingEnhancementStage
    let fraction: Double
}

private final class ProgressLog: Sendable {
    private let log = Mutex<[ProgressEntry]>([])
    var entries: [ProgressEntry] { log.withLock { $0 } }

    func record(_ stage: MeetingEnhancementStage, _ fraction: Double) {
        log.withLock { $0.append(ProgressEntry(stage: stage, fraction: fraction)) }
    }
}

private func isEnhancementFailure(_ error: any Error, _ message: String) -> Bool {
    guard let failure = error as? EngineFailure else { return false }
    return failure.code == "meeting-enhancement-failed" && failure.message.hasPrefix(message)
        && failure.underlying != nil
}
