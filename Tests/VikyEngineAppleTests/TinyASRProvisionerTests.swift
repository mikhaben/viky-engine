import CryptoKit
import Foundation
import Synchronization
import Testing
import VikyEngineCore

@testable import VikyEngineAppleSupport

@Suite("TinyASR pack provisioner", .serialized, .timeLimit(.minutes(1)))
struct TinyASRProvisionerTests {
    private static let detector = Data("synthetic voice detector".utf8)
    private static let languages = Data("synthetic language detector".utf8)
    private static let common = ["tiny-languages.gz", "tiny-voice.gz"]

    private final class Downloads: Sendable {
        let names = Mutex<[String]>([])
    }

    private let root = FileManager.default.temporaryDirectory
        .appending(path: "viky-tinyasr-\(UUID().uuidString)").standardizedFileURL

    private static func artifact(_ name: String, _ data: Data) -> TinyASRPack.Artifact {
        .init(name, Int64(data.count), SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    private static func model(_ id: String) -> Data { Data("synthetic \(id) model".utf8) }

    private static let packs = ["first", "second"].map { id in
        let model = artifact(id, model(id))
        return TinyASRPack(
            id, id, [id], model.bytes, model.sha256,
            common: [artifact("tiny-voice.gz", detector), artifact("tiny-languages.gz", languages)])
    }

    private static func payload(_ url: URL) -> Data {
        switch url.lastPathComponent {
        case "tiny-voice.gz": detector
        case "tiny-languages.gz": languages
        default: model(String(url.lastPathComponent.prefix { $0 != "." }))
        }
    }

    private func provisioner(
        _ downloads: Downloads = Downloads(), link: TinyASRProvisioner.Link? = nil
    ) -> TinyASRProvisioner {
        let transfer: GGUFModelProvisioner.Transfer = { source, destination, received in
            downloads.names.withLock { $0.append(source.lastPathComponent) }
            let data = Self.payload(source)
            try data.write(to: destination)
            received(Int64(data.count))
        }
        guard let link else { return TinyASRProvisioner(packs: Self.packs, root: root, transfer: transfer) }
        return TinyASRProvisioner(packs: Self.packs, root: root, link: link, transfer: transfer)
    }

    private func drain(_ stream: AsyncThrowingStream<ModelInstallProgress, Error>) async throws -> [Double] {
        var fractions: [Double] = []
        for try await frame in stream { fractions.append(frame.fraction ?? 0) }
        return fractions
    }

    private func file(_ pack: String, _ name: String) -> URL { root.appending(path: "\(pack)/\(name)") }

    private func attributes(_ url: URL) throws -> (inode: UInt64, modified: Date) {
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        return (
            try #require(values[.systemFileNumber] as? NSNumber).uint64Value,
            try #require(values[.modificationDate] as? Date)
        )
    }

    private func writeLegacyPack(_ id: String) throws {
        try FileManager.default.createDirectory(
            at: root.appending(path: id), withIntermediateDirectories: true)
        try Self.model(id).write(to: file(id, "\(id).tzf.gz"))
        try Self.detector.write(to: file(id, "tiny-voice.gz"))
        try Self.languages.write(to: file(id, "tiny-languages.gz"))
    }

    @Test func aSecondPackSharesTheCommonFilesAndOutlivesTheFirst() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let downloads = Downloads()
        let subject = provisioner(downloads)
        _ = try await drain(subject.install(model: "first"))
        downloads.names.withLock { $0 = [] }

        let fractions = try await drain(subject.install(model: "second"))

        #expect(downloads.names.withLock { $0 } == ["second.tzf.gz"])
        #expect(fractions.last == 1)
        #expect(fractions == fractions.sorted())
        for name in Self.common {
            #expect(try attributes(file("first", name)).inode == attributes(file("second", name)).inode)
        }
        try await subject.remove(model: "first")
        #expect(await subject.isInstalled(model: "first") == false)
        #expect(await subject.isInstalled(model: "second"))
        #expect(try Data(contentsOf: file("second", "tiny-voice.gz")) == Self.detector)
    }

    @Test func aFolderInstalledEarlierIsSharedWithoutBeingChanged() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeLegacyPack("first")
        let names = Self.common + ["first.tzf.gz"]
        let before = try names.map { try attributes(file("first", $0)) }
        let downloads = Downloads()
        let subject = provisioner(downloads)

        _ = try await drain(subject.install(model: "second"))
        _ = try await drain(subject.install(model: "first"))

        let after = try names.map { try attributes(file("first", $0)) }
        #expect(downloads.names.withLock { $0 } == ["second.tzf.gz"])
        #expect(before.map(\.inode) == after.map(\.inode))
        #expect(before.map(\.modified) == after.map(\.modified))
        let receipt = ModelInstallCoordinator.receiptURL(
            family: subject.family, model: "first", primaryRoot: root.appending(path: "first"))
        #expect(FileManager.default.fileExists(atPath: receipt.path) == false)
    }

