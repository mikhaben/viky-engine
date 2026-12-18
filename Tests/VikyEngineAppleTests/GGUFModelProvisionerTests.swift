import Foundation
import Network
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleSupport

private final class TransferLog: Sendable {
    let calls = Mutex(0)
}

@Suite("GGUF model provisioner", .serialized)
struct GGUFModelProvisionerTests {
    private static let fixture = Data("GGUF synthetic fixture for viky\n".utf8)
    private static let fixtureSHA256 = "559c663b87544019f0f3f84950033194c0584f4e600e28021f792bc96569372d"

    private let root = FileManager.default.temporaryDirectory
        .appending(path: "viky-gguf-\(UUID().uuidString)").standardizedFileURL

    private func artifact(
        id: String = "fixture-q4", fileName: String = "fixture.gguf", bytes: Int64 = 32,
        sha256: String = fixtureSHA256
    ) -> GGUFModelArtifact {
        GGUFModelArtifact(
            id: id, sourceURL: URL(string: "https://example.invalid/fixture.gguf")!, fileName: fileName,
            byteCount: bytes, sha256: sha256)
    }

    private func provisioner(
        _ artifact: GGUFModelArtifact, payload: Data = fixture, log: TransferLog = TransferLog()
    ) -> GGUFModelProvisioner {
        GGUFModelProvisioner(artifacts: [artifact], root: root) { _, destination, received in
            log.calls.withLock { $0 += 1 }
            try payload.write(to: destination)
            received(Int64(payload.count))
        }
    }

    private func drain(_ stream: AsyncThrowingStream<ModelInstallProgress, Error>) async throws -> [Double] {
        var fractions: [Double] = []
        for try await frame in stream { fractions.append(frame.fraction ?? 0) }
        return fractions
    }

    private func failureCode(_ body: () async throws -> Void) async -> String? {
        do {
            try await body()
            return nil
        } catch let failure as EngineFailure {
            return failure.code
        } catch {
            return "\(error)"
        }
    }

    private func entries(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }

    @Test func installsTheExactVerifiedBytesAndAReceipt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let subject = provisioner(artifact())

        let fractions = try await drain(subject.install(model: "fixture-q4"))

