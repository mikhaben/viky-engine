import AudioToolbox
import Testing
import VikyEngineCore

@testable import VikyEngineAppleAudio

@Suite struct AppleMeetingMicrophoneInputTests {
    @Test func callbackHostTimeBecomesCaptureRange() {
        let chunk = AudioChunk(samples: [0.1, 0.2, 0.3, 0.4], startSample: 12)
        let hostTime: UInt64 = 123_456
        let packet = MeetingMicrophoneTimestamp.packet(chunk: chunk, hostTime: hostTime)
        let start = Double(AudioConvertHostTimeToNanos(hostTime)) / 1_000_000_000
        #expect(packet.chunk == chunk)
        #expect(packet.captureStartSeconds == start)
        #expect(packet.captureEndSeconds == start + 4.0 / 16_000.0)
    }

    @Test func timestampRangeUsesTheConvertedSampleCount() {
        let packet = MeetingMicrophoneTimestamp.packet(
            chunk: AudioChunk(samples: Array(repeating: 0, count: 16_000), startSample: 0),
            hostTime: 0)
        #expect(packet.captureStartSeconds == 0)
        #expect(packet.captureEndSeconds == 1)
    }

    @Test("a meeting cancelled after its microphone was selected never opens it")
    func cancelledOpeningStopsAfterSelection() async {
        let input = AppleAudioInput(permission: {}, opensGraph: false)
        let opening = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await input.startMeetingCapture(device: .systemDefault)
        }
        await #expect(throws: CancellationError.self) { try await opening.value }
        #expect(input.captureWatchdogArmCount == 0)
    }

    @Test("a meeting stopped during the permission prompt never opens the microphone and frees it for the next capture")
    func stopDuringPermissionKeepsTheMicrophoneClosed() async throws {
        let prompt = PermissionPrompt()
        let input = AppleAudioInput(permission: { await prompt.ask() }, opensGraph: false)
        let opening = Task { _ = try await input.startMeetingCapture(device: .systemDefault) }
        await prompt.waitUntilAsked()

        opening.cancel()
        let stopping = Task { await input.stopMeetingCapture() }
        await prompt.allow()

        await #expect(throws: CancellationError.self) { try await opening.value }
        await stopping.value
        #expect(input.captureWatchdogArmCount == 0)
        #expect(input.connectsVoiceProcessingRenderPath == false)

        _ = try await input.startMeetingCapture(device: .systemDefault)
        #expect(input.captureWatchdogArmCount == 1)
        await input.stopMeetingCapture()
    }

    @Test("a meeting open cancelled before the permission request never prompts and releases the input")
    func cancelledOpeningNeverPrompts() async throws {
        let prompt = PermissionPrompt(isAnswered: true)
        let input = AppleAudioInput(permission: { await prompt.ask() }, opensGraph: false)
        let opening = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await input.start(bufferingPolicy: .unbounded, meetingCapture: true)
        }
        await #expect(throws: EngineFailure.self) { try await opening.value }
        #expect(await prompt.requests == 0)

        _ = try await input.start()
        #expect(await prompt.requests == 1)
        await input.stop()
    }

    @Test("cancelling a dictation start during the permission prompt leaves its capture running")
    func cancelledDictationStartStillOpens() async throws {
        let prompt = PermissionPrompt()
        let input = AppleAudioInput(permission: { await prompt.ask() }, opensGraph: false)
        let opening = Task { _ = try await input.start() }
        await prompt.waitUntilAsked()

        opening.cancel()
        await prompt.allow()

        try await opening.value
        await input.stop()
    }
}

private actor PermissionPrompt {
    private var isAnswered: Bool
    private var answer: CheckedContinuation<Void, Never>?
    private(set) var requests = 0

    init(isAnswered: Bool = false) { self.isAnswered = isAnswered }

    func ask() async {
        requests += 1
        guard !isAnswered else { return }
        await withCheckedContinuation { answer = $0 }
    }

    func allow() {
        isAnswered = true
        answer?.resume()
        answer = nil
    }

    func waitUntilAsked() async {
        while answer == nil { await Task.yield() }
    }
}
