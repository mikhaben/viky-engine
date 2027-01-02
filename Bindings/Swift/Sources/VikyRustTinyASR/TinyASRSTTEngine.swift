import Foundation
internal import VikyBridge
import VikyEngineAppleSTTSupport
import VikyEngineAppleSupport
import VikyEngineCore
import VikyRustCore

public struct TinyASRSTTEngine: STTEngine {
    public let id = ModuleID(rawValue: "tinyasr")
    public let capabilities: STTCapabilities

    private let pack: TinyASRPack
    private let directory: URL
    private let hints: STTHintStore

    public init(pack: TinyASRPack, modelDirectory: URL, hints: STTHintStore = STTHintStore()) {
        self.pack = pack
        self.directory = modelDirectory.standardizedFileURL
        self.hints = hints
        capabilities = STTCapabilities(
            streaming: false, languages: Self.languageSupport(for: pack).capabilityList, wantsSampleRate: 16_000)
    }

    public static func languageSupport(for pack: TinyASRPack) -> STTLanguageSupport {
        let codes = pack.languageCodes.map { $0.replacingOccurrences(of: "_", with: "-").lowercased() }
        let bases = codes.compactMap { $0.split(separator: "-").first.map(String.init) }
        return STTLanguageSupport(codes: Set(codes + bases))
    }

    public static func unload(in directory: URL? = nil) async {
        await TinyASRCache.shared.unload(directory?.standardizedFileURL)
    }

    public func isAvailable() async -> Bool {
        pack.isPresent(in: directory)
    }

    public func prepare() async throws(EngineFailure) {
        let use = try STTModelAccess.beginOperation(in: directory)
        defer { use.finish() }
        _ = try await TinyASRCache.shared.model(pack, directory: directory)
    }

    public func transcribe(_ audio: STTAudioSource) -> AsyncThrowingStream<STTResult, Error> {
        let hints = hints.hints
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(try await decode(audio, hints: hints))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func decode(_ audio: STTAudioSource, hints: STTHints) async throws -> STTResult {
        guard case .samples(let samples, let rate) = audio else {
            throw tinyASRFailure(
                code: "stt-batch-only",
                message: "TinyASR transcribes a complete take (capabilities.streaming == false); "
                    + "pass STTAudioSource.samples")
        }
        guard rate == capabilities.wantsSampleRate else {
            throw tinyASRFailure(
                code: "stt-sample-rate-mismatch", message: "TinyASR requires 16,000 Hz audio, received \(rate) Hz")
        }
        if let language = hints.language,
            !Self.languageSupport(for: pack).supports(language.replacingOccurrences(of: "_", with: "-"))
        {
            throw tinyASRFailure(
                code: "stt-language-unsupported", message: "\(pack.name) does not support \(language)")
        }
        let use = try STTModelAccess.beginOperation(in: directory)
        defer { use.finish() }
        let model = try await TinyASRCache.shared.model(pack, directory: directory)
        return try await model.decode(samples, hints: hints, candidates: pack.languageCodes)
    }
}

private func tinyASRFailure(code: String, message: String) -> EngineFailure {
    EngineFailure(module: .stt, kind: .recoverable, code: code, message: message)
}

private actor TinyASRCache {
    static let shared = TinyASRCache()
    private var resident: (file: URL, model: TinyASRModel)?

    func model(_ pack: TinyASRPack, directory: URL) throws(EngineFailure) -> TinyASRModel {
        let file = pack.modelFile(in: directory)
        guard pack.isPresent(in: directory) else {
            if resident?.file == file { resident = nil }
            throw tinyASRFailure(code: "stt-model-missing", message: "Download the \(pack.name) TinyASR pack")
        }
        if let resident, resident.file == file { return resident.model }
        resident = nil
        let model = try TinyASRModel(file: file)
        resident = (file, model)
        return model
    }

    func unload(_ directory: URL?) {
        if directory == nil || resident?.file.deletingLastPathComponent().path == directory?.path {
            resident = nil
        }
    }
}

private final class TinyASRModel: Sendable {
    private let handle: UInt64

    init(file: URL) throws(EngineFailure) {
        let arena = BridgeArena()
        var result = BridgeResult()
        var handle: UInt64 = 0
        let status = withUnsafeMutablePointer(to: &result) { reply in
            ve_tinyasr_open(arena.text(file.path), &handle, UnsafeMutableRawPointer(reply), Self.reply)
        }
        withExtendedLifetime(arena) {}
        guard status == VE_STATUS_OK else { throw Self.failure(status, result) }
        self.handle = handle
    }

    deinit { ve_tinyasr_close(handle) }

    @concurrent
    func decode(_ samples: [Float], hints: STTHints, candidates: [String]) async throws -> STTResult {
        try Task.checkCancellation()
        let arena = BridgeArena()
        var result = BridgeResult()
        let status = samples.withUnsafeBufferPointer { pcm in
            var input = VeTinyASRRequest(
                samples: VeSamples(data: pcm.baseAddress, count: UInt64(pcm.count)),
                language: arena.text(hints.language),
                context: arena.text(hints.context),
                candidates: arena.copy(candidates.map { arena.text($0) }),
                candidate_count: UInt64(candidates.count),
                terms: arena.copy(hints.terms.map { arena.text($0) }),
                term_count: UInt64(hints.terms.count))
            return withUnsafeMutablePointer(to: &result) { reply in
                ve_tinyasr_decode(handle, &input, UnsafeMutableRawPointer(reply), Self.reply) { Task.isCancelled }
            }
        }
        withExtendedLifetime(arena) {}
        try Task.checkCancellation()
        guard let transcript = result.transcript, status == VE_STATUS_OK else {
            throw Self.failure(status, result)
        }
        return transcript
    }

    private struct BridgeResult {
        var transcript: STTResult?
        var failure: EngineFailure?
    }

    private static let reply: VeTinyASRReply = { context, transcript, failure in
        guard let output = context?.assumingMemoryBound(to: BridgeResult.self) else { return }
        output.pointee.transcript = transcript.map { STTResult($0.pointee) }
        output.pointee.failure = failure.map { EngineFailure($0.pointee) }
    }

    private static func failure(_ status: Int32, _ result: BridgeResult) -> EngineFailure {
        result.failure
            ?? tinyASRFailure(code: "stt-native-failed", message: "TinyASR returned bridge status \(status)")
    }
}
