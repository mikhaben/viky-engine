import Foundation
import Network
import Synchronization
import VikyEngineAppleSTTSupport
import VikyEngineAppleTTSSupport
import VikyEngineCore
import VikyRust

private let rate = 16_000

@Sendable func runPerfCloud() async throws {
    for seconds in [10, 60, 600] {
        let samples = voiceLike(seconds: seconds)
        let encode = PerfRow("cloud", "aac-\(seconds)s", per: "take", units: 1)
        try await encode.measure(runs: 5) {
            _ = try NativeRecognitionAudio.aac(from: samples, sampleRate: Double(rate))
        }
        for compress in [true, false] { try await measureUpload(samples, seconds: seconds, compress: compress) }
    }
    for seconds in [10, 60] {
        let container = try NativeRecognitionAudio.aac(from: voiceLike(seconds: seconds), sampleRate: Double(rate))
        try await PerfRow("speech", "decode-response-\(seconds)s", per: "utterance", units: 1).measure {
            _ = try await NativeSynthesis.decode(container: container, fileExtension: "m4a", source: "perf")
        }
    }
    try await countConnections()
}

func voiceLike(seconds: Int) -> [Float] {
    var noise: UInt32 = 1
    return (0..<seconds * rate).map { index in
        noise = noise &* 1_664_525 &+ 1_013_904_223
        let time = Float(index) / Float(rate)
        let envelope = 0.5 + 0.5 * sin(time * 12)
        let tone = sin(time * 900) + 0.5 * sin(time * 2_700) + 0.25 * sin(time * 7_100)
        return 0.15 * envelope * tone + 0.01 * (Float(noise) / Float(UInt32.max) - 0.5)
    }
}

private func measureUpload(_ samples: [Float], seconds: Int, compress: Bool) async throws {
    guard let base = URL(string: "http://127.0.0.1:9/v1") else {
        throw ProbeFailure(description: "cannot form the local transcription address")
    }
    var waits: [Double] = []
    let bodyBytes = Mutex(0)
    for _ in 0..<5 {
        let sent = Mutex<ContinuousClock.Instant?>(nil)
        let engine = RustCloudSTTEngine(
            route: .openAICompatible(.openAI, baseURL: base, model: "perf"), apiKey: "synthetic", compress: compress,
            send: { request, _ in
                sent.withLock { $0 = $0 ?? .now }
                bodyBytes.withLock { $0 = request.httpBody?.count ?? 0 }
                return Data(#"{"text":"synthetic answer"}"#.utf8)
            })
        let stopped = ContinuousClock.now
        for try await _ in engine.transcribe(.samples(samples, sampleRate: Double(rate))) {}
        guard let first = sent.withLock({ $0 }) else {
            throw ProbeFailure(description: "the cloud engine never sent its request")
        }
        waits.append((first - stopped) / .milliseconds(1))
    }
    let sorted = waits.sorted()
    PerfRow("cloud", "stop-to-send-\(seconds)s-compress=\(compress)", per: "take", units: 1).report([
        ("wall_ms", "\(rounded(sorted[2]))[\(rounded(sorted[0]))...\(rounded(sorted[4]))]"),
        ("last_body_bytes", "\(bodyBytes.withLock { $0 })"), ("runs", "5"),
    ])
}

private func countConnections() async throws {
    let server = try AnsweringServer()
    let port = try await server.start()
    defer { server.stop() }
    guard let base = URL(string: "http://127.0.0.1:\(port)/v1") else {
        throw ProbeFailure(description: "cannot form the loopback address for port \(port)")
    }
    let engine = RustCloudSTTEngine(
        route: .openAICompatible(.openAI, baseURL: base, model: "perf"), apiKey: "synthetic", compress: false)
    let takes = 20
    let samples = voiceLike(seconds: 1)
    var waits: [Double] = []
    for _ in 0..<takes {
        let started = ContinuousClock.now
        for try await _ in engine.transcribe(.samples(samples, sampleRate: Double(rate))) {}
        waits.append((ContinuousClock.now - started) / .milliseconds(1))
    }
    PerfRow("cloud", "loopback-uploads", per: "take", units: 1).report([
        ("takes", "\(takes)"), ("connections", "\(server.connections)"),
        ("median_wall_ms", rounded(waits.sorted()[takes / 2])),
    ])
}

private final class AnsweringServer: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "viky-perf-http")
    private let accepted = Mutex(0)

    init() throws { listener = try NWListener(using: .tcp, on: .any) }

    var connections: Int { accepted.withLock { $0 } }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            accepted.withLock { $0 += 1 }
            connection.start(queue: queue)
            read(from: connection, buffered: Data())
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

    private func read(from connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, isComplete, error in
            guard error == nil, let data else { return connection.cancel() }
            var buffered = buffered + data
            if isWhole(buffered) {
                buffered = Data()
                let body = #"{"text":"synthetic answer"}"#
                let head =
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
                connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in })
            }
            if isComplete { return connection.cancel() }
            read(from: connection, buffered: buffered)
        }
    }

    private func isWhole(_ request: Data) -> Bool {
        guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let head = String(decoding: request[..<end.lowerBound], as: UTF8.self).lowercased()
        let length = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
            .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) }
        return request.count - end.upperBound >= length ?? 0
    }
}
