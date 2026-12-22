import Foundation
import Synchronization
import VikyEngineAppleMeeting
import VikyEngineAppleSTTSupport
import VikyEngineCore
import VikyRust
import VikyRustAppleMeeting

private let rate = 16_000
private let packetSamples = 1_600
private let openingPackets = 10
private let origin = 10.0
private let diarizerFrameSamples = 1_280

@Sendable func runPerfMeeting() async throws {
    for minutes in [10, 30] {
        for labelled in [false, true] { try await measureMeeting(minutes: minutes, labelled: labelled) }
    }
    try await measureMeeting(minutes: 10, labelled: false, quietSystem: true)
}

@Sendable func runPerfMeetingLong() async throws {
    try await measureMeeting(minutes: 120, labelled: false)
}

private func measureMeeting(minutes: Int, labelled: Bool, quietSystem: Bool = false) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "viky-perf-meeting-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let stage = MeetingStage(packets: minutes * 60 * rate / packetSamples)
    let speech = [ScriptedSpeech(shape: quietSystem ? .silence : .sentences), ScriptedSpeech(shape: .sentences)]
    let turns = ScriptedSpeech(shape: .sentences)
    let labelling = labelled ? FixtureLabelling(turns: turns) : nil
    let lanes = speech.map {
        RustMeetingSTTLane(
            engine: RustLocalSTTEngine(recognizer: $0.recognizer(), streaming: true), windowSeconds: 30)
    }
    let apple = RustMeetingModules(
        apple: MeetingSession.Modules(
            system: StagedSystemInput(stage: stage, isQuiet: quietSystem), microphone: StagedMicrophone(stage: stage),
            systemSTT: MeetingSTTLane(engine: lanes[0].engine, windowSeconds: 30),
            microphoneSTT: MeetingSTTLane(engine: lanes[1].engine, windowSeconds: 30)))
    let modules = RustMeetingModules(
        systemCapture: apple.systemCapture, microphone: apple.microphone, systemSTT: lanes[0],
        microphoneSTT: lanes[1], archives: apple.archives, labelling: labelling)
    let session = try RustMeetingSession(modules: modules, clock: { origin + stage.seconds })
    let events = await session.events()
    let counts = Task {
        var counts: [String: Int] = [:]
        for await event in events {
            counts[name(of: event), default: 0] += 1
            if case .finished = event { break }
        }
        return counts
    }

    let before = try ProcessUsage.read()
    let started = ContinuousClock.now
    var footprints: [UInt64] = []
    var result: MeetingResult?
    let systemURL = root.appending(path: "system.caf")
    let tally = try await AllocationTally.during {
        try await session.start(
            MeetingStartRequest(
                systemAudioURL: systemURL, microphoneAudioURL: root.appending(path: "microphone.caf")))
        for quarter in 1...4 {
            try await stage.reached(quarter: quarter)
            footprints.append(try ProcessUsage.read().footprint)
        }
        result = await session.stop()
    }
    let after = try ProcessUsage.read()
    try expect(
        result?.state == .completed,
        "the meeting ended \(String(describing: result?.state)): \(result?.sourceFailures ?? [:])")
    let seconds = Double(minutes * 60)
    let archived = try FileManager.default.attributesOfItem(atPath: systemURL.path)[.size] as? Int ?? 0
    let passes = speech.map(\.load.passes).reduce(0, +)
    let summary = await counts.value
    PerfRow("meeting", "\(minutes)min-labelled=\(labelled)-quiet=\(quietSystem)", per: "audio-second", units: seconds)
        .report([
            ("instructions", rounded(Double(after.instructions - before.instructions) / seconds)),
            ("cpu_us", rounded(Double(after.cpuNanoseconds - before.cpuNanoseconds) / 1_000 / seconds)),
            ("switches", rounded(Double(after.contextSwitches - before.contextSwitches) / seconds)),
            ("allocations", rounded(Double(tally.count) / seconds)),
            ("allocated_bytes", rounded(Double(tally.bytes) / seconds)),
            ("wall_s", rounded((ContinuousClock.now - started) / .seconds(1))),
            ("footprint_mb_by_quarter", footprints.map { rounded(Double($0) / 1_048_576) }.joined(separator: ",")),
            ("archive_bytes_per_lane", rounded(Double(archived) / seconds)),
            ("live_encoder_passes", rounded(Double(passes) / seconds)),
            ("turn_encoder_passes", rounded(Double(turns.load.passes) / seconds)),
            ("diarized_seconds", rounded((labelling?.diarizedSeconds ?? 0) / seconds)),
            ("segments", "\(result?.segments.count ?? 0)"),
            ("events", summary.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")),
        ])
}

