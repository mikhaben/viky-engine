import Foundation
import VikyEngineAppleSupport

package actor ScriptedRealtimeTransport: RealtimeTransport {
    package static let turnDetectionOff = RealtimeFrame.text(
        #"{"type":"session.updated","session":{"type":"transcription","audio":{"input":{"turn_detection":null}}}}"#)

    package static let emptyCommit = RealtimeFrame.text(
        #"{"type":"error","error":{"code":"input_audio_buffer_commit_empty"}}"#)

    private var inbound: [RealtimeFrame]
    private var repliesToTurnDetectionOff: [RealtimeFrame]
    private var repliesToCommit: [RealtimeFrame]
    private var receiver: CheckedContinuation<RealtimeFrame, any Error>?
    private var sendFailure: RealtimeTransportError?
    private var receiveFailure: RealtimeTransportError?
    private var outbound: [RealtimeFrame] = []
    private var closed = false
    private var receives = 0
    private var activeReceives = 0
    private var maximumConcurrentReceives = 0
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []

    package init(
        frames: [RealtimeFrame] = [],
        onTurnDetectionOff: [RealtimeFrame] = [],
        onCommit: [RealtimeFrame] = [],
        sendFailure: RealtimeTransportError? = nil,
        receiveFailure: RealtimeTransportError? = nil
    ) {
        self.inbound = frames
        self.repliesToTurnDetectionOff = onTurnDetectionOff
        self.repliesToCommit = onCommit
        self.sendFailure = sendFailure
        self.receiveFailure = receiveFailure
    }

    package func enqueue(_ frame: RealtimeFrame) {
        inbound.append(frame)
        deliver()
    }
    package func enqueueSendFailure(_ failure: RealtimeTransportError) { sendFailure = failure }

    package func send(_ frame: RealtimeFrame) async throws {
        guard !closed else { throw RealtimeTransportError.closed }
        if let sendFailure {
            self.sendFailure = nil
            throw sendFailure
        }
        outbound.append(frame)
        guard case .text(let text) = frame else { return }
        if text.contains(#""input":{"turn_detection":null}"#) {
            inbound += repliesToTurnDetectionOff
            repliesToTurnDetectionOff = []
        } else if text.contains(#""type":"input_audio_buffer.commit""#) {
            inbound += repliesToCommit
            repliesToCommit = []
        }
        deliver()
    }

    package func receive() async throws -> RealtimeFrame {
        guard !closed else { throw RealtimeTransportError.closed }
        receives += 1
        activeReceives += 1
        maximumConcurrentReceives = max(maximumConcurrentReceives, activeReceives)
        defer { activeReceives -= 1 }
        if !inbound.isEmpty { return inbound.removeFirst() }
        if let receiveFailure {
            self.receiveFailure = nil
            throw receiveFailure
        }
        guard repliesToTurnDetectionOff.isEmpty == false || repliesToCommit.isEmpty == false else {
            throw RealtimeTransportError.scriptExhausted
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    receiver = continuation
                }
            }
        } onCancel: {
            Task { await self.stopReceiving(throwing: CancellationError()) }
        }
    }

    private func deliver() {
        guard let receiver, inbound.isEmpty == false else { return }
        self.receiver = nil
        receiver.resume(returning: inbound.removeFirst())
    }

    private func stopReceiving(throwing error: any Error) {
        receiver?.resume(throwing: error)
        receiver = nil
    }

    package func close() async {
        guard !closed else { return }
        closed = true
        stopReceiving(throwing: RealtimeTransportError.closed)
        let waiters = closeWaiters
        closeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    package func waitUntilClosed() async {
        guard !closed else { return }
        await withCheckedContinuation { closeWaiters.append($0) }
    }

    package func sentFrames() -> [RealtimeFrame] { outbound }
    package func sendCount() -> Int { outbound.count }
    package func receiveCount() -> Int { receives }
    package func maximumConcurrentReceiveCount() -> Int { maximumConcurrentReceives }
    package func isClosed() -> Bool { closed }
}
