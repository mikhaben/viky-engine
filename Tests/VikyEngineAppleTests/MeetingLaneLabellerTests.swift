import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite("Meeting lane labeller")
struct MeetingLaneLabellerTests {
    private static let rate = 16_000

    @Test("a turn crossing the grid edge splits exactly there under one id; a silent window is empty")
    func windowsCarryStableIDsAndExactGridBounds() async throws {
        let script: [ScriptedVoice] = [.init(0, 0, 20), .init(1, 20, 40), .init(0, 45, 58)]
        let lag = 3.0
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .live(gridSeconds: 30),
            diarizer: ScriptedDiarizer(script: script, seconds: 90, lagSeconds: lag),
            embedder: nil, decoder: startDecoder(), knownSpeakers: [], makeID: SequentialIDs().next)

        var outputs: [MeetingLabellerOutput] = []
        for second in 0..<90 {
            outputs += try await labeller.append(timeCodedSamples(from: second, seconds: 1))
            let pending = await labeller.pendingWindowCount
            let retained = await labeller.retainedSampleCount
            #expect(retained <= (pending + 1) * 30 * Self.rate + Int(lag) * Self.rate + 160)
        }
        outputs += try await labeller.finish()

        let windows = outputs.compactMap {
            if case .window(let window) = $0 { return window }
            return nil
        }
        #expect(windows.map(\.index) == [0, 1, 2])
        #expect(windows.map(\.startSeconds) == [0, 30, 60])
        #expect(windows.map(\.endSeconds) == [30, 60, 90])
        let first = windows[0].segments
        let second = windows[1].segments
        #expect(first.map(\.text) == ["t0", "t200"])
        #expect(first.map(\.endSeconds) == [20, 30])
        #expect(second.map(\.text) == ["t300", "t450"])
        #expect(second.map(\.startSeconds) == [30, 45])
        #expect(first[1].speakerID == second[0].speakerID)
        #expect(first[0].speakerID == second[1].speakerID)
        #expect(first[0].speakerID != first[1].speakerID)
        #expect(windows[2].segments.isEmpty)
    }

    @Test("window k waits for the finalized output to reach its end, not for raw audio")
    func windowWaitsForFinalizedFrames() async throws {
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .live(gridSeconds: 30),
            diarizer: ScriptedDiarizer(script: [.init(0, 0, 60)], seconds: 60, lagSeconds: 5),
            embedder: nil, decoder: startDecoder(), knownSpeakers: [])

        var outputs: [MeetingLabellerOutput] = []
        for second in 0..<34 { outputs += try await labeller.append(timeCodedSamples(from: second, seconds: 1)) }
        #expect(await labeller.nextWindowIndex == 0)
        #expect(outputs.isEmpty)
        outputs += try await labeller.append(timeCodedSamples(from: 34, seconds: 1))
        #expect(await labeller.nextWindowIndex == 1)
    }

    @Test("a voice matching a stored profile is remapped once and its turns carry the stored id")
    func matchedVoiceIsRemappedOnce() async throws {
        let script: [ScriptedVoice] = [.init(0, 0, 15), .init(1, 15, 40)]
        let embedder = SlotEmbedder()
        let stored = MeetingSpeakerProfile(id: "stored-b", name: "Bea", embedding: [0, 1])
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .live(gridSeconds: 30),
            diarizer: ScriptedDiarizer(script: script, seconds: 60, lagSeconds: 2),
            embedder: embedder, decoder: MeetingTurnDecoder(makeDecoder: { TurnEngine { _ in "x" } }, vocabulary: []),
            knownSpeakers: [stored], makeID: SequentialIDs().next)

        var outputs: [MeetingLabellerOutput] = []
        for second in 0..<60 {
            let level: Float = second < 15 ? 0.1 : 0.2
            outputs += try await labeller.append([Float](repeating: level, count: Self.rate))
        }
        outputs += try await labeller.finish()

        let remaps = outputs.compactMap { output -> (String, String, String?)? in
            if case .remap(let from, let to, let name) = output { return (from, to, name) }
            return nil
        }
        #expect(remaps.count == 1)
        #expect(remaps.first?.0 == "v2")
        #expect(remaps.first?.1 == "stored-b")
        #expect(remaps.first?.2 == "Bea")
        let segments = outputs.flatMap { output -> [MeetingTranscriptSegment] in
            if case .window(let window) = output { return window.segments }
            return []
        }
        #expect(segments.map(\.speakerID) == ["v1", "stored-b", "stored-b"])
        let speakers = await labeller.speakers()
        #expect(speakers.map(\.id) == ["v1", "stored-b"])
        #expect(speakers.map(\.name) == [nil, "Bea"])
        #expect(speakers.map(\.embedding) == [[1, 0], [0, 1]])
    }

    @Test("a third window waiting for a blocked decoder stops the lane with the backlog cap")
    func backlogBeyondTwoWindowsFails() async throws {
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .live(gridSeconds: 30),
            diarizer: ScriptedDiarizer(script: [.init(0, 0, 120)], seconds: 120, lagSeconds: 0),
            embedder: nil,
            decoder: MeetingTurnDecoder(
                makeDecoder: {
                    TurnEngine { _ in
                        try await Task.sleep(for: .seconds(3_600))
                        return "never"
                    }
                }, vocabulary: []),
            knownSpeakers: [])

        var failure: EngineFailure?
        var fedSeconds = 0
        do {
            for second in 0..<120 {
                _ = try await labeller.append(timeCodedSamples(from: second, seconds: 1))
                fedSeconds = second + 1
            }
        } catch let error as EngineFailure {
            failure = error
        }
        await labeller.cancel()

        #expect(failure?.code == "meeting-labeller-backlog")
        #expect(failure?.message == "labeller backlog cap=2 windows, pending=3")
        #expect(fedSeconds == 89)
    }

    @Test("empty windows behind a blocked decode do not count toward the backlog and are emitted in order")
    func emptyWindowsDoNotCountTowardTheBacklog() async throws {
        let gate = DecodeGate()
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .live(gridSeconds: 30),
            diarizer: ScriptedDiarizer(script: [.init(0, 0, 20)], seconds: 150, lagSeconds: 0),
            embedder: nil,
            decoder: MeetingTurnDecoder(
                makeDecoder: {
                    TurnEngine { _ in
                        await gate.wait()
                        return "x"
                    }
                }, vocabulary: []),
            knownSpeakers: [])

        var outputs: [MeetingLabellerOutput] = []
        for second in 0..<150 { outputs += try await labeller.append(timeCodedSamples(from: second, seconds: 1)) }
        #expect(outputs.isEmpty)
        await gate.open()
        outputs += try await labeller.finish()

        let windows = outputs.compactMap {
            if case .window(let window) = $0 { return window }
            return nil
        }
        #expect(windows.map(\.index) == [0, 1, 2, 3, 4])
        #expect(windows.map(\.segments.count) == [1, 0, 0, 0, 0])
    }

    @Test("every microphone turn is self, and the lane mints no voice ids")
    func microphoneTurnsAreSelf() async throws {
        let ids = SequentialIDs()
        let labeller = MeetingLaneLabeller(
            source: .microphone, mode: .live(gridSeconds: 30),
            diarizer: ScriptedDiarizer(script: [.init(0, 0, 10), .init(1, 12, 25)], seconds: 30, lagSeconds: 1),
            embedder: SlotEmbedder(), decoder: startDecoder(), knownSpeakers: [], makeID: ids.next)

        var outputs: [MeetingLabellerOutput] = []
        for second in 0..<30 { outputs += try await labeller.append(timeCodedSamples(from: second, seconds: 1)) }
        outputs += try await labeller.finish()

        let segments = outputs.flatMap { output -> [MeetingTranscriptSegment] in
            if case .window(let window) = output { return window.segments }
            return []
        }
        #expect(segments.count == 2)
        #expect(segments.allSatisfy { $0.speakerID == MeetingSpeakerProfile.selfID })
        #expect(await labeller.speakers().isEmpty)
        #expect(ids.count == 0)
    }

    @Test("offline mode emits whole turns cut only at 60 s, not at the grid")
    func offlineTurnsAreUncutUpToTheCap() async throws {
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .offline(maxTurnSeconds: 60),
            diarizer: ScriptedDiarizer(script: [.init(0, 0, 150), .init(1, 150, 170)], seconds: 180, lagSeconds: 4),
            embedder: nil, decoder: startDecoder(), knownSpeakers: [], makeID: SequentialIDs().next)

        var outputs: [MeetingLabellerOutput] = []
        for block in 0..<18 {
            outputs += try await labeller.append(timeCodedSamples(from: block * 10, seconds: 10))
            #expect(await labeller.retainedSampleCount <= (60 + 4 + 10) * Self.rate + 160)
        }
        outputs += try await labeller.finish()

        let segments = outputs.flatMap { output -> [MeetingTranscriptSegment] in
            if case .segments(let segments) = output { return segments }
            return []
        }
        #expect(segments.map(\.startSeconds) == [0, 60, 120, 150])
        #expect(segments.map(\.endSeconds) == [60, 120, 150, 170])
        #expect(segments.map(\.speakerID) == ["v1", "v1", "v1", "v2"])
        #expect(segments.map(\.text) == ["t0", "t600", "t1200", "t1500"])
    }

    @Test("offline, a finished turn is released during the silence after it and retention stays one block")
    func offlineSilenceAfterATurnIsNotRetained() async throws {
        let lag = 4.0
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .offline(maxTurnSeconds: 60),
            diarizer: ScriptedDiarizer(script: [.init(0, 0, 50)], seconds: 3_600, lagSeconds: lag),
            embedder: nil, decoder: startDecoder(), knownSpeakers: [], makeID: SequentialIDs().next)

        var released: [MeetingTranscriptSegment] = []
        for block in 0..<12 {
            released += segments(in: try await labeller.append(timeCodedSamples(from: block * 300, seconds: 300)))
            let retained = await labeller.retainedSampleCount
            try #require(retained <= (300 + Int(lag)) * Self.rate + 160, "block \(block): retained=\(retained)")
        }
        let atFinish = segments(in: try await labeller.finish())

        #expect(released.map(\.startSeconds) == [0])
        #expect(released.map(\.endSeconds) == [50])
        #expect(atFinish.isEmpty)
    }

    @Test("offline, a blip an hour after a turn neither stretches that turn nor becomes one")
    func offlineDistantBlipDoesNotStretchATurn() async throws {
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .offline(maxTurnSeconds: 60),
            diarizer: ScriptedDiarizer(
                script: [.init(0, 0, 50), .init(0, 3_000, 3_000.2)], seconds: 3_600, lagSeconds: 4),
            embedder: nil, decoder: startDecoder(), knownSpeakers: [], makeID: SequentialIDs().next)

        var outputs: [MeetingLabellerOutput] = []
        for block in 0..<12 {
            outputs += try await labeller.append(timeCodedSamples(from: block * 300, seconds: 300))
        }
        outputs += try await labeller.finish()

        #expect(segments(in: outputs).map(\.startSeconds) == [0])
        #expect(segments(in: outputs).map(\.endSeconds) == [50])
    }

    @Test("offline, a final turn the diarizer's flush runs past the audio is clipped to the audio end")
    func offlineFinalTurnIsClippedToTheAudio() async throws {
        let decoded = Mutex<[Int]>([])
        let labeller = MeetingLaneLabeller(
            source: .system, mode: .offline(maxTurnSeconds: 60),
            diarizer: ScriptedDiarizer(
                script: [.init(0, 0, 9.71), .init(1, 9.71, 10.02)], seconds: 10.02, lagSeconds: 1,
                finishOverrunFrames: 2),
            embedder: nil,
            decoder: MeetingTurnDecoder(
                makeDecoder: {
                    TurnEngine { samples in
                        decoded.withLock { $0.append(samples.count) }
                        guard samples.count >= 4_800 else {
                            throw EngineFailure(
                                module: .stt, kind: .recoverable, code: "stt-audio-too-short", message: "scripted")
                        }
                        return "x"
                    }
                }, vocabulary: []),
            knownSpeakers: [], makeID: SequentialIDs().next)

        var outputs = try await labeller.append([Float](repeating: 0.1, count: 10 * Self.rate))
        outputs += try await labeller.finish()

        #expect(segments(in: outputs).map(\.startSeconds) == [0])
        #expect(segments(in: outputs).map(\.endSeconds) == [10])
        #expect(decoded.withLock { $0 } == [10 * Self.rate])
    }

    private func segments(in outputs: [MeetingLabellerOutput]) -> [MeetingTranscriptSegment] {
        outputs.flatMap { output -> [MeetingTranscriptSegment] in
            if case .segments(let segments) = output { return segments }
            return []
        }
    }

    /// Returns "t<tenths of a second>" of the turn's first sample.
    private func startDecoder() -> MeetingTurnDecoder {
        MeetingTurnDecoder(
            makeDecoder: {
                TurnEngine { samples in "t\(Int(((samples.first ?? 0) / 1e-4).rounded()))" }
            }, vocabulary: [])
    }

    /// Each sample's value encodes its tenth of a second on the lane timeline.
    private func timeCodedSamples(from second: Int, seconds: Int) -> [Float] {
        let first = second * Self.rate
        return (first..<(first + seconds * Self.rate)).map { Float($0 / 1_600) * 1e-4 }
    }
}