private func name(of event: MeetingEvent) -> String {
    "\(event)".split(separator: "(").first.map(String.init) ?? "unknown"
}

private final class MeetingStage: Sendable {
    let packets: Int
    private let progress = Mutex(0)
    private let isStopped = Mutex(false)

    init(packets: Int) { self.packets = packets }

    var seconds: Double { Double(progress.withLock { $0 } * packetSamples) / Double(rate) }

    func packet(_ index: Int, isQuiet: Bool = false) async throws -> MeetingCapturePacket {
        if index.isMultiple(of: 5) { try await Task.sleep(for: .milliseconds(1)) }
        progress.withLock { $0 = max($0, index + 1) }
        let start = origin + Double(index * packetSamples) / Double(rate)
        return MeetingCapturePacket(
            chunk: AudioChunk(
                samples: isQuiet && index >= openingPackets
                    ? [Float](repeating: 0, count: packetSamples) : positionedChunk(at: index * packetSamples),
                startSample: 0),
            captureStartSeconds: start, captureEndSeconds: start + Double(packetSamples) / Double(rate))
    }

    func stop() { isStopped.withLock { $0 = true } }

    func stopped() async {
        while !isStopped.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func reached(quarter: Int) async throws {
        while progress.withLock({ $0 }) < packets * quarter / 4 { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private actor StagedSystemInput: SystemAudioInput {
    private let stage: MeetingStage
    private let isQuiet: Bool

    init(stage: MeetingStage, isQuiet: Bool) {
        self.stage = stage
        self.isQuiet = isQuiet
    }

    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, any Error> {
        let (stage, isQuiet) = (stage, isQuiet)
        let next = Mutex(0)
        return AsyncThrowingStream(unfolding: {
            let index = next.withLock { next in
                defer { next += 1 }
                return next
            }
            guard index < stage.packets else {
                await stage.stopped()
                return nil
            }
            return .packet(try await stage.packet(index, isQuiet: isQuiet))
        })
    }

    func stop() async { stage.stop() }
}

private actor StagedMicrophone: MeetingMicrophoneInput {
    private let stage: MeetingStage

    init(stage: MeetingStage) { self.stage = stage }

    func startMeetingCapture(
        device: AudioDeviceSelection
    ) async throws -> AsyncThrowingStream<MeetingCapturePacket, any Error> {
        let stage = stage
        let next = Mutex(0)
        return AsyncThrowingStream(unfolding: {
            let index = next.withLock { next in
                defer { next += 1 }
                return next
            }
            guard index < stage.packets else {
                await stage.stopped()
                return nil
            }
            return try await stage.packet(index)
        })
    }

    func stopMeetingCapture() async { stage.stop() }
}

private final class FixtureLabelling: RustMeetingLabelling, RustMeetingLabeller {
    let turns: ScriptedSpeech
    private let engine: RustLocalSTTEngine
    private let diarized = Mutex(0)

    init(turns: ScriptedSpeech) {
        self.turns = turns
        engine = RustLocalSTTEngine(recognizer: turns.recognizer())
    }

    var diarizedSeconds: Double { Double(diarized.withLock { $0 }) / Double(rate) }

    func load() async throws -> any RustMeetingLabeller { self }

    func makeDiarizer(for source: MeetingAudioSource) async throws -> any RustMeetingDiarizer {
        FixtureDiarizer { count in self.diarized.withLock { $0 += count } }
    }

    func decodeTurn(_ samples: [Float]) async throws -> String {
        var text = ""
        for try await result in engine.transcribe(.samples(samples, sampleRate: Double(rate))) { text = result.text }
        return text
    }
}

private actor FixtureDiarizer: RustMeetingDiarizer {
    nonisolated let slotCount = 4
    nonisolated let frameSeconds = Double(diarizerFrameSamples) / Double(rate)
    nonisolated let embedsVoices = false
    private let count: @Sendable (Int) -> Void
    private var pending = 0
    private var frame = 0

    init(count: @escaping @Sendable (Int) -> Void) { self.count = count }

    func append(_ samples: [Float]) async throws -> [Float] {
        count(samples.count)
        pending += samples.count
        var values: [Float] = []
        while pending >= diarizerFrameSamples {
            pending -= diarizerFrameSamples
            let speaking = (frame / 100) % 2
            values += (0..<slotCount).map { $0 == speaking && frame % 100 > 6 ? 0.95 : 0.02 }
            frame += 1
        }
        return values
    }

    func finish() async throws -> [Float] { [] }

    func embedding(for samples: [Float]) async throws -> [Float] { [] }
}
