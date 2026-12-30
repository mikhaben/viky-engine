import CohereMetal
import Foundation
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore

public actor CohereNanoModelCache {
    public static let shared = CohereNanoModelCache()

    private var resident: (directory: URL, model: CohereMetal.Engine)?

    public static func isInstalled(in modelDirectory: URL) -> Bool {
        CohereNanoArtifacts.files.allSatisfy { $0.size(in: modelDirectory) == $0.bytes }
    }

    public func load(modelDirectory: URL) async throws(EngineFailure) {
        do {
            try Task.checkCancellation()
            let use = try STTModelAccess.beginOperation(in: modelDirectory)
            defer { use.finish() }
            _ = try model(in: modelDirectory)
        } catch is CancellationError {
            throw ModelLoadErrorMapping.cancelled(
                module: .stt, engineName: CohereNanoArtifacts.family.rawValue, directory: modelDirectory)
        } catch let failure as EngineFailure {
            throw failure
        } catch {
            throw ModelLoadErrorMapping.loadFailure(
                module: .stt, engineName: CohereNanoArtifacts.family.rawValue, directory: modelDirectory, error: error)
        }
    }

    public func unload() async {
        resident = nil
    }

    func unload(modelDirectory: URL) {
        if resident?.directory == Self.canonical(modelDirectory) { resident = nil }
    }

    func decode(_ samples: [Float], language: String?, modelDirectory: URL) throws -> NativeDecodeResult {
        try Task.checkCancellation()
        let use = try STTModelAccess.beginOperation(in: modelDirectory)
        defer { use.finish() }
        let model: CohereMetal.Engine
        do {
            model = try self.model(in: modelDirectory)
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as EngineFailure {
            throw failure
        } catch {
            throw ModelLoadErrorMapping.loadFailure(
                module: .stt, engineName: CohereNanoArtifacts.family.rawValue, directory: modelDirectory, error: error)
        }
        do {
            return try CohereNanoRecognition.decode(samples, language: language) { chunk, code in
                let result = try model.transcribe(chunk, language: code, timestamps: true, confidence: true)
                return (
                    result.text,
                    result.words.map { word in
                        NativeWord(
                            text: word.text, startSeconds: word.start, endSeconds: word.end,
                            confidence: word.confidence.map { Float($0) })
                    }
                )
            }
        } catch {
            try Task.checkCancellation()
            throw NativeRecognizer.failure(
                code: "cohere-nano-transcribe-failed",
                message: "Cohere Transcribe 2 Nano failed on \(samples.count) samples",
                underlying: error.localizedDescription)
        }
    }

    private func model(in directory: URL) throws -> CohereMetal.Engine {
        try CohereNanoProvisioner.checkSupported()
        let directory = Self.canonical(directory)
        if let resident, resident.directory == directory { return resident.model }
        resident = nil
        for file in CohereNanoArtifacts.files {
            try Task.checkCancellation()
            try file.verify(in: directory)
        }
        try Task.checkCancellation()
        let model = try CohereMetal.Engine(folder: directory)
        try Task.checkCancellation()
        resident = (directory, model)
        return model
    }

    private static func canonical(_ directory: URL) -> URL {
        directory.standardizedFileURL.resolvingSymlinksInPath()
    }
}
