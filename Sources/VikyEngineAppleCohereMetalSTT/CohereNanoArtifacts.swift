import CryptoKit
import Foundation
import VikyEngineAppleSupport
import VikyEngineCore

enum CohereNanoArtifacts {
    static let model = "q8q4"
    static let family = ModuleID(rawValue: "cohere-nano")
    static let repository = "snakebird/cohere-transcribe-2.0-nano-metal-q8q4"
    static let revision = "23e893b49131b5ae536cc4179c9bd5973936d95e"
    static let vendorIdentifier = "\(repository)@\(revision)"

    static let files: [File] = [
        .init(
            name: "index.json", bytes: 93_690,
            sha256: "de8e0889760a76b8f28f29ce78341ef1bde7f123b2ca338f1ef4935d7de87bb3"),
        .init(
            name: "vocab.json", bytes: 170_589,
            sha256: "71fdbd5e26b07d5310d59ab46e3dda6e2bc9f143e9ed21a4c47b14ab1604517e"),
        .init(
            name: "alignment.json", bytes: 599_106,
            sha256: "8d9588869cf05c4244e33fd797fafb38677d30ff9fc18f27f50a805d228551f3"),
        .init(
            name: "weights.bin", bytes: 484_884_480,
            sha256: "611d35c61de34ddea2b4671a5b60ee4dd01d93dd563df1a953e6f509bd55629e"),
    ]

    struct File: Sendable {
        let name: String
        let bytes: Int64
        let sha256: String

        func sourceURL() throws(EngineFailure) -> URL {
            guard let url = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(name)") else {
                throw EngineFailure(
                    module: .stt, kind: .recoverable, code: "model-download-failed",
                    message: "Cannot construct the Cohere Nano download URL for \(name)")
            }
            return url
        }

        func size(in directory: URL) -> Int64? {
            let url = directory.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType == .typeRegular
            else { return nil }
            return (attributes[.size] as? NSNumber)?.int64Value
        }

        func verify(in directory: URL) throws {
            guard let size = size(in: directory) else {
                throw ModelLoadErrorMapping.missing(
                    module: .stt, engineName: family.rawValue, directory: directory, detail: name)
            }
            guard size == bytes else {
                throw corrupt("\(size) bytes", expected: "\(bytes) bytes")
            }
            let handle = try FileHandle(forReadingFrom: directory.appendingPathComponent(name))
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 8 * 1024 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                hasher.update(data: chunk)
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard digest == sha256 else {
                throw corrupt("SHA-256 \(digest)", expected: "SHA-256 \(sha256)")
            }
        }

        private func corrupt(_ actual: String, expected: String) -> EngineFailure {
            EngineFailure(
                module: .stt, kind: .recoverable, code: "model-corrupt",
                message: "Cohere Nano \(name) has \(actual), expected \(expected)")
        }
    }
}
