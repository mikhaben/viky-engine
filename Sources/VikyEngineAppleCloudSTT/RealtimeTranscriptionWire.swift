import Foundation
import VikyEngineAppleSupport
import VikyEngineCore

package enum RealtimeTranscriptionWire {
    private static let liveTranscribe = "gpt-live-transcribe"
    private static let realtimeWhisper = "gpt-realtime-whisper"

    package static func websocketRequest(apiKey: String, model: String) throws(EngineFailure) -> URLRequest {
        guard !apiKey.isEmpty else {
            throw failure(code: "missing-api-key", message: "OpenAI realtime STT API key is empty")
        }
        guard !model.isEmpty else {
            throw failure(code: "stt-missing-model", message: "OpenAI realtime STT model is empty")
        }
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "api.openai.com"
        components.path = "/v1/realtime"
        components.percentEncodedQuery = "intent=transcription"
        guard let url = components.url else {
            throw failure(code: "stt-invalid-url", message: "could not encode OpenAI realtime STT URL")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    package static func sessionUpdate(
        model: String,
        language: String?,
        eventID: String
    ) throws(EngineFailure) -> RealtimeFrame {
        var transcription: [String: Any] = ["model": model]
        if let language {
            if isModel(model, in: liveTranscribe) {
                transcription["languages"] = [language]
            } else {
                transcription["language"] = language
            }
        }
        let format: [String: Any] = ["rate": Int(RealtimeAudioCodec.outputSampleRate), "type": "audio/pcm"]
        let turnDetection: Any = detectsTurns(model: model) ? ["type": "server_vad"] : NSNull()
        return try sessionUpdate(
            input: [
                "format": format,
                "noise_reduction": ["type": "near_field"],
                "transcription": transcription,
                "turn_detection": turnDetection,
            ],
            eventID: eventID)
    }

    static func detectsTurns(model: String) -> Bool {
        !isModel(model, in: liveTranscribe) && !isModel(model, in: realtimeWhisper)
    }

    package static func audioAppend(pcm16: Data, eventID: String) throws(EngineFailure) -> RealtimeFrame {
        try RealtimeWire.frame(
            type: "input_audio_buffer.append",
            eventID: eventID,
            fields: ["audio": .string(pcm16.base64EncodedString())],
            module: .stt
        )
    }

    package static func commit(eventID: String) throws(EngineFailure) -> RealtimeFrame {
        try RealtimeWire.frame(
            type: "input_audio_buffer.commit",
            eventID: eventID,
            module: .stt
        )
    }

    package static func turnDetectionOff(eventID: String) throws(EngineFailure) -> RealtimeFrame {
        try sessionUpdate(input: ["turn_detection": NSNull()], eventID: eventID)
    }

    static func reportedTurnDetection(in event: [String: Any]) -> Any? {
        let session = event["session"] as? [String: Any]
        let audio = session?["audio"] as? [String: Any]
        let input = audio?["input"] as? [String: Any]
        return input?["turn_detection"] ?? session?["turn_detection"]
    }

    private static func isModel(_ model: String, in family: String) -> Bool {
        model == family || model.hasPrefix("\(family)-")
    }

    private static func sessionUpdate(
        input: [String: Any],
        eventID: String
    ) throws(EngineFailure) -> RealtimeFrame {
        let session: [String: Any] = ["audio": ["input": input], "type": "transcription"]
        let event: [String: Any] = ["event_id": eventID, "session": session, "type": "session.update"]
        do {
            let encoded = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
            return .text(String(decoding: encoded, as: UTF8.self))
        } catch {
            throw failure(
                code: "stt-wire-encoding-failed", message: "could not encode outbound session.update event")
        }
    }

    private static func failure(code: String, message: String) -> EngineFailure {
        EngineFailure(module: .stt, kind: .recoverable, code: code, message: message)
    }
}
