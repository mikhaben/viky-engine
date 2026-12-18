import Foundation
import Network
import Synchronization
import VikyEngineAppleSTT
import VikyEngineCore
import VikyRust

@Sendable func runTranscript() async throws {
    try await checkConfidenceDecidesTheLock()
    try await checkConsumedUploadIsNeverReplayed()
}

private let sentences = [
    "One", "two.", "Three", "four.", "Five", "six.", "Seven", "eight.", "Nine", "ten.", "Last", "words.",
]

private func checkConfidenceDecidesTheLock() async throws {
    let confident = try await statesHeard(boundaryConfidence: 0.9)
    try expect(
        confident == [.preview, .preview, .locked, .final],
        "confident agreement should lock on the third pass, got \(confident)")
    let uncertain = try await statesHeard(boundaryConfidence: 0.3)
    try expect(
        uncertain == [.preview, .preview, .preview, .final],
        "an uncertain word at the boundary should keep the passage tentative, got \(uncertain)")
    let trace = { (states: [STTResultState]) in states.map(\.rawValue).joined(separator: ",") }
    print("scenario=transcript implementation=VikyRust confident=\(trace(confident)) uncertain=\(trace(uncertain))")
}

private func statesHeard(boundaryConfidence: Float) async throws -> [STTResultState] {
    let passage = NativeDecodeResult(
        text: sentences.joined(separator: " "), confidence: 0.9,
        words: sentences.enumerated().map { index, text in
            NativeWord(
                text: text, startSeconds: Double(index) * 0.25,
                confidence: text == "Seven" ? boundaryConfidence : 0.9)
        })
    let engine = RustLocalSTTEngine(
        model: .parakeet(modelsDirectory: URL(filePath: "/nonexistent/parakeet")), streaming: true
    ) { _, _, _, _ in passage }
    let (audio, microphone) = AsyncStream<[Float]>.makeStream()
    for _ in 0..<3 { microphone.yield([Float](repeating: 0.5, count: 16_000)) }
    microphone.finish()
    var states: [STTResultState] = []
    for try await result in engine.transcribe(.stream(audio, sampleRate: 16_000)) { states.append(result.state) }
    return states
}

private func checkConsumedUploadIsNeverReplayed() async throws {
    let server = try ConsumingServer()
    defer { server.stop() }
    let port = try await server.start()
    guard let baseURL = URL(string: "http://127.0.0.1:\(port)/v1") else {
        throw ProbeFailure(description: "cannot form the loopback upload URL for port \(port)")
    }
    let descriptor = STTWireDescriptor(
        name: "loopback", baseURL: nil, languageField: "language", languageSupport: .any, promptField: nil,
        promptCharacterLimit: nil, vocabulary: .unsupported, uploadByteCeiling: nil, requiresKey: true,
        keyProbe: .junkAudio)
    let engine = RustCloudSTTEngine(
        route: .openAICompatible(descriptor, baseURL: baseURL, model: "synthetic"), apiKey: UUID().uuidString)

    var failure: EngineFailure?
    do {
        for try await _ in engine.transcribe(.samples([Float](repeating: 0.5, count: 16_000), sampleRate: 16_000)) {
            throw ProbeFailure(description: "an upload without an answer produced a transcript")
        }
    } catch let reported as EngineFailure {
        failure = reported
    }
    guard let failure else { throw ProbeFailure(description: "an upload without an answer reported no failure") }
    try expect(
        server.consumedUploads == 1,
        "an upload the server consumed should be attempted once, got \(server.consumedUploads)")
    print("upload=consumed attempts=\(server.consumedUploads) failure=\(failure.code)")
}

private final class ConsumingServer: Sendable {
    private let listener: NWListener
    private let consumed = Mutex(0)

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var consumedUploads: Int { consumed.withLock { $0 } }

    func start() async throws -> UInt16 {
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            self?.consume(connection, received: Data())
        }
        listener.start(queue: .global())
        for await state in states {
            switch state {
            case .ready:
                guard let port = listener.port else {
                    throw ProbeFailure(description: "the loopback upload server has no port")
                }
                return port.rawValue
            case .failed(let error), .waiting(let error):
                throw ProbeFailure(description: "the loopback upload server could not start: \(error)")
            default: continue
            }
        }
        throw ProbeFailure(description: "the loopback upload server stopped before it was ready")
    }

    func stop() {
        listener.cancel()
    }

    private func consume(_ connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
            [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            let upload = received + (data ?? Data())
            if upload.suffix(4) == Data("--\r\n".utf8) {
                consumed.withLock { $0 += 1 }
                connection.cancel()
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                consume(connection, received: upload)
            }
        }
    }
}
