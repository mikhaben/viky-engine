import AVFoundation
import Darwin
import FluidAudio
import Foundation
import Testing
import VikyEngineAppleDiarization
import VikyEngineCore

@testable import VikyEngineAppleMeeting

/// Real-model probe: installs Nemotron 3 and the pyannote embedder into a temporary FluidAudio
/// root through the real provisioners (~213 MB on the first run), then labels synthetic two-voice
/// meetings. Opt-in: `VIKY_DIARIZATION_PROBE=1 swift test --filter NemotronDiarizationProbe`.
@Suite(
    "Nemotron diarization probe",
    .enabled(if: ProcessInfo.processInfo.environment["VIKY_DIARIZATION_PROBE"] == "1"),
    .serialized)
struct NemotronDiarizationProbeTests {
    private static let rate = 16_000
    /// Kept between runs so a rerun does not download again; it lives under the temp directory,
    /// never in the app's Application Support.
    private static let root = FileManager.default.temporaryDirectory.appending(path: "viky-diarization-probe")
    private static let durations: [Double] = [8, 7, 9, 6, 10, 7, 8, 9, 6, 8]
    private static let gaps: [Double] = [0.5, 1.0, 0.7, 0.8, 0.6, 0.9, 0.5, 1.0, 0.75]

    @Test func labelsTwoSyntheticVoices() async throws {
        guard let (voiceA, voiceB) = Self.pickVoices() else {
            print("PROBE skipped: fewer than two English voices from `say -v ?` of distinct timbre")
            return
        }
        print("PROBE voices A=\(voiceA) B=\(voiceB)")
        let (nemotronRoot, pyannoteDirectory) = try await Self.installModels()
        let work = FileManager.default.temporaryDirectory.appending(path: "viky-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let speechA = try Self.synthesize(Self.paragraphA, voice: voiceA, in: work, name: "a")
        let speechB = try Self.synthesize(Self.paragraphB, voice: voiceB, in: work, name: "b")
        let (meeting, truth) = Self.script(a: speechA, b: speechB, total: 90)
        print("PROBE script turns=\(truth.count) seconds=90")

        // (1) Live labeller on the real Nemotron host and WeSpeaker embedder.
        let loadStart = ContinuousClock.now
        let backend = try await MeetingLabellingBackend.production(nemotronRoot, pyannoteDirectory)
        print("PROBE backend load=\(ContinuousClock.now - loadStart)")
        let embedderFactory = try #require(backend.makeEmbedder, "the embedder did not load")
        let live = MeetingLaneLabeller(
            source: .system, mode: .live(gridSeconds: MeetingSession.labelGridSeconds),
            diarizer: try await backend.makeDiarizer(), embedder: try await embedderFactory(),
            decoder: Self.stubDecoder(), knownSpeakers: [])
        var outputs: [MeetingLabellerOutput] = []
        let liveStart = ContinuousClock.now
        var offset = 0
        while offset < meeting.count {
            let count = min(8_000, meeting.count - offset)
            outputs += try await live.append(Array(meeting[offset..<(offset + count)]))
            offset += count
        }
        outputs += try await live.finish()
        let liveElapsed = ContinuousClock.now - liveStart
        let windows = outputs.compactMap { output -> MeetingLabelledWindow? in
            if case .window(let window) = output { return window }
            return nil
        }
        let liveSegments = windows.flatMap(\.segments)
        let liveIDs = Self.orderedIDs(liveSegments)
        let liveAccuracy = Self.boundaryAccuracy(liveSegments, truth: truth)
        let liveSpeakers = await live.speakers()
        print("PROBE live windows=\(windows.map(\.index)) segments=\(liveSegments.count) ids=\(liveIDs.count)")
        print(
            "PROBE live boundaries within 1.0 s: \(liveAccuracy.hits)/\(liveAccuracy.total) = \(liveAccuracy.fraction)")
        print(
            "PROBE live turns: "
                + liveSegments.map {
                    String(
                        format: "%@ %.2f-%.2f", Self.label($0.speakerID, in: liveIDs), $0.startSeconds, $0.endSeconds)
                }.joined(separator: ", "))
        print("PROBE live wall=\(liveElapsed) per audio second=\(Self.seconds(liveElapsed) / 90) s")
        if liveSpeakers.count == 2 {
            print(
                "PROBE live A↔B embedding distance=\(Self.distance(liveSpeakers[0].embedding, liveSpeakers[1].embedding))"
            )
        }

        #expect(liveIDs.count == 2)
        #expect(liveAccuracy.fraction >= 0.9)
        #expect(windows.map(\.index) == [0, 1, 2])

        // (2) The offline pass on the same audio written as an archive.
        let archiveURL = work.appending(path: "system.caf")
        let archive = MeetingAudioArchive(systemURL: archiveURL)
        try await archive.append(AudioChunk(samples: meeting, startSample: 0), source: .system)
        _ = await archive.finish()
        let offlineStart = ContinuousClock.now
        let offline = try await MeetingEnhancer(makeDecoder: { ProbeStubEngine() }, maxTurnSeconds: 60).run(
            MeetingEnhancementRequest(
                archives: [.system: archiveURL], diarizerRootDirectory: nemotronRoot,
                embedderModelsDirectory: pyannoteDirectory),
            progress: { _, _ in })
        let offlineIDs = Self.orderedIDs(offline.segments)
        let offlineAccuracy = Self.boundaryAccuracy(offline.segments, truth: truth)
        print(
            "PROBE offline wall=\(ContinuousClock.now - offlineStart) segments=\(offline.segments.count) ids=\(offlineIDs.count)"
        )
        print(
            "PROBE offline boundaries within 1.0 s: \(offlineAccuracy.hits)/\(offlineAccuracy.total) = \(offlineAccuracy.fraction)"
        )
        #expect(offlineIDs.count == 2)

        // (3) Voice A alone, 40 s, with A's run-1 profile stored: the remap to A's id must fire.
        let firstID = try #require(liveSegments.first?.speakerID)
        let profileA = try #require(liveSpeakers.first { $0.id == firstID }, "voice A got no embedding in run 1")
        let storedA = MeetingSpeakerProfile(id: "stored-a", name: "A", embedding: profileA.embedding)
        let distractor = liveSpeakers.first { $0.id != firstID }.map {
            MeetingSpeakerProfile(id: "stored-b", name: "B", embedding: $0.embedding)
        }
        let soloA = try Self.synthesize(Self.paragraphC, voice: voiceA, in: work, name: "c")
        let second = Array(soloA.prefix(40 * Self.rate))
        let recall = MeetingLaneLabeller(
            source: .system, mode: .live(gridSeconds: MeetingSession.labelGridSeconds),
            diarizer: try await backend.makeDiarizer(), embedder: try await embedderFactory(),
            decoder: Self.stubDecoder(), knownSpeakers: [storedA] + (distractor.map { [$0] } ?? []))
        var recallOutputs: [MeetingLabellerOutput] = []
        offset = 0
        while offset < second.count {
            let count = min(8_000, second.count - offset)
            recallOutputs += try await recall.append(Array(second[offset..<(offset + count)]))
            offset += count
        }
        recallOutputs += try await recall.finish()
        let remaps = recallOutputs.compactMap { output -> String? in
            if case .remap(_, let to, _) = output { return to }
            return nil
        }
        let recallSpeakers = await recall.speakers()
        for speaker in recallSpeakers {
            print(
                "PROBE recall voice id=\(speaker.id == "stored-a" || speaker.id == "stored-b" ? speaker.id : "new") distance-to-A=\(Self.distance(speaker.embedding, storedA.embedding))"
            )
        }
        print("PROBE recall remaps=\(remaps)")
        #expect(remaps == ["stored-a"])
        print("PROBE peak footprint=\(Self.peakFootprintMB()) MB")
    }

    // MARK: - Models

    private static func installModels() async throws -> (URL, URL) {
        let nemotron = NemotronDiarizerProvisioner(rootDirectory: root)
        if await !nemotron.isInstalled(model: NemotronDiarizerProvisioner.preset) {
            for try await _ in nemotron.install(model: NemotronDiarizerProvisioner.preset) {}
        }
        let pyannoteDirectory = root.appending(path: Repo.diarizer.folderName)
        let pyannote = DiarizerProvisioner(modelsDirectory: pyannoteDirectory)
        if await !pyannote.isInstalled(model: "pyannote") {
            for try await _ in pyannote.install(model: "pyannote") {}
        }
        #expect(await nemotron.isInstalled(model: NemotronDiarizerProvisioner.preset))
        #expect(await pyannote.isInstalled(model: "pyannote"))
        return (root, pyannoteDirectory)
    }

    // MARK: - Synthetic meeting

    private static func pickVoices() -> (String, String)? {
        guard let listing = try? run("/usr/bin/say", ["-v", "?"]) else { return nil }
        let installed = Set(
            listing.split(separator: "\n").compactMap { line -> String? in
                guard line.contains("en_") else { return nil }
                return line.components(separatedBy: "  ").first?.trimmingCharacters(in: .whitespaces)
            })
        let female = ["Samantha", "Karen", "Moira", "Tessa", "Kathy"].first { installed.contains($0) }
        let male = ["Daniel", "Fred", "Ralph", "Rishi", "Albert"].first { installed.contains($0) }
        guard let female, let male else { return nil }
        return (female, male)
    }

    /// `say` to AIFF, then `afconvert` to 16 kHz mono Float32.
    private static func synthesize(_ text: String, voice: String, in directory: URL, name: String) throws -> [Float] {
        let aiff = directory.appending(path: "\(name).aiff")
        let wav = directory.appending(path: "\(name).wav")
        _ = try run("/usr/bin/say", ["-v", voice, "-o", aiff.path, text])
        _ = try run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEF32@16000", "-c", "1", aiff.path, wav.path])
        let file = try AVAudioFile(forReading: wav)
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// Alternating A/B turns of `durations` seconds separated by `gaps`, cut from each voice's
    /// speech in order, padded with silence to `total` seconds. Returns the audio and the true turns.
    private static func script(a: [Float], b: [Float], total: Double) -> (
        [Float], [(voice: Int, start: Double, end: Double)]
    ) {
        var audio: [Float] = []
        var truth: [(voice: Int, start: Double, end: Double)] = []
        var cursors = [0, 0]
        let sources = [a, b]
        for (index, duration) in durations.enumerated() {
            let voice = index % 2
            let count = Int(duration * Double(rate))
            let start = Double(audio.count) / Double(rate)
            let from = min(cursors[voice], sources[voice].count)
            let slice = sources[voice][from..<min(from + count, sources[voice].count)]
            audio += slice
            audio += [Float](repeating: 0, count: count - slice.count)
            cursors[voice] += count
            truth.append((voice, start, Double(audio.count) / Double(rate)))
            if index < gaps.count { audio += [Float](repeating: 0, count: Int(gaps[index] * Double(rate))) }
        }
        audio += [Float](repeating: 0, count: max(0, Int(total * Double(rate)) - audio.count))
        return (audio, truth)
    }

    // MARK: - Measures

    private static func orderedIDs(_ segments: [MeetingTranscriptSegment]) -> [String] {
        var ids: [String] = []
        for segment in segments.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            if let id = segment.speakerID, !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    /// For each true speaker change (every turn after the first), whether a labelled segment of a
    /// different speaker than the one before it starts within 1.0 s of the true turn start.
    private static func boundaryAccuracy(
        _ segments: [MeetingTranscriptSegment], truth: [(voice: Int, start: Double, end: Double)]
    ) -> (hits: Int, total: Int, fraction: Double) {
        let ordered = segments.sorted { $0.startSeconds < $1.startSeconds }
        var changes: [Double] = []
        for (previous, next) in zip(ordered, ordered.dropFirst()) where previous.speakerID != next.speakerID {
            changes.append(next.startSeconds)
        }
        let boundaries = truth.dropFirst().map(\.start)
        let hits = boundaries.filter { boundary in changes.contains { abs($0 - boundary) <= 1.0 } }.count
        return (hits, boundaries.count, boundaries.isEmpty ? 1 : Double(hits) / Double(boundaries.count))
    }

    private static func label(_ id: String?, in ids: [String]) -> String {
        guard let id, let index = ids.firstIndex(of: id) else { return "?" }
        return "S\(index + 1)"
    }

    private static func distance(_ left: [Float], _ right: [Float]) -> Float {
        MeetingSpeakerMatcher.cosineDistance(left, right) ?? .nan
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func peakFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return .nan }
        return Double(info.ledger_phys_footprint_peak) / 1_048_576
    }

    private static func stubDecoder() -> MeetingTurnDecoder {
        MeetingTurnDecoder(makeDecoder: { ProbeStubEngine() }, vocabulary: [])
    }

    @discardableResult
    private static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw EngineFailure(
                module: .stt, kind: .recoverable, code: "probe-tool-failed",
                message: "\(path) exited \(process.terminationStatus)")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static let paragraphA = """
        The harbour was quiet that morning, and the fishing boats rocked gently against the old stone wall. \
        Maria walked along the pier with a notebook, counting the crates that had arrived overnight. \
        She had promised the committee a full inventory before noon, and the numbers did not add up. \
        Three crates of oranges were missing, and a fourth was labelled for a village that no longer existed. \
        She wrote everything down carefully, because the auditors would ask about every single line. \
        Later she would call the shipping office and ask them to check the manifest again. \
        The gulls circled above her, loud and impatient, waiting for someone to drop a sandwich. \
        By eleven o'clock the sun was high, and the smell of salt and diesel filled the air. \
        She sat on a bollard, drank the last of her coffee, and started the second page of the list.
        """

    private static let paragraphB = """
        Our quarterly results came in slightly above the forecast, which is good news for the whole team. \
        Revenue from the new subscription tier grew by eleven percent compared with the previous quarter. \
        However, the cost of cloud infrastructure also increased, mostly because of the migration project. \
        I would like each department to review its budget and send me a short summary by Friday. \
        We should also discuss hiring, since the support queue has grown faster than we expected. \
        Please remember that the office will be closed next Monday for the regional holiday. \
        If you have questions about the new expense policy, the finance team is happy to help. \
        Finally, thank you all for the extra effort during the launch, it really made a difference. \
        Let us schedule a follow up meeting in two weeks to see where we stand on these items.
        """

    private static let paragraphC = """
        The library opened its new reading room last spring, and it quickly became the busiest place in town. \
        Students came in the afternoon with laptops and headphones, while retired teachers preferred the mornings. \
        The librarian kept a small table near the window for local history books and old photographs. \
        Every Thursday evening a volunteer read stories aloud to children who gathered on colourful cushions. \
        Nobody expected the room to be so popular, and the council is already discussing a second one.
        """
}

private struct ProbeStubEngine: STTEngine {
    let id = ModuleID(rawValue: "probe-stub")
    let capabilities = STTCapabilities(streaming: false, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(STTResult(text: "x", state: .final))
            continuation.finish()
        }
    }
}