    @Test func aDamagedCommonFileIsDownloadedInsteadOfShared() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeLegacyPack("first")
        let damaged = Data(repeating: 0, count: Self.detector.count)
        try damaged.write(to: file("first", "tiny-voice.gz"))
        let downloads = Downloads()

        _ = try await drain(provisioner(downloads).install(model: "second"))

        #expect(downloads.names.withLock { $0 } == ["second.tzf.gz", "tiny-voice.gz"])
        #expect(try Data(contentsOf: file("first", "tiny-voice.gz")) == damaged)
        #expect(try Data(contentsOf: file("second", "tiny-voice.gz")) == Self.detector)
    }

    @Test func anUnfinishedPackSharesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeLegacyPack("first")
        let downloads = Downloads()
        let subject = provisioner(downloads)
        try ModelReceiptLocation(
            family: subject.family, model: "first", primaryRoot: root.appending(path: "first")
        ).markUnfinishedInstall(module: .stt)

        _ = try await drain(subject.install(model: "second"))

        #expect(downloads.names.withLock { $0 } == ["second.tzf.gz", "tiny-voice.gz", "tiny-languages.gz"])
    }

    @Test(arguments: [(POSIXErrorCode.ENOTSUP, 1), (.EMLINK, 1), (.EACCES, 3)])
    func aVolumeWithoutLinksGetsACopyAndOtherFailuresDownload(code: POSIXErrorCode, transfers: Int) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeLegacyPack("first")
        let downloads = Downloads()
        let subject = provisioner(downloads) { _, _ in throw POSIXError(code) }

        _ = try await drain(subject.install(model: "second"))

        #expect(downloads.names.withLock { $0.count } == transfers)
        #expect(await subject.isInstalled(model: "second"))
        #expect(
            try attributes(file("first", "tiny-voice.gz")).inode != attributes(file("second", "tiny-voice.gz")).inode)
    }

    @Test func cancellingAfterSharingPublishesNothingAndKeepsTheSource() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeLegacyPack("first")
        let started = AsyncStream<Void>.makeStream()
        let subject = TinyASRProvisioner(
            packs: Self.packs, root: root,
            link: { source, destination in
                guard source.lastPathComponent == "tiny-voice.gz" else { throw POSIXError(.EIO) }
                try FileManager.default.linkItem(at: source, to: destination)
            },
            transfer: { source, destination, _ in
                try Self.payload(source).write(to: destination)
                guard source.lastPathComponent == "tiny-languages.gz" else { return }
                started.continuation.yield()
                try await Task.sleep(for: .seconds(60))
            })
        let consumer = Task { try await drain(subject.install(model: "second")) }
        var iterator = started.stream.makeAsyncIterator()
        await iterator.next()

        consumer.cancel()
        _ = try? await consumer.value
        let staging = root.appending(path: ".staging")
        for _ in 0..<200 where try !FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "second").path) == false)
        #expect(await subject.isInstalled(model: "first"))
        #expect(try Data(contentsOf: file("first", "tiny-voice.gz")) == Self.detector)
    }
}
