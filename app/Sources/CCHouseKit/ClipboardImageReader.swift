import AppKit
import CCHCore
import UniformTypeIdentifiers

@MainActor
enum ClipboardImageReader {
    private static func imageTypes(in pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        let types = pasteboard.types ?? []
        let preferred: [NSPasteboard.PasteboardType] = [.png, .tiff]
        return preferred.filter { types.contains($0) } + types.filter {
            !preferred.contains($0) && UTType($0.rawValue)?.conforms(to: .image) == true
        }
    }

    /// Do not materialize lazy pasteboard items or read file URLs while deciding whether to prompt.
    static func hasImageOnPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        !imageTypes(in: pasteboard).isEmpty
    }

    static func readPNG(from pasteboard: NSPasteboard = .general) -> Data? {
        var sawImageData = false
        for type in imageTypes(in: pasteboard) {
            guard let bytes = pasteboard.data(forType: type) else { continue }
            sawImageData = true
            if type == .png, bytes.starts(with: GuestProtocol.pngSignature) { return bytes }
            if let png = NSBitmapImageRep(data: bytes)?.representation(using: .png, properties: [:]) { return png }
        }
        return sawImageData ? Data() : nil
    }
}