        #expect(fractions.last == 1)
        #expect(fractions == fractions.sorted())
        #expect(try Data(contentsOf: subject.fileURL(model: "fixture-q4")) == Self.fixture)
        #expect(await subject.isInstalled(model: "fixture-q4"))
        #expect(entries(root.appending(path: ".staging")).isEmpty)
        #expect(try await subject.requiredBytes(model: "fixture-q4") == 32)
    }

    @Test func aDigestMismatchIsNeverPublished() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let wrong = String(repeating: "0", count: 64)
        let subject = provisioner(artifact(sha256: wrong))

        let code = await failureCode { _ = try await drain(subject.install(model: "fixture-q4")) }

        #expect(code == "model-corrupt")
        #expect(await subject.isInstalled(model: "fixture-q4") == false)
        #expect(entries(root).filter { !$0.hasPrefix(".") }.isEmpty)
        #expect(entries(root.appending(path: ".staging")).isEmpty)
    }

    @Test func aShortTransferIsNeverPublished() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let subject = provisioner(artifact(), payload: Self.fixture.prefix(20))

        let code = await failureCode { _ = try await drain(subject.install(model: "fixture-q4")) }

        #expect(code == "model-corrupt")
        #expect(await subject.isInstalled(model: "fixture-q4") == false)
        #expect(entries(root).filter { !$0.hasPrefix(".") }.isEmpty)
    }

    @Test func cancellingBeforePublicationLeavesNothingInstalled() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let started = AsyncStream<Void>.makeStream()
        let subject = GGUFModelProvisioner(artifacts: [artifact()], root: root) { _, destination, _ in
            try Self.fixture.write(to: destination)
            started.continuation.yield()
            try await Task.sleep(for: .seconds(60))
        }
        let consumer = Task { try await drain(subject.install(model: "fixture-q4")) }
        var iterator = started.stream.makeAsyncIterator()
        await iterator.next()

        consumer.cancel()
        let code = await failureCode { _ = try await consumer.value }
        let staging = root.appending(path: ".staging")
        for _ in 0..<200 where !entries(staging).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(code == nil || code == "model-download-cancelled")
        #expect(entries(staging).isEmpty)
        #expect(await subject.isInstalled(model: "fixture-q4") == false)
        #expect(entries(root).filter { !$0.hasPrefix(".") }.isEmpty)
        _ = try await drain(provisioner(artifact()).install(model: "fixture-q4"))
        #expect(await subject.isInstalled(model: "fixture-q4"))
    }

    @Test func unknownOrEscapingIDsFailBeforeAnyTransfer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let log = TransferLog()
        let unknown = provisioner(artifact(), log: log)
        let escaping = provisioner(artifact(id: "../escape"), log: log)
        let hiddenFile = provisioner(artifact(fileName: ".hidden"), log: log)

        #expect(await failureCode { _ = try await drain(unknown.install(model: "other")) } == "model-unknown")
        #expect(await failureCode { try await unknown.remove(model: "other") } == "model-unknown")
        #expect(await failureCode { _ = try await drain(escaping.install(model: "../escape")) } == "model-path-invalid")
        #expect(
            await failureCode { _ = try await drain(hiddenFile.install(model: "fixture-q4")) }
                == "model-path-invalid")
        #expect(await unknown.isInstalled(model: "other") == false)
        #expect(log.calls.withLock { $0 } == 0)
        #expect(
            FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appending(path: "escape").path)
                == false)
    }

    @Test func aChangedDescriptorDoesNotTrustTheOldReceipt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await drain(provisioner(artifact()).install(model: "fixture-q4"))

        let changed = GGUFModelProvisioner(
            artifacts: [artifact(sha256: String(repeating: "a", count: 64))], root: root)

        #expect(await changed.isInstalled(model: "fixture-q4") == false)
    }

    @Test func removeDeletesALinkedDirectoryWithoutFollowingIt() async throws {
        let outside = FileManager.default.temporaryDirectory.appending(path: "viky-gguf-outside-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Self.fixture.write(to: outside.appending(path: "fixture.gguf"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "fixture-q4"), withDestinationURL: outside)
        let subject = provisioner(artifact())

        #expect(await subject.isInstalled(model: "fixture-q4") == false)
        try await subject.remove(model: "fixture-q4")

        #expect(FileManager.default.fileExists(atPath: outside.appending(path: "fixture.gguf").path))
        #expect(entries(root).filter { !$0.hasPrefix(".") }.isEmpty)
    }

    @Test func removeDeletesTheInstalledModelAndItsReceipt() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let subject = provisioner(artifact())
        _ = try await drain(subject.install(model: "fixture-q4"))

        try await subject.remove(model: "fixture-q4")

        #expect(await subject.isInstalled(model: "fixture-q4") == false)
        #expect(entries(root).filter { !$0.hasPrefix(".") }.isEmpty)
        #expect(entries(root.appending(path: ".viky-receipts")).isEmpty)
    }
}

final class LoopbackHTTPServer: @unchecked Sendable {
    enum Reply {
        case body(Data)
        case status(Int)
        case headersThenStall(Data, declared: Int)
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "gguf-loopback")
    private let reply: Reply
    private let connections = Mutex<[NWConnection]>([])
    private let receivedRequests = Mutex(0)

    var requestCount: Int { receivedRequests.withLock { $0 } }

