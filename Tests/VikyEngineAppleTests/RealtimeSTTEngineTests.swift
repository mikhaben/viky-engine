import Foundation
import Testing

@testable import VikyEngineAppleCloudSTT
@testable import VikyEngineAppleSupport
@testable import VikyEngineCore

@Suite struct RealtimeSTTEngineTests {
    private final class DiagnosticRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []

        func append(_ line: String) {
            lock.lock()
            _lines.append(line)
            lock.unlock()
        }

        var lines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return _lines
        }
    }

    private func engine(transport: ScriptedRealtimeTransport) -> OpenAIRealtimeSTTEngine {
        OpenAIRealtimeSTTEngine(
            apiKey: "key",
            model: "gpt-4o-mini-transcribe",
            language: nil,
            transportFactory: { _ in transport }
        )
    }

    private func collect(
        _ stream: AsyncThrowingStream<STTResult, Error>
    ) async throws -> [STTResult] {
        var results: [STTResult] = []
        for try await result in stream { results.append(result) }
        return results
    }

    private func text(_ frame: RealtimeFrame) -> String {
        guard case .text(let value) = frame else { return "" }
        return value
    }

    private func handshake(_ type: String = "session.updated") -> [RealtimeFrame] {
        [.text(#"{"type":"\#(type)"}"#)]
    }

    private func scripted(
        _ frames: [RealtimeFrame],
        onCommit: [RealtimeFrame] = [ScriptedRealtimeTransport.emptyCommit]
    ) -> ScriptedRealtimeTransport {
        ScriptedRealtimeTransport(
            frames: frames, onTurnDetectionOff: [ScriptedRealtimeTransport.turnDetectionOff], onCommit: onCommit)
    }

    @Test func handshakeFrameIsSortedAndUsesTheTranscriptionSessionShape() async throws {
        let transport = scripted(handshake())
        let stream = engine(transport: transport).transcribe(.samples([], sampleRate: 24_000))
        _ = try await collect(stream)
        let sent = await transport.sentFrames()
        #expect(
            text(sent[0])
                == #"{"event_id":"viky-1","session":{"audio":{"input":{"format":{"rate":24000,"type":"audio\/pcm"},"noise_reduction":{"type":"near_field"},"transcription":{"model":"gpt-4o-mini-transcribe"},"turn_detection":{"type":"server_vad"}}},"type":"transcription"},"type":"session.update"}"#
        )
    }

    @Test func handshakeIncludesLanguageWhenConfigured() async throws {
        let transport = scripted(handshake("transcription_session.updated"))
        let engine = OpenAIRealtimeSTTEngine(
            apiKey: "key",
            model: "custom-model",
            language: "en",
            transportFactory: { _ in transport }
        )
        _ = try await collect(engine.transcribe(.samples([], sampleRate: 24_000)))
        let sent = await transport.sentFrames()
        #expect(
            text(sent[0])
                == #"{"event_id":"viky-1","session":{"audio":{"input":{"format":{"rate":24000,"type":"audio\/pcm"},"noise_reduction":{"type":"near_field"},"transcription":{"language":"en","model":"custom-model"},"turn_detection":{"type":"server_vad"}}},"type":"transcription"},"type":"session.update"}"#
        )
    }

    @Test(arguments: [
        ("gpt-live-transcribe", #""languages":["en"]"#),
        ("gpt-live-transcribe-2026-01-01", #""languages":["en"]"#),
        ("gpt-realtime-whisper", #""language":"en""#),
    ])
    func modelsWithoutTurnDetectionOpenWithItOffAndEndOnOneCommit(model: String, language: String) async throws {
        let transport = ScriptedRealtimeTransport(
            frames: handshake(), onCommit: [ScriptedRealtimeTransport.emptyCommit])
        let engine = OpenAIRealtimeSTTEngine(
            apiKey: "key", model: model, language: "en", transportFactory: { _ in transport })
        let results = try await collect(engine.transcribe(.samples([], sampleRate: 24_000)))
        #expect(results == [.init(text: "", state: .final)])
        #expect(
            await transport.sentFrames().map(text) == [
                #"{"event_id":"viky-1","session":{"audio":{"input":{"format":{"rate":24000,"type":"audio\/pcm"},"noise_reduction":{"type":"near_field"},"transcription":{\#(language),"model":"\#(model)"},"turn_detection":null}},"type":"transcription"},"type":"session.update"}"#,
                #"{"event_id":"viky-2","type":"input_audio_buffer.commit"}"#,
            ])
    }

    @Test func modelsWithTurnDetectionTurnItOffBeforeTheirOneCommit() async throws {
        let transport = scripted(handshake())
        _ = try await collect(engine(transport: transport).transcribe(.samples([], sampleRate: 24_000)))
        #expect(
            await transport.sentFrames().dropFirst().map(text) == [
                #"{"event_id":"viky-2","session":{"audio":{"input":{"turn_detection":null}},"type":"transcription"},"type":"session.update"}"#,
                #"{"event_id":"viky-3","type":"input_audio_buffer.commit"}"#,
            ])
    }

    @Test func deltasAndCompletedUtterancesProducePreviewsLocksAndFinal() async throws {
        let transport = scripted(
            handshake() + [
                .text(#"{"type":"input_audio_buffer.speech_started"}"#),
                .text(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item-1","delta":"he"}"#),
                .text(
                    #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item-1","delta":"llo"}"#),
                .text(#"{"type":"input_audio_buffer.committed","item_id":"item-1"}"#),
                .text(
                    #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item-1","transcript":"hello"}"#
                ),
                .text(#"{"type":"input_audio_buffer.speech_started"}"#),
                .text(#"{"type":"input_audio_buffer.committed","item_id":"item-2","previous_item_id":"item-1"}"#),
                .text(
                    #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item-2","transcript":"world"}"#
                ),
            ])
        let results = try await collect(
            engine(transport: transport).transcribe(.samples([0.1, 0.2], sampleRate: 24_000))
        )
        #expect(
            results == [
                .init(text: "he", state: .preview),
                .init(text: "hello", state: .preview),
                .init(text: "hello", state: .locked),
                .init(text: "hello world", state: .locked),
                .init(text: "hello world", state: .final),
            ])
    }

    @Test func successfulCommitAcknowledgementEndsTheTurn() async throws {
        let transport = scripted(
            handshake(),
            onCommit: [
                .text(#"{"type":"input_audio_buffer.committed","item_id":"item-1"}"#),
                .text(
                    #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item-1","transcript":"hello"}"#
                ),
            ])
        let results = try await collect(
            engine(transport: transport).transcribe(.samples([0.1], sampleRate: 24_000))
        )
        #expect(results.last == .init(text: "hello", state: .final))
    }

    @Test func diagnosticsNameEventsWithoutTheirContents() async throws {
        let transport = scripted(
            handshake() + [
                .text(#"{"type":"private.event","detail":"private"}"#),
                .text(#"{"type":"input_audio_buffer.committed","item_id":"item-1"}"#),
                .text(
                    #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item-1","delta":"hello"}"#),
                .text(
                    #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item-1","transcript":"hello"}"#
                ),
            ])
        let recorder = DiagnosticRecorder()
        let engine = OpenAIRealtimeSTTEngine(
            apiKey: "key",
            model: "model",
            language: nil,
            transportFactory: { _ in transport },
            diagnostics: { line in recorder.append(line) }
        )
        _ = try await collect(engine.transcribe(.samples([0.1], sampleRate: 24_000)))
        let lines = recorder.lines
        #expect(lines.first == "open")
        #expect(lines.last == "close reason=finished sent=4 received=7")
        #expect(
            lines.dropFirst().dropLast().sorted() == [
                "rx conversation.item.input_audio_transcription.completed",
                "rx conversation.item.input_audio_transcription.delta",
                "rx error",
                "rx input_audio_buffer.committed",
                "rx other",
                "rx session.updated",
                "rx session.updated",
                "tx input_audio_buffer.append bytes=2",
                "tx input_audio_buffer.commit",
                "tx session.update",
                "tx session.update",
            ])
    }

    @Test func diagnosticsOfARefusedSessionLeaveOutTheProvidersWords() async {
        let transport = ScriptedRealtimeTransport(frames: [
            .text(#"{"type":"error","error":{"message":"rejected synthetic-key"}}"#)
        ])
        let recorder = DiagnosticRecorder()
        let engine = OpenAIRealtimeSTTEngine(
            apiKey: "synthetic-key", model: "gpt-live-transcribe", language: nil,
            transportFactory: { _ in transport }, diagnostics: { line in recorder.append(line) })
        await #expect(throws: EngineFailure.self) {
            try await collect(engine.transcribe(.samples([0.1], sampleRate: 24_000)))
        }
        #expect(
            recorder.lines == [
                "open", "tx session.update", "rx error", "close reason=failed sent=1 received=1",
            ])
    }

    @Test func preAckErrorUsesTheHandshakeFailureCode() async throws {
        let transport = ScriptedRealtimeTransport(frames: [
            .text(#"{"type":"error","error":{"message":"not authorized"}}"#)
        ])
        do {
            _ = try await collect(engine(transport: transport).transcribe(.samples([], sampleRate: 24_000)))
            Issue.record("pre-ack error unexpectedly completed")
        } catch let failure as EngineFailure {
            #expect(failure.code == "stt-realtime-handshake-failed")
            #expect(failure.module == .stt)
        }
    }

    @Test func sixteenKSourceIsResampledAndBadRatesStaySTTFailures() async throws {
        let transport = scripted(handshake())
        let input = [Float](repeating: 0.2, count: 160)
        _ = try await collect(
            engine(transport: transport).transcribe(.samples(input, sampleRate: 16_000))
        )
        let appends = await transport.sentFrames().compactMap { frame -> Data? in
            let raw = text(frame)
            guard raw.contains(#""type":"input_audio_buffer.append""#),
                let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                let audio = object["audio"] as? String
            else { return nil }
            return Data(base64Encoded: audio)
        }
        #expect(appends.reduce(0) { $0 + $1.count / 2 } >= 230)
        #expect(appends.reduce(0) { $0 + $1.count / 2 } <= 250)

        let badTransport = ScriptedRealtimeTransport(frames: handshake())
        do {
            _ = try await collect(
                engine(transport: badTransport).transcribe(.samples([0.1], sampleRate: 0))
            )
            Issue.record("bad sample rate unexpectedly completed")
        } catch let failure as EngineFailure {
            #expect(failure.module == .stt)
            #expect(failure.code.hasPrefix("stt-"))
        }
    }

    @Test func breakingAfterPreviewClosesTheTransport() async throws {
        let transport = scripted(
            handshake() + [
                .text(#"{"type":"input_audio_buffer.speech_started"}"#),
                .text(
                    #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item-1","delta":"hello"}"#),
                .text(
                    #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item-1","transcript":"hello"}"#
                ),
            ])
        for try await result in engine(transport: transport).transcribe(.samples([0.1], sampleRate: 24_000)) {
            if result.state == .preview { break }
        }
        await transport.waitUntilClosed()
        #expect(await transport.isClosed())
    }
}
