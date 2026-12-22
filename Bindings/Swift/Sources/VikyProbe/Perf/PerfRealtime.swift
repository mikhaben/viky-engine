import Foundation
import Network
import Synchronization
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore
import VikyRust

private let rate = 16_000
private let chunkSamples = 1_600
private let chunks = 600

@Sendable func runPerfRealtime() async throws {
    let samples = voiceLike(seconds: 1)
    let chunk = Array(samples.prefix(chunkSamples))
    let convert = PerfRow("realtime", "resample-to-pcm16", per: "chunk", units: Double(chunks))
    try await convert.measure {
        var pcm = NativeRealtimePCM()
        for _ in 0..<chunks { _ = try pcm.append(chunk, sampleRate: Double(rate)) }
        _ = try pcm.finish()
    }

    let server = try RealtimeServer()
    let port = try await server.start()
    defer { server.stop() }
    guard let address = URL(string: "ws://127.0.0.1:\(port)/") else {
        throw ProbeFailure(description: "cannot form the loopback socket address for port \(port)")
    }
    let frame = #"{"type":"input_audio_buffer.append","audio":""# + String(repeating: "A", count: 6_400) + #""}"#
    try await PerfRow("realtime", "socket-alone", per: "chunk", units: Double(chunks)).measure {
        let connection = RealtimeConnection.open(URLRequest(url: address))
        for _ in 0..<chunks { try await connection.send(.text(frame)) }
        try await connection.send(.text(#"{"type":"session.update"}"#))
        _ = try await connection.receive()
        await connection.close()
    }
    try await PerfRow("realtime", "whole-route", per: "chunk", units: Double(chunks)).measure {
        let engine = RustRealtimeSTTEngine(
            apiKey: "synthetic", model: "gpt-transcribe", connect: { _ in .open(URLRequest(url: address)) })
        let position = Mutex(0)
        let audio = AsyncStream<[Float]>(unfolding: {
            position.withLock { position in
                position += 1
                return position <= chunks ? chunk : nil
            }
        })
        for try await _ in engine.transcribe(.stream(audio, sampleRate: Double(rate))) {}
    }
    PerfRow("realtime", "wire", per: "chunk", units: 1).report([
        ("pcm16_bytes", "\(chunkSamples * 3 / 2 * 2)"),
        ("largest_frame_bytes", "\(server.largestFrame)"),
    ])
}

private final class RealtimeServer: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "viky-perf-socket")
    private let largest = Mutex(0)

    init() throws {
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters, on: .any)
    }

    var largestFrame: Int { largest.withLock { $0 } }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            read(from: connection)
        }
        return try await withCheckedThrowingContinuation { ready in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    ready.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    ready.resume(throwing: error)
                default: return
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func read(from connection: NWConnection) {
        connection.receiveMessage { [self] data, _, _, error in
            guard error == nil, let data else { return connection.cancel() }
            largest.withLock { $0 = max($0, data.count) }
            if data.count < 4_000 { for reply in replies(to: data) { send(reply, to: connection) } }
            read(from: connection)
        }
    }

    private func replies(to frame: Data) -> [String] {
        let text = String(decoding: frame, as: UTF8.self)
        if text.contains(#""turn_detection":null"#) {
            return [#"{"type":"session.updated","session":{"audio":{"input":{"turn_detection":null}}}}"#]
        }
        if text.contains("session.update") { return [#"{"type":"session.updated"}"#] }
        guard text.contains("input_audio_buffer.commit") else { return [] }
        return [
            #"{"type":"input_audio_buffer.committed","item_id":"a"}"#,
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"done"}"#,
        ]
    }

    private func send(_ text: String, to connection: NWConnection) {
        let context = NWConnection.ContentContext(
            identifier: "reply", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(
            content: Data(text.utf8), contentContext: context, isComplete: true,
            completion: .contentProcessed { _ in })
    }
}
