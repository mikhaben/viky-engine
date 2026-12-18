import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleMeeting

@Suite("Meeting inputs still opening when the meeting ends", .timeLimit(.minutes(1)))
struct MeetingCaptureOpeningTests {
    @Test(
        "a meeting settles after the input caught mid-open is closed, and the next meeting keeps its inputs",
        arguments: MeetingAudioSource.allCases, [true, false])
    func settlementWaitsForTheOpeningInput(source: MeetingAudioSource, cancels: Bool) async throws {
        let inputs = OpeningInputs(holding: source)
        let session = inputs.makeSession()
        let starting = Task { try await session.start(request) }
        await inputs.held.waitUntilHeld()

        let hasSettled = Mutex(false)
        let ending = Task {
            let result = cancels ? await session.cancel() : await session.stop()
            hasSettled.withLock { $0 = true }
            return result
        }
        await inputs.microphone.waitForClosings(1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(hasSettled.withLock { $0 } == false, "the meeting reported its end while an input could still open")

        await inputs.held.release()
        let result = await ending.value
        #expect(result.state == (cancels ? .cancelled : .partial))
        #expect(await inputs.system.isOpen == false)
        #expect(await inputs.microphone.isOpen == false)
        #expect(await inputs.microphone.openings == (source == .microphone ? 1 : 0))
        let failure = await #expect(throws: EngineFailure.self) { try await starting.value }
        #expect(failure?.code == "meeting-start-cancelled")

        let closings = await [inputs.system.closings, inputs.microphone.closings]
        try await session.start(request)
        await inputs.system.push()
        await inputs.microphone.push()
        #expect(await inputs.system.isOpen)
        #expect(await inputs.microphone.isOpen)
        #expect(await [inputs.system.closings, inputs.microphone.closings] == closings)
        #expect(await session.stop().state == .completed)
    }

    @Test(
        "a cancelled start closes the input that opens late and fails the meeting",
        arguments: MeetingAudioSource.allCases)
    func cancelledStartLeavesNoInputOpen(source: MeetingAudioSource) async {
        let inputs = OpeningInputs(holding: source)
        let session = inputs.makeSession()
        let starting = Task { try await session.start(request) }
        await inputs.held.waitUntilHeld()

        starting.cancel()
        await inputs.held.release()

        await #expect(throws: CancellationError.self) { try await starting.value }
        #expect(await inputs.system.isOpen == false)
        #expect(await inputs.microphone.isOpen == false)
        #expect(await session.stop().state == .failed)
    }

    private var request: MeetingStartRequest {
        MeetingStartRequest(
            systemAudioURL: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            archivesAudio: false)
    }
}

private struct OpeningInputs {
    let system: OpeningDevice
    let microphone: OpeningDevice
    let held: OpeningDevice

    init(holding source: MeetingAudioSource) {
        system = OpeningDevice(holdsFirstOpening: source == .system)
        microphone = OpeningDevice(holdsFirstOpening: source == .microphone)
        held = source == .system ? system : microphone
    }

    func makeSession() -> MeetingSession {
        let lane = MeetingSTTLane(engine: SpokenWordsSTT(), windowSeconds: 30)
        return MeetingSession(
            modules: .init(
                system: OpeningSystem(device: system), microphone: OpeningMicrophone(device: microphone),
                systemSTT: lane, microphoneSTT: lane),
            archiveFactory: { MeetingAudioArchive(systemURL: $0.systemAudioURL) },
            clock: { 10 })
    }
}

private struct OpeningSystem: SystemAudioInput {
    let device: OpeningDevice

    func start() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<SystemAudioEvent, Error>.makeStream()
        await device.open { packet in
            guard let packet else { return continuation.finish() }
            continuation.yield(.packet(packet))
        }
        return stream
    }

    func stop() async { await device.close() }
}

private struct OpeningMicrophone: MeetingMicrophoneInput {
    let device: OpeningDevice

    func startMeetingCapture(
        device selection: AudioDeviceSelection
    ) async throws -> AsyncThrowingStream<MeetingCapturePacket, Error> {
        let (stream, continuation) = AsyncThrowingStream<MeetingCapturePacket, Error>.makeStream()
        await device.open { packet in
            guard let packet else { return continuation.finish() }
            continuation.yield(packet)
        }
        return stream
    }

    func stopMeetingCapture() async { await device.close() }
}

private actor OpeningDevice {
    typealias Delivery = @Sendable (MeetingCapturePacket?) -> Void

    private var holdsOpening: Bool
    private var held: CheckedContinuation<Void, Never>?
    private var delivery: Delivery?
    private(set) var openings = 0
    private(set) var closings = 0
    var isOpen: Bool { delivery != nil }

    init(holdsFirstOpening: Bool) { holdsOpening = holdsFirstOpening }

    func open(_ delivery: @escaping Delivery) async {
        if holdsOpening {
            holdsOpening = false
            await withCheckedContinuation { held = $0 }
        }
        openings += 1
        self.delivery = delivery
    }

    func close() {
        closings += 1
        delivery?(nil)
        delivery = nil
    }

    func push() {
        delivery?(
            MeetingCapturePacket(
                chunk: AudioChunk(samples: Array(repeating: 0.25, count: 16_000), startSample: 0),
                captureStartSeconds: 10, captureEndSeconds: 11))
    }

    func release() {
        held?.resume()
        held = nil
    }

    func waitUntilHeld() async {
        while held == nil { await Task.yield() }
    }

    func waitForClosings(_ count: Int) async {
        while closings < count { await Task.yield() }
    }
}

private struct SpokenWordsSTT: STTEngine {
    let id = ModuleID(rawValue: "spoken-words")
    let capabilities = STTCapabilities(streaming: true, wantsSampleRate: 16_000)
    func isAvailable() async -> Bool { true }
    func prepare() async throws(EngineFailure) {}
    func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        AsyncThrowingStream { continuation in
            Task {
                if case .stream(let chunks, _) = audio { for await _ in chunks {} }
                continuation.yield(STTResult(text: "spoken words here", state: .final))
                continuation.finish()
            }
        }
    }
}
