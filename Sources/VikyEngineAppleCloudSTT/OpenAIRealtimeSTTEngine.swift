import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

/// OpenAI Realtime transcription over a request-scoped WebSocket session.
public struct OpenAIRealtimeSTTEngine: STTEngine {
    public let id = ModuleID(rawValue: "openai-realtime-stt")
    public let capabilities = STTCapabilities(
        streaming: true,
        languages: nil,
        wantsSampleRate: RealtimeAudioCodec.outputSampleRate
    )

    private let apiKey: String
    private let model: String
    private let language: String?
    private let transportFactory: RealtimeTransportFactory
    private let diagnostics: EngineDiagnosticsSink?

    public init(
        apiKey: String,
        model: String = "gpt-live-transcribe",
        language: String? = nil,
        diagnostics: EngineDiagnosticsSink? = nil
    ) {
        self.init(
            apiKey: apiKey,
            model: model,
            language: language,
            transportFactory: { request in URLSessionRealtimeTransport(request: request) },
            diagnostics: diagnostics
        )
    }

    package init(
        apiKey: String,
        model: String,
        language: String?,
        transportFactory: @escaping RealtimeTransportFactory,
        diagnostics: EngineDiagnosticsSink? = nil
    ) {
        self.apiKey = apiKey
        self.model = model
        self.language = language
        self.transportFactory = transportFactory
        self.diagnostics = diagnostics
    }

    public func isAvailable() async -> Bool {
        !apiKey.isEmpty && !model.isEmpty
    }

    public func prepare() async throws(EngineFailure) {}

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let apiKey = self.apiKey
        let model = self.model
        let language = self.language
        let transportFactory = self.transportFactory
        return AsyncThrowingStream { continuation in
            let session = RealtimeTranscriptionSession(
                apiKey: apiKey,
                model: model,
                language: language,
                transportFactory: transportFactory,
                diagnostics: diagnostics
            )
            let task = Task {
                do {
                    try await session.run(audio, continuation: continuation)
                    continuation.finish()
                } catch let failure as EngineFailure {
                    continuation.finish(throwing: failure)
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        // A transport, handshake, or provider failure ends this turn; the session
                        // can start another one. Fatal is reserved for a state this engine cannot
                        // continue from, and this engine has none.
                        continuation.finish(
                            throwing: EngineFailure(
                                module: .stt,
                                kind: .recoverable,
                                code: "stt-realtime-failed",
                                message: "OpenAI realtime STT session failed"
                            ))
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
                Task { await session.close() }
            }
        }
    }
}