struct ScriptedVoice: Sendable {
    let slot: Int
    let start: Double
    let end: Double
    init(_ slot: Int, _ start: Double, _ end: Double) {
        self.slot = slot
        self.start = start
        self.end = end
    }
}

/// Releases a fixed two-slot probability matrix as audio arrives, holding back `lagSeconds`.
/// `finishOverrunFrames` makes `finish` release that many frames past the audio, as FluidAudio's
/// flush can.
actor ScriptedDiarizer: MeetingStreamingDiarizer {
    nonisolated let slotCount = 2
    nonisolated let frameSeconds = 0.01
    private let matrix: [Float]
    private let lagFrames: Int
    private let finishOverrunFrames: Int
    private var appendedSamples = 0
    private var released = 0
    private(set) var appendCalls = 0

    init(script: [ScriptedVoice], seconds: Double, lagSeconds: Double, finishOverrunFrames: Int = 0) {
        self.finishOverrunFrames = finishOverrunFrames
        let frames = Int((seconds * 100).rounded())
        var matrix = [Float](repeating: 0.05, count: frames * 2)
        for voice in script {
            for frame in Int((voice.start * 100).rounded())..<Int((voice.end * 100).rounded()) {
                matrix[frame * 2 + voice.slot] = 0.9
            }
        }
        self.matrix = matrix
        self.lagFrames = Int((lagSeconds * 100).rounded())
    }

    func append(_ samples: [Float]) -> [Float] {
        appendCalls += 1
        appendedSamples += samples.count
        return release(upTo: appendedSamples / 160 - lagFrames)
    }

    func finish() -> [Float] {
        release(upTo: (appendedSamples + 159) / 160 + finishOverrunFrames)
    }

    private func release(upTo frames: Int) -> [Float] {
        let upper = min(frames, matrix.count / 2)
        guard upper > released else { return [] }
        defer { released = upper }
        return Array(matrix[(released * 2)..<(upper * 2)])
    }
}

/// Returns [1, 0] for audio at level 0.1 and [0, 1] otherwise.
actor SlotEmbedder: MeetingSpeakerEmbedder {
    private(set) var calls = 0
    func embedding(for samples: [Float]) -> [Float] {
        calls += 1
        return samples.first == 0.1 ? [1, 0] : [0, 1]
    }
}

/// A batch decoder whose text comes from a closure over the turn's samples.
struct TurnEngine: STTEngine {
    let id = ModuleID(rawValue: "scripted-turn")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    let text: @Sendable ([Float]) async throws -> String

    init(text: @escaping @Sendable ([Float]) async throws -> String) { self.text = text }

    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                guard case .samples(let samples, _) = audio else { return continuation.finish() }
                do {
                    continuation.yield(STTResult(text: try await text(samples), state: .final))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

final class SequentialIDs: Sendable {
    private let counter = Mutex(0)
    var count: Int { counter.withLock { $0 } }
    var next: @Sendable () -> String {
        {
            self.counter.withLock {
                $0 += 1
                return "v\($0)"
            }
        }
    }
}

/// Holds every decode until `open()`.
actor DecodeGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
