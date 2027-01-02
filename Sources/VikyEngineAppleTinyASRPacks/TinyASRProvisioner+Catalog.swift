import Foundation
import VikyEngineAppleSupport

extension TinyASRProvisioner {
    public init(
        root: URL, evict: @escaping @Sendable (URL) async -> Void = { _ in },
        transfer: @escaping GGUFModelProvisioner.Transfer = GGUFModelProvisioner.urlSessionTransfer
    ) {
        self.init(
            packs: TinyASRPack.catalog, repository: TinyASRPack.repository, revision: TinyASRPack.revision,
            root: root, evict: evict, transfer: transfer)
    }
}
