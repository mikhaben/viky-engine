import VikyEngineCore

struct MeetingCaptureOpening: Sendable {
    let cancel: @Sendable () -> Void
    let settled: @Sendable () async -> Void
}

extension MeetingSession {
    func openSystemCapture() async throws -> AsyncThrowingStream<SystemAudioEvent, Error> {
        let system = modules.system
        return try await openCapture {
            try await system.start()
        } closing: {
            await system.stop()
        }
    }

    func openMicrophoneCapture(
        _ microphone: any MeetingMicrophoneInput, device: AudioDeviceSelection
    ) async throws -> AsyncThrowingStream<MeetingCapturePacket, Error> {
        try await openCapture {
            try await microphone.startMeetingCapture(device: device)
        } closing: {
            await microphone.stopMeetingCapture()
        }
    }

    private func openCapture<Capture: Sendable>(
        _ open: @escaping @Sendable () async throws -> Capture,
        closing close: @escaping @Sendable () async -> Void
    ) async throws -> Capture {
        let task = Task<Capture, any Error> {
            try Task.checkCancellation()
            let capture = try await open()
            guard !Task.isCancelled else {
                await close()
                throw CancellationError()
            }
            return capture
        }
        opening = MeetingCaptureOpening(cancel: { task.cancel() }, settled: { _ = await task.result })
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
