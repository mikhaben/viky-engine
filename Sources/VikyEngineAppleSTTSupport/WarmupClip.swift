import Foundation
import VikyEngineAppleSupport
import VikyEngineCore

package enum WarmupClip {
    private static let wavHeaderBytes = 44

    package static func samples() throws(EngineFailure) -> [Float] {
        guard let clip = Bundle.module.url(forResource: "warmup-1s-16k", withExtension: "wav") else {
            throw failure("the bundled warmup clip is missing")
        }
        let data: Data
        do {
            data = try Data(contentsOf: clip)
        } catch {
            throw failure("the bundled warmup clip could not be read", underlying: "\(error)")
        }
        guard data.count > wavHeaderBytes else {
            throw failure("the bundled warmup clip is too small to decode")
        }
        do {
            return try WAVCodec.floatSamples(
                fromPCM16LE: data.subdata(in: wavHeaderBytes..<data.count), module: .stt)
        } catch {
            throw failure("the bundled warmup clip is not valid mono PCM16", underlying: "\(error)")
        }
    }

    package static func failure(_ detail: String, underlying: String? = nil) -> EngineFailure {
        EngineFailure(
            module: .stt, kind: .recoverable, code: "stt-model-warmup-failed",
            message: detail, underlying: underlying)
    }
}
