import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyRustCore
@testable import VikyRustRecognition

private let credential = "planted-fake-key"

struct SpeechCloudTests {
    @Test(
        .timeLimit(.minutes(1)),
        arguments: zip(
            CloudSpeech.Provider.allCases,
            [
                ["Authorization": "Bearer \(credential)"],
                ["Authorization": "Bearer \(credential)"],
                ["Authorization": "Bearer \(credential)"],
                ["xi-api-key": credential],
                ["x-goog-api-key": credential],
            ]))
    func aLostResponseSendsOneRequestAndReportsOneFailure(
        provider: CloudSpeech.Provider, credentials: [String: String]
    ) async throws {
        let lost = EngineFailure(
            module: .tts, kind: .recoverable, code: "network", message: "the response was lost")
        let sent = SentRequests()
        let session = try cloudSession { request, _ in
            sent.record(request)
            throw lost
        }
        let events = await session.events()
        let ticket = try await session.speak(
            TTSRequest(id: "a", text: "hello"), using: .cloud(speech(provider)))
        #expect(await ticket.ended().reason == .failed(failure: lost))
        await session.shutdown()

        var endings = 0
        for await event in events {
            if case .ended = event { endings += 1 }
        }
        #expect(endings == 1)
        #expect(sent.all.count == 1)
        let request = try #require(sent.all.first)
        #expect(request.httpMethod == "POST")
        for (field, value) in credentials { #expect(request.value(forHTTPHeaderField: field) == value) }
        let bytes = try #require(request.httpBody)
        let body = String(decoding: bytes, as: UTF8.self)
        #expect(body.contains("hello"))
        #expect(body.contains(credential) == false)
        #expect(request.url?.absoluteString.contains(credential) == false)
    }

    @Test(.timeLimit(.minutes(1)))
    func googleSamplesPlayAtTheirDeclaredRate() async throws {
        let response = #"{"output_audio":{"data":"/38=","mime_type":"audio/l16;rate=16000"}}"#
        let session = try cloudSession { _, _ in Data(response.utf8) }
        let events = await session.events()
        let ticket = try await session.speak(
            TTSRequest(id: "a", text: "hello"), using: .cloud(speech(.google)))
        let outcome = await ticket.ended()
        await session.shutdown()

        #expect(outcome.reason == .finished)
        #expect(outcome.playedSeconds == 1.0 / 16_000)
        var rates: [Double] = []
        for await event in events {
            if case .outputOpened(_, let sampleRate) = event { rates.append(sampleRate) }
        }
        #expect(rates == [16_000])
    }

    @Test(.timeLimit(.minutes(1)))
    func anUnreadableResponseIsQuotedWithoutTheKeyItEchoes() async throws {
        let session = try cloudSession { _, _ in Data(#"{"note":"denied for \#(credential)"}"#.utf8) }
        let ticket = try await session.speak(
            TTSRequest(id: "a", text: "hello"), using: .cloud(speech(.google)))
        guard case .failed(let failure) = await ticket.ended().reason else {
            Issue.record("the request did not fail")
            return
        }
        #expect(failure.code == "tts-no-audio")
        #expect(failure.underlying == #"{"note":"denied for [redacted]"}"#)
        await session.shutdown()
    }

    @Test(.timeLimit(.minutes(1)))
    func aRequestWithoutAKeyIsNeverSent() async throws {
        let sent = SentRequests()
        let session = try cloudSession { request, _ in
            sent.record(request)
            return Data()
        }
        let ticket = try await session.speak(
            TTSRequest(id: "a", text: "hello"), using: .cloud(CloudSpeech(provider: .openAI, apiKey: "")))
        guard case .failed(let failure) = await ticket.ended().reason else {
            Issue.record("the request did not fail")
            return
        }
        #expect(failure.code == "missing-api-key")
        #expect(sent.all.isEmpty)
        await session.shutdown()
    }
}

private func cloudSession(send: @escaping CloudSpeech.Send) throws(EngineFailure) -> RustSpeechSession {
    try RustSpeechSession(output: NullAudioOutput(), policy: SessionPolicy(), send: send)
}

private func speech(_ provider: CloudSpeech.Provider) -> CloudSpeech {
    CloudSpeech(provider: provider, model: "model", voice: "voice", apiKey: credential)
}

private final class SentRequests: Sendable {
    private let requests = Mutex<[URLRequest]>([])

    var all: [URLRequest] { requests.withLock { $0 } }

    func record(_ request: URLRequest) {
        requests.withLock { $0.append(request) }
    }
}
