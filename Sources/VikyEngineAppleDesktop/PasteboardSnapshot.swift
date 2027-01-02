import AppKit

@MainActor
struct PasteboardSnapshot {
    private static let maximumMaterializedBytes = 8 * 1024 * 1024

    private let items: [[NSPasteboard.PasteboardType: Data]]

    static func capture(from pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        var totalBytes = 0
        var items: [[NSPasteboard.PasteboardType: Data]] = []
        items.reserveCapacity(pasteboard.pasteboardItems?.count ?? 0)
        for item in pasteboard.pasteboardItems ?? [] {
            var representations: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                guard let data = item.data(forType: type) else { continue }
                totalBytes += data.count
                guard totalBytes <= maximumMaterializedBytes else { return nil }
                representations[type] = data
            }
            items.append(representations)
        }
        return PasteboardSnapshot(items: items)
    }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let restored = items.map { typeMap -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in typeMap { item.setData(data, forType: type) }
            return item
        }
        _ = pasteboard.writeObjects(restored)
    }
}
