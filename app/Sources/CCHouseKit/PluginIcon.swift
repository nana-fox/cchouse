import CCHCore
import Combine
import CryptoKit
import Darwin
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Reads optional icons from sealed artifacts and verified local index-v2 icon caches.
/// File access, validation, and decoding run off the main actor.
actor PluginIcon {
    enum ThumbnailSize: Int, Hashable, Sendable {
        case list = 64
        case hero = 96
    }

    struct ArtifactSource: Equatable, Hashable, Sendable {
        let sha256: String
        let treeSHA256: String
    }

    struct IndexIconSource: Equatable, Hashable, Sendable {
        let category: IndexIconCategory
        let sha256: String

        init(category: IndexIconCategory, sha256: String) {
            self.category = category
            self.sha256 = sha256
        }

        init?(category: IndexIconCategory, ref: IndexIconRef?) {
            guard let ref, ref.isValid(for: category) else { return nil }
            self.category = category
            self.sha256 = ref.sha256
        }
    }

    struct Request: Equatable, Sendable {
        let paths: CCHPaths
        let artifact: ArtifactSource?
        let indexIcon: IndexIconSource?
        let size: ThumbnailSize

        init(paths: CCHPaths, artifact: ArtifactSource? = nil, indexIcon: IndexIconSource? = nil, size: ThumbnailSize) {
            self.paths = paths
            self.artifact = artifact
            self.indexIcon = indexIcon
            self.size = size
        }

        init(paths: CCHPaths, sha256: String, treeSHA256: String, size: ThumbnailSize) {
            self.init(paths: paths, artifact: .init(sha256: sha256, treeSHA256: treeSHA256), indexIcon: nil, size: size)
        }
    }

    static let shared = PluginIcon()
    @MainActor static let didCacheIcon = PassthroughSubject<IndexIconSource, Never>()

    private static let maxBytes = Int(IndexIconRef.maxBytes)
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private let listCache = makeCache()
    private let heroCache = makeCache()
    private var inFlight: [String: Task<Bool, Never>] = [:]

    func image(for request: Request) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let cache = request.size == .hero ? heroCache : listCache

        if let artifact = request.artifact,
           PluginRules.validDigest(artifact.sha256), PluginRules.validDigest(artifact.treeSHA256) {
            let key = "artifact:\(request.paths.root.path):\(artifact.treeSHA256)" as NSString
            if let image = cache.object(forKey: key) { return image }
            if let data = try? Self.readArtifactIcon(paths: request.paths, sha256: artifact.sha256),
               let image = Self.thumbnail(from: data, size: request.size) {
                cache.setObject(image, forKey: key)
                return image
            }
        }

        if let indexIcon = request.indexIcon, PluginRules.validDigest(indexIcon.sha256) {
            let key = "index:\(request.paths.root.path):\(indexIcon.category.rawValue):\(indexIcon.sha256)" as NSString
            if let image = cache.object(forKey: key) { return image }
            if let data = try? Self.readCachedIndexIcon(paths: request.paths, category: indexIcon.category,
                                                        sha256: indexIcon.sha256),
               let image = Self.thumbnail(from: data, size: request.size) {
                cache.setObject(image, forKey: key)
                return image
            }
        }

        return nil
    }

    @discardableResult
    func prefetch(_ ref: IndexIconRef, category: IndexIconCategory, in paths: CCHPaths,
                  https: PluginHTTPS = PluginHTTPS(), timeout: TimeInterval = 15) async -> Bool {
        guard !Task.isCancelled, let url = ref.validatedURL(category: category) else { return false }
        if Self.hasValidCachedIndexIcon(paths: paths, category: category, sha256: ref.sha256, expectedSize: ref.size) {
            return true
        }
        let key = "\(paths.root.path)|\(category.rawValue)|\(ref.sha256)"
        if let existing = inFlight[key] {
            return await existing.value
        }
        let task = Task<Bool, Never> {
            do {
                let data = try await https.icon(url: url, size: ref.size, timeout: timeout)
                try Task.checkCancellation()
                guard data.count == Int(ref.size),
                      (Self.pngSignature.count...Self.maxBytes).contains(data.count),
                      data.starts(with: Self.pngSignature),
                      PluginTreeDigest.hex(SHA256.hash(data: data)) == ref.sha256,
                      Self.thumbnail(from: data, size: .hero) != nil else {
                    return false
                }
                try Self.storeCachedIndexIcon(data, category: category, sha256: ref.sha256, in: paths)
                let source = IndexIconSource(category: category, sha256: ref.sha256)
                await MainActor.run {
                    Self.didCacheIcon.send(source)
                }
                return true
            } catch {
                return false
            }
        }
        inFlight[key] = task
        let ok = await task.value
        inFlight[key] = nil
        return ok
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

    private static func readArtifactIcon(paths: CCHPaths, sha256: String) throws -> Data? {
        guard let root = try PluginDirectory.openRoot(paths.root, prepare: false),
              let plugins = try root.openDirectory(paths.pluginsDir.lastPathComponent, mode: 0o700),
              let share = try plugins.openDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755),
              let artifact = try share.openDirectory(sha256, mode: 0o555),
              let file = try artifact.openRegular("icon.png", mode: 0o444) else { return nil }

        let length = try PluginFiles.stat(file.fileDescriptor).st_size
        guard (Int64(pngSignature.count)...Int64(maxBytes)).contains(length),
              let bytes = try file.read(upToCount: maxBytes + 1), bytes.count == length,
              bytes.starts(with: pngSignature) else { return nil }
        return bytes
    }

    private static func readCachedIndexIcon(paths: CCHPaths, category: IndexIconCategory, sha256: String) throws -> Data? {
        guard PluginRules.validDigest(sha256),
              let root = try PluginDirectory.openRoot(paths.root, prepare: false),
              let parent = try root.openDirectory(category.rawValue, mode: 0o700),
              let icons = try parent.openDirectory("icons", mode: 0o700),
              let file = try icons.openRegular("\(sha256).png") else { return nil }

        let info = try PluginFiles.verifyRegular(file)
        guard [0o600, 0o444].contains(info.st_mode & 0o7777) else { return nil }
        let length = info.st_size
        guard (Int64(pngSignature.count)...Int64(maxBytes)).contains(length),
              let bytes = try file.read(upToCount: maxBytes + 1), bytes.count == length,
              bytes.starts(with: pngSignature),
              PluginTreeDigest.hex(SHA256.hash(data: bytes)) == sha256 else { return nil }
        return bytes
    }

    static func hasArtifactIcon(paths: CCHPaths, sha256: String) -> Bool {
        guard PluginRules.validDigest(sha256) else { return false }
        return (try? readArtifactIcon(paths: paths, sha256: sha256)) != nil
    }

    static func hasValidCachedIndexIcon(paths: CCHPaths, category: IndexIconCategory,
                                        sha256: String, expectedSize: Int64) -> Bool {
        guard let data = try? readCachedIndexIcon(paths: paths, category: category, sha256: sha256),
              Int64(data.count) == expectedSize,
              thumbnail(from: data, size: .hero) != nil else { return false }
        return true
    }

    private static func storeCachedIndexIcon(_ data: Data, category: IndexIconCategory,
                                             sha256: String, in paths: CCHPaths) throws {
        try DataLayout.requirePrepared(paths.root)
        guard let root = try PluginDirectory.openRoot(paths.root, prepare: false) else {
            throw PluginStoreError.storeUnavailable
        }
        let parent = try root.ensureDirectory(category.rawValue, mode: 0o700)
        let icons = try parent.ensureDirectory("icons", mode: 0o700)
        try icons.writePrivate(data, to: "\(sha256).png")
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
    var indexIcon: PluginIcon.IndexIconSource? = nil
    /// When true (e.g. 48pt HostConnectConfirmationSheet endpoint), service icon & fallback fill the full
    /// `size × size` slot with continuous corners and a hairline border instead of insetting to `81.25%`.
    var fillSlot: Bool = false

    @State private var loaded: (request: PluginIcon.Request, image: CGImage)?
    @State private var cacheRevision: UInt64 = 0

    private struct LoadKey: Equatable {
        let request: PluginIcon.Request?
        let revision: UInt64
    }

    var resolvedFallback: PluginIcon.Fallback {
        fallback ?? .monogram(PluginIcon.monogram(for: name))
    }

    var thumbnailSize: PluginIcon.ThumbnailSize {
        size <= ExtensionRowMetrics.iconSlot ? .list : .hero
    }

    var tileSize: CGFloat {
        fillSlot ? size : ExtensionRowMetrics.tileSize(for: size)
    }

    var tileCornerRadius: CGFloat {
        ExtensionRowMetrics.cornerRadius(forTile: tileSize)
    }

    /// Desktop app PNGs already carry macOS's 81.25% visual grid margin and shadow,
    /// so they fill the full slot unclipped and without an extra hairline border.
    var usesFullSlotDesktopAppRendering: Bool {
        indexIcon?.category == .app && artifact == nil
    }

    private var increasedContrast: Bool {
        (contrastOverride ?? contrast) == .increased
    }

    var body: some View {
        let artifactSource = artifact.map { PluginIcon.ArtifactSource(sha256: $0.sha256, treeSHA256: $0.treeSHA256) }
        let request: PluginIcon.Request? = (artifactSource != nil || indexIcon != nil)
            ? PluginIcon.Request(paths: paths, artifact: artifactSource, indexIcon: indexIcon,
                                 size: thumbnailSize)
            : nil
        let tile = tileSize
        let shape = RoundedRectangle(cornerRadius: tileCornerRadius, style: .continuous)
        let foreground = increasedContrast ? Palette.ink : Palette.ink2
        let borderColor = increasedContrast ? Palette.hairline2 : Palette.hairline
        let borderWidth: CGFloat = increasedContrast ? 1 : 0.5
        Group {
            if let loaded, loaded.request == request {
                if usesFullSlotDesktopAppRendering {
                    Image(decorative: loaded.image, scale: 2)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                } else {
                    Image(decorative: loaded.image, scale: 2)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: tile, height: tile)
                        .clipShape(shape)
                        .hairlineBorder(shape, borderColor, width: borderWidth)
                }
            } else {
                shape.fill(Palette.controlSurface)
                    .overlay {
                        switch resolvedFallback {
                        case .monogram(let glyph):
                            Text(verbatim: glyph)
                                .font(.system(size: tile * 0.5, weight: .semibold))
                                .foregroundStyle(foreground)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                                .padding(2)
                        case .symbol(let systemName):
                            Image(systemName: systemName)
                                .font(.system(size: tile * 0.52, weight: .medium))
                                .foregroundStyle(foreground)
                        }
                    }
                    .hairlineBorder(shape, borderColor, width: borderWidth)
                    .frame(width: tile, height: tile)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onReceive(PluginIcon.didCacheIcon) { source in
            guard source == indexIcon else { return }
            cacheRevision &+= 1
        }
        .task(id: LoadKey(request: request, revision: cacheRevision)) {
            guard let request, let image = await PluginIcon.shared.image(for: request), !Task.isCancelled else { return }
            loaded = (request, image)
        }
    }
}
