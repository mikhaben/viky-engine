import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

public struct RustRealtimeSTTEngine: STTEngine {
    public let id = ModuleID(rawValue: "openai-realtime-stt")
    public let capabilities = STTCapabilities(
        streaming: true, languages: nil, wantsSampleRate: NativeRealtimePCM.sampleRate)

    private let apiKey: String
    private let model: String
    private let language: String?
    private let connect: @Sendable (URLRequest) -> RecognitionSocket
    private let diagnostics: EngineDiagnosticsSink?

    public init(
        apiKey: String, model: String = "gpt-live-transcribe", language: String? = nil,
        connect: @escaping @Sendable (URLRequest) -> RealtimeConnection = { RealtimeConnection.open($0) },
        diagnostics: EngineDiagnosticsSink? = nil
    ) {
        self.init(
            apiKey: apiKey, model: model, language: language,
            socket: { RecognitionSocket(connect($0)) }, diagnostics: diagnostics)
    }

    init(
        apiKey: String, model: String, language: String?,
        socket: @escaping @Sendable (URLRequest) -> RecognitionSocket,
        diagnostics: EngineDiagnosticsSink? = nil
    ) {
        self.apiKey = apiKey
        self.model = model
        self.language = language
        self.connect = socket
        self.diagnostics = diagnostics
    }

    public func isAvailable() async -> Bool {
        !apiKey.isEmpty && !model.isEmpty
    }

    public func prepare() async throws(EngineFailure) {}

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        recognitionStream { emit in try await run(audio, emit: emit) }
    }

    private func run(
        _ audio: STTAudioSource, emit: @escaping @Sendable (STTResult) -> Void
    ) async throws -> STTResult {
        let take = try RecognitionTake(
            RecognitionConfig(
                work: .openAIRealtime, sampleRate: NativeRealtimePCM.sampleRate,
                hints: STTHints(language: language), model: model, credentialAvailable: !apiKey.isEmpty))
        guard case .open(let address, let credential)? = take.opening.first, let url = URL(string: address) else {
            preconditionFailure("a realtime recognition take did not start by opening its connection")
        }
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.authorize(with: credential, apiKey: apiKey)
        let socket = connect(request)
        let conversation = RealtimeConversation(
            take: take, socket: socket, emit: emit,
            diagnostics: NativeRealtimeDiagnostics(sink: diagnostics))
        return try await withTaskCancellationHandler {
            do {
                return try await conversation.run(audio, opening: Array(take.opening.dropFirst()))
            } catch {
                await socket.close()
                throw error
            }
        } onCancel: {
            Task { await socket.close() }
        }
    }
}

struct RecognitionSocket: Sendable {
    let send: @Sendable (String) async throws -> Void
    let receive: @Sendable () async throws -> RealtimeFrame
    let close: @Sendable () async -> Void
}

extension RecognitionSocket {
    init(_ connection: RealtimeConnection) {
        self.init(
            send: { try await connection.send(.text($0)) },
            receive: { try await connection.receive() },
            close: { await connection.close() })
    }
}

private actor RealtimeConversation {
    private let take: RecognitionTake
    private let socket: RecognitionSocket
    private let emit: @Sendable (STTResult) -> Void
    private var diagnostics: NativeRealtimeDiagnostics
    private var isAudioOpen = false
    private var isFinished = false

    init(
        take: RecognitionTake, socket: RecognitionSocket, emit: @escaping @Sendable (STTResult) -> Void,
        diagnostics: NativeRealtimeDiagnostics
    ) {
        self.take = take
        self.socket = socket
        self.emit = emit
        self.diagnostics = diagnostics
    }

    func run(_ audio: STTAudioSource, opening: [RecognitionEffect]) async throws -> STTResult {
        diagnostics.opened()
        do {
            let result = try await converse(audio, opening: opening)
            diagnostics.closed(.finished)
            return result
        } catch {
            diagnostics.closed(Task.isCancelled ? .cancelled : .failed)
            throw error
        }
    }

    private func converse(_ audio: STTAudioSource, opening: [RecognitionEffect]) async throws -> STTResult {
        if let result = try await perform(opening) { return result }
        while !isAudioOpen {
            if let result = try await receive() { return result }
        }
        return try await withThrowingTaskGroup(of: STTResult?.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await self.feed(audio) }
            group.addTask { try await self.receiveUntilFinished() }
            while let outcome = try await group.next() {
                if let outcome { return outcome }
            }
            preconditionFailure("a realtime recognition take stopped without a result")
        }
    }

    private func feed(_ audio: STTAudioSource) async throws -> STTResult? {
        do {
            var pcm = NativeRealtimePCM()
            switch audio {
            case .samples(let samples, let sampleRate):
                if let result = try await send(pcm.append(samples, sampleRate: sampleRate)) { return result }
            case .stream(let chunks, let sampleRate):
                for await chunk in chunks {
                    try Task.checkCancellation()
                    if let result = try await send(pcm.append(chunk, sampleRate: sampleRate)) { return result }
                }
            }
            try Task.checkCancellation()
            if let result = try await send(pcm.finish()) { return result }
            return try await perform(take.step(.audioEnded))
        } catch {
            await socket.close()
            throw error
        }
    }

    private func send(_ payloads: [Data]) async throws -> STTResult? {
        for payload in payloads {
            if let result = try await perform(take.step(.pcm16(payload))) { return result }
        }
        return nil
    }

    private func receiveUntilFinished() async throws -> STTResult? {
        while !isFinished {
            if let result = try await receive() { return result }
        }
        return nil
    }

    private func receive() async throws -> STTResult? {
        let input: RecognitionInput
        do {
            let frame = try await socket.receive()
            diagnostics.received(frame)
            switch frame {
            case .text(let frame): input = .textFrame(frame)
            case .binary: input = .transportFailed("the provider sent a binary frame")
            }
        } catch {
            input = Task.isCancelled ? .cancel : .transportFailed("\(error)")
        }
        return try await perform(take.step(input))
    }

    private func perform(_ effects: [RecognitionEffect]) async throws -> STTResult? {
        for effect in effects {
            switch effect {
            case .sendText(let frame):
                diagnostics.sent(.text(frame))
                do {
                    try await socket.send(frame)
                } catch {
                    return try await perform(
                        take.step(Task.isCancelled ? .cancel : .transportFailed("\(error)")))
                }
            case .startAudio: isAudioOpen = true
            case .update(let result): emit(result)
            case .close: await socket.close()
            case .finish(let completion):
                isFinished = true
                return try completion.get()
            case .decode, .abortDecode, .discardAudio, .encode, .send, .wait, .abortAttempt, .releasePayload, .open:
                preconditionFailure("a realtime recognition take asked for a local or upload effect")
            }
        }
        return nil
    }
}
