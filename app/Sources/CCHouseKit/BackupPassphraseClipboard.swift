import AppKit

enum BackupPassphraseClipboard {
    static let marker = NSPasteboard.PasteboardType("com.cchouse.backup-passphrase")
    static let pluginMarker = NSPasteboard.PasteboardType("com.cchouse.plugin-token")
    static let privateMarkers: Set<NSPasteboard.PasteboardType> = [marker, pluginMarker]
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    typealias Schedule = (TimeInterval, @escaping @MainActor () -> Void) -> Void

    @MainActor
    static func copy(_ passphrase: String, to pasteboard: NSPasteboard, marker: NSPasteboard.PasteboardType = marker,
                     clearAfter: TimeInterval = 60,
                     schedule: Schedule = { delay, action in
                         DispatchQueue.main.asyncAfter(deadline: .now() + delay) { action() }
                     }) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(passphrase, forType: .string),
              item.setData(Data(), forType: marker),
              item.setData(Data(), forType: transient) else { return false }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { return false }

        let changeCount = pasteboard.changeCount
        schedule(clearAfter) {
            guard pasteboard.types?.contains(marker) == true,
                  pasteboard.changeCount == changeCount else { return }
            pasteboard.clearContents()
        }
        return true
    }
}