    init(_ reply: Reply) throws {
        self.reply = reply
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [self] connection in
            connections.withLock { $0.append(connection) }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, _, _ in
                if data != nil { receivedRequests.withLock { $0 += 1 } }
                respond(on: connection)
            }
        }
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { if case .ready = $0 { ready.continuation.yield() } }
        listener.start(queue: queue)
        var iterator = ready.stream.makeAsyncIterator()
        await iterator.next()
        let port = try #require(listener.port?.rawValue)
        return URL(string: "http://127.0.0.1:\(port)/fixture.gguf")!
    }

    func stop() {
        listener.cancel()
        connections.withLock { connections in
            for connection in connections { connection.cancel() }
        }
    }

    private func respond(on connection: NWConnection) {
        let head = { (status: Int, length: Int) in
            Data("HTTP/1.1 \(status) X\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n".utf8)
        }
        switch reply {
        case .body(let data):
            connection.send(
                content: head(200, data.count) + data,
                completion: .contentProcessed { _ in
                    connection.cancel()
                })
        case .status(let code):
            connection.send(content: head(code, 0), completion: .contentProcessed { _ in connection.cancel() })
        case .headersThenStall(let data, let declared):
            connection.send(content: head(200, declared) + data, completion: .contentProcessed { _ in })
        }
    }
}

@Suite("GGUF transfer over loopback HTTP", .serialized, .timeLimit(.minutes(1)))
struct GGUFLoopbackTransferTests {
    private static let fixture = Data("GGUF synthetic fixture for viky\n".utf8)
    private static let fixtureSHA256 = "559c663b87544019f0f3f84950033194c0584f4e600e28021f792bc96569372d"
    private let root = FileManager.default.temporaryDirectory
        .appending(path: "viky-gguf-http-\(UUID().uuidString)").standardizedFileURL

    private func provisioner(_ url: URL, bytes: Int64 = 32, sha256: String = fixtureSHA256) -> GGUFModelProvisioner {
        GGUFModelProvisioner(
            artifacts: [
                GGUFModelArtifact(
                    id: "fixture-q4", sourceURL: url, fileName: "fixture.gguf",
                    byteCount: bytes, sha256: sha256)
            ],
            root: root)
    }

    private func install(_ subject: GGUFModelProvisioner) async -> String? {
        do {
            for try await _ in subject.install(model: "fixture-q4") {}
            return nil
        } catch let failure as EngineFailure {
            return failure.code
        } catch {
            return "\(error)"
        }
    }

    private func published() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { !$0.hasPrefix(".") }
    }

    @Test func theProductionTransferInstallsExactBytes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try LoopbackHTTPServer(.body(Self.fixture))
        defer { server.stop() }
        let subject = provisioner(try await server.start())

        #expect(await install(subject) == nil)
        #expect(try Data(contentsOf: subject.fileURL(model: "fixture-q4")) == Self.fixture)
        #expect(await subject.isInstalled(model: "fixture-q4"))
    }

    @Test func aShortOrWrongResponseIsNeverPublished() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let short = try LoopbackHTTPServer(.body(Self.fixture.prefix(20)))
        defer { short.stop() }
        #expect(await install(provisioner(try await short.start())) == "model-corrupt")

        let tampered = try LoopbackHTTPServer(.body(Data(repeating: 0x47, count: 32)))
        defer { tampered.stop() }
        #expect(await install(provisioner(try await tampered.start())) == "model-corrupt")

        let missing = try LoopbackHTTPServer(.status(404))
        defer { missing.stop() }
        #expect(await install(provisioner(try await missing.start())) == "http-404")

        #expect(published().isEmpty)
    }

    @Test func cancellingAStalledTransferPublishesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try LoopbackHTTPServer(.headersThenStall(Self.fixture.prefix(10), declared: 32))
        defer { server.stop() }
        let subject = provisioner(try await server.start())
        let consumer = Task { await install(subject) }
        try await Task.sleep(for: .milliseconds(300))

        consumer.cancel()
        _ = await consumer.value
        let staging = root.appending(path: ".staging")
        for _ in 0..<200 where !((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(published().isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []).isEmpty)
        #expect(await subject.isInstalled(model: "fixture-q4") == false)
    }
}
