import Foundation
import VikyEngineAppleSupport
import VikyEngineCore
import VikyRustTinyASR

let models = URL(filePath: "/nonexistent/viky-tinyasr")
let provisioner = TinyASRProvisioner(root: models)
let engine = TinyASRSTTEngine(
    pack: TinyASRPack.catalog[0], modelDirectory: provisioner.directory(for: TinyASRPack.catalog[0]))
do {
    try await engine.prepare()
    fatalError("TinyASR prepared a pack that is not on disk")
} catch {
    precondition(error.code == "stt-model-missing", "TinyASR reported \(error.code)")
    print("tinyasr=\(error.code)")
}