private actor RealtimeTranscriptionSession {
    private enum InputPhase {
        case streaming
        case endingTurnDetection
        case awaitingCommit
        case draining
    }

    private let apiKey: String
    private let model: String
    private let language: String?
    private let transportFactory: RealtimeTransportFactory
    private let detectsTurns: Bool
    private let commandFIFO = RealtimeTranscriptionCommandFIFO()
    private var diagnostics: NativeRealtimeDiagnostics
    private var transport: (any RealtimeTransport)?
    private var codec = RealtimeAudioCodec(module: .stt)
    private var nextEventNumber: UInt64 = 1
    private var phase = InputPhase.streaming
    private var items: RealtimeTranscriptItems

    init(
        apiKey: String,
        model: String,
        language: String?,
        transportFactory: @escaping RealtimeTransportFactory,
        diagnostics: EngineDiagnosticsSink?
    ) {
        self.apiKey = apiKey
        self.model = model
        self.language = language
        self.transportFactory = transportFactory
        self.diagnostics = NativeRealtimeDiagnostics(sink: diagnostics)
        let detectsTurns = RealtimeTranscriptionWire.detectsTurns(model: model)
        self.detectsTurns = detectsTurns
        self.items = RealtimeTranscriptItems(detectsTurns: detectsTurns)
    }

    func run(
        _ audio: STTAudioSource,
        continuation: AsyncThrowingStream<STTResult, Error>.Continuation
    ) async throws {
        let request = try RealtimeTranscriptionWire.websocketRequest(apiKey: apiKey, model: model)
        diagnostics.opened()
        let transport = transportFactory(request)
        self.transport = transport
        defer { Task { await transport.close() } }
        do {
            try await handshake(transport: transport)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.feed(audio) }
                group.addTask { try await self.receiveUntilFinal(continuation: continuation) }
                while try await group.next() != nil {}
            }
            diagnostics.closed(.finished)
            await transport.close()
            self.transport = nil
        } catch {
            diagnostics.closed(Task.isCancelled ? .cancelled : .failed)
            await transport.close()
            self.transport = nil
            throw error
        }
    }

    private func handshake(transport: any RealtimeTransport) async throws(EngineFailure) {
        let eventID = allocateEventID()
        let update = try RealtimeTranscriptionWire.sessionUpdate(
            model: model,
            language: language,
            eventID: eventID
        )
        do {
            try await sendFrame(update, transport: transport)
            while true {
                let object = try await receiveObject(transport: transport)
                guard let type = object["type"] as? String else {
                    throw handshakeFailure(message: "OpenAI realtime STT handshake event lacked a type")
                }
                if type == "session.updated" || type == "transcription_session.updated" { return }
                if type == "error" {
                    let message = providerMessage(object)
                    throw handshakeFailure(message: "OpenAI realtime STT handshake failed: \(message)")
                }
            }
        } catch let failure as EngineFailure {
            if failure.code == "stt-realtime-handshake-failed" { throw failure }
            throw handshakeFailure(message: failure.message)
        } catch {
            throw handshakeFailure(message: "OpenAI realtime STT handshake failed")
        }
    }

    private func feed(_ audio: STTAudioSource) async throws {
        switch audio {
        case .samples(let samples, let sampleRate):
            try await append(samples: samples, sampleRate: sampleRate)
        case .stream(let stream, let sampleRate):
            for await samples in stream {
                try Task.checkCancellation()
                try await append(samples: samples, sampleRate: sampleRate)
            }
        }
        let payloads = try codec.finishInput()
        for payload in payloads { try await sendAudio(payload) }
        guard detectsTurns else { return try await commit() }
        phase = .endingTurnDetection
        try await sendFrame(RealtimeTranscriptionWire.turnDetectionOff(eventID: allocateEventID()))
    }

    private func append(samples: [Float], sampleRate: Double) async throws {
        let payloads = try codec.appendInput(samples: samples, sampleRate: sampleRate)
        for payload in payloads { try await sendAudio(payload) }
    }

    private func sendAudio(_ payload: Data) async throws {
        let frame = try RealtimeTranscriptionWire.audioAppend(
            pcm16: payload,
            eventID: allocateEventID()
        )
        try await sendFrame(frame)
    }

    private func sendFrame(
        _ frame: RealtimeFrame,
        transport explicitTransport: (any RealtimeTransport)? = nil
    ) async throws {
        guard let transport = explicitTransport ?? transport else {
            throw realtimeFailure(message: "OpenAI realtime STT transport is not open")
        }
        do {
            diagnostics.sent(frame)
            try await commandFIFO.run { try await transport.send(frame) }
        } catch let failure as EngineFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw realtimeFailure(message: "OpenAI realtime STT transport failed")
        }
    }

    private func receiveUntilFinal(
        continuation: AsyncThrowingStream<STTResult, Error>.Continuation
    ) async throws {
        while true {
            let object = try await receiveObject()
            guard let type = object["type"] as? String else { continue }
            let itemID = object["item_id"] as? String
            var update: STTResult?
            switch type {
            case "input_audio_buffer.speech_started":
                items.speechStarted(itemID)
            case "input_audio_buffer.speech_stopped":
                items.speechStopped(itemID)
            case "input_audio_buffer.committed":
                update = try recordCommit(of: itemID, after: object["previous_item_id"])
            case "session.updated", "transcription_session.updated":
                guard phase == .endingTurnDetection else { continue }
                guard RealtimeTranscriptionWire.reportedTurnDetection(in: object) is NSNull else {
                    throw realtimeFailure(
                        message: "OpenAI realtime STT did not confirm that turn detection is off")
                }
                try await commit()
            case "conversation.item.input_audio_transcription.delta":
                let delta = try stringField("delta", in: object)
                update = items.append(delta, to: itemID)
            case "conversation.item.input_audio_transcription.completed":
                let transcript = try stringField("transcript", in: object)
                update = items.complete(itemID, with: transcript, isDraining: phase == .draining)
            case "conversation.item.input_audio_transcription.failed":
                throw realtimeFailure(message: "OpenAI realtime STT could not transcribe part of the take")
            case "error":
                try recordEmptyCommit(object)
                update = items.lockSettledItems(isDraining: phase == .draining)
            default:
                continue
            }
            if let update { continuation.yield(update) }
            try requireProvenEnding()
            if phase == .draining, items.isSettled {
                continuation.yield(items.settledResult)
                return
            }
        }
    }

    private func commit() async throws {
        items.clientWillCommit()
        phase = .awaitingCommit
        try await sendFrame(RealtimeTranscriptionWire.commit(eventID: allocateEventID()))
    }

    private func recordCommit(
        of itemID: String?, after previous: Any?
    ) throws(EngineFailure) -> STTResult? {
        let reported = previous.map { ($0 as? String).map(RealtimeTranscriptItems.Place.after) ?? .first }
        let isAwaited = phase == .awaitingCommit
        switch items.recordCommit(of: itemID, at: reported ?? .unreported, isAwaited: isAwaited) {
        case .endsTake: phase = .draining
        case .leavesTakeOpen: break
        case .conflictsWithKnownOrder:
            throw realtimeFailure(message: "OpenAI realtime STT reported conflicting speech orders")
        }
        return items.lockSettledItems(isDraining: phase == .draining)
    }

    private func requireProvenEnding() throws(EngineFailure) {
        if phase == .awaitingCommit, items.endsOnAmbiguousCommit {
            throw realtimeFailure(
                message: "OpenAI realtime STT did not show which side committed the last speech")
        }
        if phase == .draining, items.awaitsOnlyNeverCommittedSpeech {
            throw realtimeFailure(message: "OpenAI realtime STT never committed speech it had heard")
        }
    }

    private func recordEmptyCommit(_ event: [String: Any]) throws(EngineFailure) {
        let code = (event["error"] as? [String: Any])?["code"] as? String
        let hasSentCommit = phase == .awaitingCommit || phase == .draining
        guard code == "input_audio_buffer_commit_empty", hasSentCommit else {
            throw realtimeFailure(message: "OpenAI realtime STT provider reported an error")
        }
        phase = .draining
    }

    private func receiveObject(
        transport explicitTransport: (any RealtimeTransport)? = nil
    ) async throws(EngineFailure) -> [String: Any] {
        guard let transport = explicitTransport ?? transport else {
            throw realtimeFailure(message: "OpenAI realtime STT transport is not open")
        }
        let frame: RealtimeFrame
        do {
            frame = try await transport.receive()
        } catch {
            throw realtimeFailure(message: "OpenAI realtime STT transport failed")
        }
        diagnostics.received(frame)
        guard case .text(let text) = frame,
            let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else {
            throw realtimeFailure(message: "OpenAI realtime STT provider sent malformed JSON")
        }
        return object
    }

    private func stringField(_ key: String, in object: [String: Any]) throws(EngineFailure) -> String {
        guard let value = object[key] as? String else {
            throw realtimeFailure(message: "OpenAI realtime STT event lacked field=\(key)")
        }
        return value
    }

    private func providerMessage(_ object: [String: Any]) -> String {
        (object["error"] as? [String: Any])?["message"] as? String ?? "provider reported an error"
    }

    private func allocateEventID() -> String {
        defer { nextEventNumber += 1 }
        return "viky-\(nextEventNumber)"
    }

    /// A handshake failure rejects this turn, but the session can try another turn with a fixed
    /// provider or transport. Fatal is reserved for a state this engine cannot continue from.
    private func handshakeFailure(message: String) -> EngineFailure {
        EngineFailure(
            module: .stt,
            kind: .recoverable,
            code: "stt-realtime-handshake-failed",
            message: message
        )
    }

    /// A transport or provider failure rejects this turn, but does not make the session unusable.
    private func realtimeFailure(message: String) -> EngineFailure {
        EngineFailure(
            module: .stt,
            kind: .recoverable,
            code: "stt-realtime-failed",
            message: message
        )
    }

    func close() async {
        await transport?.close()
        transport = nil
    }
}

private actor RealtimeTranscriptionCommandFIFO {
    private struct Entry {
        let id: UInt64
        let work: @Sendable () async throws -> Void
    }

    private var nextID: UInt64 = 0
    private var queue: [Entry] = []
    private var runningID: UInt64?
    private var completions: [UInt64: CheckedContinuation<Void, any Error>] = [:]

    func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                completions[id] = continuation
                queue.append(Entry(id: id, work: work))
                startNext()
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func startNext() {
        guard runningID == nil, let entry = queue.first else { return }
        queue.removeFirst()
        runningID = entry.id
        Task { [weak self] in
            do {
                try await entry.work()
                await self?.complete(entry.id, result: .success(()))
            } catch {
                await self?.complete(entry.id, result: .failure(error))
            }
        }
    }

    private func cancel(id: UInt64) {
        if let index = queue.firstIndex(where: { $0.id == id }) { queue.remove(at: index) }
        completions.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func complete(_ id: UInt64, result: Result<Void, any Error>) {
        guard runningID == id else { return }
        runningID = nil
        if let continuation = completions.removeValue(forKey: id) {
            switch result {
            case .success: continuation.resume()
            case .failure(let error): continuation.resume(throwing: error)
            }
        }
        startNext()
    }
}
