import Foundation
import VikyEngineAppleSupport
import VikyEngineCore

public struct NativeRealtimeDiagnostics: Sendable {
    public enum CloseReason: String, Sendable {
        case finished
        case failed
        case cancelled
    }

    private static let reportedTypes: Set<String> = [
        "session.update",
        "session.created",
        "session.updated",
        "transcription_session.created",
        "transcription_session.updated",
        "input_audio_buffer.append",
        "input_audio_buffer.commit",
        "input_audio_buffer.committed",
        "input_audio_buffer.speech_started",
        "input_audio_buffer.speech_stopped",
        "conversation.item.added",
        "conversation.item.created",
        "conversation.item.done",
        "conversation.item.input_audio_transcription.delta",
        "conversation.item.input_audio_transcription.completed",
        "conversation.item.input_audio_transcription.failed",
        "rate_limits.updated",
        "error",
    ]

    private let sink: EngineDiagnosticsSink?
    private var sentCount = 0
    private var receivedCount = 0

    public init(sink: EngineDiagnosticsSink?) {
        self.sink = sink
    }

    public func opened() {
        sink?("open")
    }

    public mutating func sent(_ frame: RealtimeFrame) {
        guard let sink else { return }
        sentCount += 1
        sink("tx \(Self.summary(of: frame))")
    }

    public mutating func received(_ frame: RealtimeFrame) {
        guard let sink else { return }
        receivedCount += 1
        sink("rx \(Self.summary(of: frame))")
    }

    public func closed(_ reason: CloseReason) {
        sink?("close reason=\(reason.rawValue) sent=\(sentCount) received=\(receivedCount)")
    }

    private static func summary(of frame: RealtimeFrame) -> String {
        switch frame {
        case .binary(let data): return "binary bytes=\(data.count)"
        case .text(let text):
            let event = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            guard let type = event?["type"] as? String, reportedTypes.contains(type) else { return "other" }
            guard type == "input_audio_buffer.append", let audio = event?["audio"] as? String else { return type }
            return "\(type) bytes=\(Data(base64Encoded: audio)?.count ?? 0)"
        }
    }
}
