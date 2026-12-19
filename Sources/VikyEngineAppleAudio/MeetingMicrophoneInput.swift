import AudioToolbox
import Foundation
import VikyEngineCore

enum MeetingMicrophoneTimestamp {
    static func packet(chunk: AudioChunk, hostTime: UInt64) -> MeetingCapturePacket {
        let start = Double(AudioConvertHostTimeToNanos(hostTime)) / 1_000_000_000
        return MeetingCapturePacket(
            chunk: chunk,
            captureStartSeconds: start,
            captureEndSeconds: start + Double(chunk.samples.count) / 16_000)
    }
}

extension AppleAudioInput: MeetingMicrophoneInput {
    /// Meeting-only timestamped facade. The existing dictation stream remains unchanged; packets
    /// carry the AVAudioTime host clock captured at the tap callback.
    public func startMeetingCapture(device: AudioDeviceSelection) async throws -> AsyncThrowingStream<
        MeetingCapturePacket, Error
    > {
        await setPreferredDevice(device)
        try Task.checkCancellation()
        let mailbox = MeetingCaptureMailbox()
        let input: AsyncStream<AudioChunk>
        do {
            input = try await start(
                bufferingPolicy: .bufferingOldest(1),
                timestampSink: { chunk, hostTime in
                    _ = mailbox.offer(MeetingMicrophoneTimestamp.packet(chunk: chunk, hostTime: hostTime))
                },
                meetingCapture: true)
        } catch {
            try Task.checkCancellation()
            throw error
        }
        let deviceObservation = DefaultInputObservation(source: deviceList) { [weak self] in
            Task { [weak self] in await self?.select(nil) }
        }
        // The timestamp mailbox owns packet delivery. This monitor only turns an unexpected graph
        // termination into a terminal outward stream; it never buffers or reconstructs samples.
        Task {
            for await _ in input {}
            withExtendedLifetime(deviceObservation) { mailbox.finish(error: mailbox.lastFailure) }
        }
        return AsyncThrowingStream<MeetingCapturePacket, Error>(unfolding: { [mailbox] in
            try await mailbox.next()
        })
    }

    public func stopMeetingCapture() async { await stop() }

}
