import AppKit

/// Everything on a clipboard, so it can be put back byte for byte.
struct ClipboardSnapshot {
    private let items: [[(type: NSPasteboard.PasteboardType, data: Data)]]

    /// Nil when there is something on the clipboard but macOS won't hand it over.
    init?(_ pasteboard: NSPasteboard) {
        let found = pasteboard.pasteboardItems ?? []
        items = found.map { item in item.types.compactMap { type in item.data(forType: type).map { (type, $0) } } }
        let isEmpty = found.isEmpty && (pasteboard.types ?? []).isEmpty
        guard isEmpty || items.contains(where: { !$0.isEmpty }) else { return nil }
    }

    /// Call after emptying the clipboard.
    func write(to pasteboard: NSPasteboard) {
        let restored = items.map { saved in
            let item = NSPasteboardItem()
            for (type, data) in saved { item.setData(data, forType: type) }
            return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }
}
