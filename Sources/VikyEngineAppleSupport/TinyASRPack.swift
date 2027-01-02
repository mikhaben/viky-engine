import Foundation

public struct TinyASRPack: Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let languageCodes: [String]
    let model: Artifact
    let common: [Artifact]

    public var downloadBytes: Int64 { artifacts.reduce(0) { $0 + $1.bytes } }

    public func modelFile(in directory: URL) -> URL {
        directory.appendingPathComponent(model.fileName)
    }

    public func isPresent(in directory: URL) -> Bool {
        guard
            let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
            values.isDirectory == true, values.isSymbolicLink == false
        else { return false }
        return artifacts.allSatisfy { $0.isPresent(in: directory) }
    }

    var artifacts: [Artifact] { [model] + common }

    struct Artifact: Hashable, Sendable {
        let fileName: String
        let bytes: Int64
        let sha256: String

        init(_ fileName: String, _ bytes: Int64, _ sha256: String) {
            self.fileName = fileName
            self.bytes = bytes
            self.sha256 = sha256
        }

        var source: URL {
            guard let base = URL(string: "https://huggingface.co") else {
                preconditionFailure("Hugging Face model host URL must be valid")
            }
            return
                base
                .appendingPathComponent(TinyASRPack.repository)
                .appendingPathComponent("resolve")
                .appendingPathComponent(TinyASRPack.revision)
                .appendingPathComponent("models")
                .appendingPathComponent(fileName)
        }

        func isPresent(in directory: URL) -> Bool {
            let url = directory.appendingPathComponent(fileName)
            guard
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            else { return false }
            return values.isRegularFile == true && values.isSymbolicLink == false
                && values.fileSize.map(Int64.init) == bytes
        }
    }

    init(
        _ id: String, _ name: String, _ languageCodes: [String], _ bytes: Int64, _ sha256: String,
        common: [Artifact] = [vad, languageID]
    ) {
        self.id = id
        self.name = name
        self.languageCodes = languageCodes
        model = Artifact("\(id).tzf.gz", bytes, sha256)
        self.common = common
    }
}
