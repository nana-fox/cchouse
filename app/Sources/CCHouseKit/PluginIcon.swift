import CCHCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Reads optional icons from sealed artifacts. File access and decoding run off the main actor.
actor PluginIcon {
    enum ThumbnailSize: Int, Sendable {
        case sheet = 48
        case card = 40
    }

    struct Request: Equatable, Sendable {
        let paths: CCHPaths
        let sha256: String
        let treeSHA256: String
        let size: ThumbnailSize
    }

    static let shared = PluginIcon()
    private static let maxBytes = 64 * 1024
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private let sheetCache = makeCache()
    private let cardCache = makeCache()

    func image(for request: Request) -> CGImage? {
        guard !Task.isCancelled, PluginRules.validDigest(request.sha256), PluginRules.validDigest(request.treeSHA256)
        else { return nil }
        let cache = request.size == .sheet ? sheetCache : cardCache
        let key = request.treeSHA256 as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let data = try? Self.readIcon(for: request), let image = Self.thumbnail(from: data, size: request.size)
        else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    enum Fallback: Equatable, Sendable {
        case monogram(String)
        case symbol(String)

        static let desktopApp: Self = .symbol("macwindow")
    }

    static func fallback(for name: String, application: Bool = false) -> Fallback {
        application ? .desktopApp : .monogram(monogram(for: name))
    }

    static func monogram(for name: String) -> String {
        guard let first = name.first else { return "" }
        let grapheme = String(first)
        if let byte = grapheme.utf8.first, grapheme.utf8.count == 1, (97...122).contains(byte) {
            return grapheme.uppercased()
        }
        return grapheme
    }

    private static func makeCache() -> NSCache<NSString, CGImage> {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 128
        return cache
    }

    private static func readIcon(for request: Request) throws -> Data? {
        let paths = request.paths
        guard let root = try PluginDirectory.openRoot(paths.root, prepare: false),
              let plugins = try root.openDirectory(paths.pluginsDir.lastPathComponent, mode: 0o700),
              let share = try plugins.openDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755),
              let artifact = try share.openDirectory(request.sha256, mode: 0o555),
              let file = try artifact.openRegular("icon.png", mode: 0o444) else { return nil }

        let length = try PluginFiles.stat(file.fileDescriptor).st_size
        guard (Int64(pngSignature.count)...Int64(maxBytes)).contains(length),
              let bytes = try file.read(upToCount: maxBytes + 1), bytes.count == length,
              bytes.starts(with: pngSignature) else { return nil }
        return bytes
    }

    private static func thumbnail(from data: Data, size: ThumbnailSize) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
              CGImageSourceGetType(source) == UTType.png.identifier as CFString,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width == height, (1...512).contains(width) else { return nil }

        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: size.rawValue
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == image.height, (1...size.rawValue).contains(image.width) else { return nil }
        return image
    }
}

struct PluginIconView: View {
    @Environment(\.colorSchemeContrast) private var contrast

    let name: String
    let artifact: PluginLibrary.Entry?
    let paths: CCHPaths
    let size: CGFloat
    var fallback: PluginIcon.Fallback? = nil
    var contrastOverride: ColorSchemeContrast? = nil

    @State private var loaded: (request: PluginIcon.Request, image: CGImage)?

    var resolvedFallback: PluginIcon.Fallback {
        fallback ?? .monogram(PluginIcon.monogram(for: name))
    }

    private var increasedContrast: Bool {
        (contrastOverride ?? contrast) == .increased
    }

    var body: some View {
        let request = artifact.map {
            PluginIcon.Request(paths: paths, sha256: $0.sha256, treeSHA256: $0.treeSHA256,
                               size: size <= 20 ? .card : .sheet)
        }
        let shape = RoundedRectangle(cornerRadius: size / 5)
        let foreground = increasedContrast ? Palette.ink : Palette.ink2
        Group {
            if let loaded, loaded.request == request {
                Image(decorative: loaded.image, scale: 2)
                    .resizable()
                    .scaledToFit()
                    .clipShape(shape)
            } else {
                shape.fill(Palette.controlSurface)
                    .overlay {
                        switch resolvedFallback {
                        case .monogram(let glyph):
                            Text(verbatim: glyph)
                                .font(.system(size: size / 2, weight: .semibold))
                                .foregroundStyle(foreground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                                .padding(2)
                        case .symbol(let systemName):
                            Image(systemName: systemName)
                                .font(.system(size: size * 0.52, weight: .medium))
                                .foregroundStyle(foreground)
                        }
                    }
                    .overlay {
                        if increasedContrast {
                            shape.strokeBorder(Palette.hairline2, lineWidth: 1)
                        }
                    }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: request) {
            guard let request, let image = await PluginIcon.shared.image(for: request), !Task.isCancelled else { return }
            loaded = (request, image)
        }
    }
}
