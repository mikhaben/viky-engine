import Foundation
import Synchronization
import VikyEngineAppleSTT
import VikyEngineAppleSupport
import VikyEngineCore

@testable import VikyRustCore
@testable import VikyRustRecognition

func results(of stream: AsyncThrowingStream<STTResult, Error>) async throws -> [STTResult] {
    var results: [STTResult] = []
    for try await result in stream { results.append(result) }
    return results
}

func recognitionError(of stream: AsyncThrowingStream<STTResult, Error>) async -> (any Error)? {
    do {
        _ = try await results(of: stream)
        return nil
    } catch {
        return error
    }
}

func chunked(_ samples: [Float], by size: Int) -> AsyncStream<[Float]> {
    AsyncStream { continuation in
        for start in stride(from: 0, to: samples.count, by: size) {
            continuation.yield(Array(samples[start..<min(start + size, samples.count)]))
        }
        continuation.finish()
    }
}

func tone(_ count: Int) -> [Float] {
    (0..<count).map { $0.isMultiple(of: 2) ? 0.5 : -0.5 }
}

final class DecodeScript: Sendable {
    struct Call: Sendable, Equatable {
        let sampleCount: Int
        let language: String?
        let prompt: String?
    }

    private let answers: [NativeDecodeResult]
    private let recorded = Mutex<[Call]>([])

    init(_ answers: [NativeDecodeResult]) {
        self.answers = answers
    }

    var calls: [Call] { recorded.withLock { $0 } }

    var decode: RecognitionDecode {
        { samples, _, language, prompt in
            let index = self.recorded.withLock { calls in
                calls.append(Call(sampleCount: samples.count, language: language, prompt: prompt))
                return calls.count - 1
            }
            guard self.answers.indices.contains(index) else {
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "script-exhausted",
                    message: "the take asked for decode \(index + 1) of \(self.answers.count)")
            }
            return self.answers[index]
        }
    }
}

final class UploadScript: Sendable {
    enum Answer: Sendable {
        case text(String)
        case failure(EngineFailure)
        case lost
    }

    struct ConnectionLost: Error {}

    private let answers: [Answer]
    private let recorded = Mutex<[URLRequest]>([])
    private let waited = Mutex<[Duration]>([])

    init(_ answers: [Answer]) {
        self.answers = answers
    }

    var requests: [URLRequest] { recorded.withLock { $0 } }
    var waits: [Duration] { waited.withLock { $0 } }

    var send: RustCloudSTTEngine.Send {
        { request, _ in
            let index = self.recorded.withLock { requests in
                requests.append(request)
                return requests.count - 1
            }
            guard self.answers.indices.contains(index) else { throw ConnectionLost() }
            switch self.answers[index] {
            case .text(let text): return try JSONEncoder().encode(["text": text])
            case .failure(let failure): throw failure
            case .lost: throw ConnectionLost()
            }
        }
    }

    var retryWait: RustCloudSTTEngine.RetryWait {
        { duration in self.waited.withLock { $0.append(duration) } }
    }
}

actor ScriptedSocket {
    struct Closed: Error {}

    private let replies: [String: [String]]
    private let closesAfter: String?
    private var inbox: [String] = []
    private var receiver: CheckedContinuation<RealtimeFrame, any Error>?
    private var sendWaiters: [(type: String, continuation: CheckedContinuation<Void, Never>)] = []
    private(set) var sentTypes: [String] = []
    private(set) var openingFrame: String?
    private(set) var isClosed = false

    static let turnDetectionOff = "turn-detection-off"
    static let turnDetectionIsOff =
        #"{"type":"session.updated","session":{"type":"transcription","audio":{"input":{"turn_detection":null}}}}"#
    static let commit = "input_audio_buffer.commit"
    static let emptyCommit = #"{"type":"error","error":{"code":"input_audio_buffer_commit_empty"}}"#

    init(replies: [String: [String]], closesAfter: String? = nil) {
        self.replies = replies
        self.closesAfter = closesAfter
    }

    nonisolated var socket: RecognitionSocket {
        RecognitionSocket(
            send: { try await self.send($0) },
            receive: { try await self.receive() },
            close: { await self.close() })
    }

    func waitUntilSent(_ type: String) async {
        guard sentTypes.contains(type) == false else { return }
        await withCheckedContinuation { sendWaiters.append((type, $0)) }
    }

    private func send(_ frame: String) throws {
        guard isClosed == false else { throw Closed() }
        openingFrame = openingFrame ?? frame
        let event = try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any]
        let endsTurnDetection = frame.contains(#""input":{"turn_detection":null}"#)
        let type = endsTurnDetection ? Self.turnDetectionOff : event?["type"] as? String ?? "untyped"
        sentTypes.append(type)
        for waiter in sendWaiters where waiter.type == type { waiter.continuation.resume() }
        sendWaiters.removeAll { $0.type == type }
        if sentTypes.count(where: { $0 == type }) == 1 {
            inbox += replies[type] ?? (endsTurnDetection ? [Self.turnDetectionIsOff] : [])
        }
        deliver()
        if type == closesAfter { close() }
    }

    private func receive() async throws -> RealtimeFrame {
        if inbox.isEmpty == false { return .text(inbox.removeFirst()) }
        guard isClosed == false else { throw Closed() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }

    private func close() {
        isClosed = true
        receiver?.resume(throwing: Closed())
        receiver = nil
    }

    private func deliver() {
        guard let receiver, inbox.isEmpty == false else { return }
        self.receiver = nil
        receiver.resume(returning: .text(inbox.removeFirst()))
    }
}
