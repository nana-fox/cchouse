import CCHCore
import Combine
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import CCHouseKit

final class PluginIconTests: XCTestCase {
    private let icons = PluginIcon()
    private let archiveSHA256 = String(repeating: "a", count: 64)
    private let treeSHA256 = String(repeating: "b", count: 64)
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try DataLayout.prepare(root)
    }

    override func tearDownWithError() throws {
        let contents = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        while let child = contents?.nextObject() as? URL {
            if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
            }
        }
        try FileManager.default.removeItem(at: root)
        IconProtocol.set(nil)
    }

    func testLoadsBothThumbnailSizesAndReflectsUpdatedTree() async throws {
        let paths = CCHPaths(root: root)
        let directory = try makeArtifact(in: paths, sha256: archiveSHA256)
        try writeIcon(makePNG(width: 512, height: 512), in: directory)

        let hero = await icons.image(for: request(paths, size: .hero))
        XCTAssertEqual(hero?.width, 96)
        XCTAssertEqual(hero?.height, 96)
        let list = await icons.image(for: request(paths, size: .list))
        XCTAssertEqual(list?.width, 64)
        XCTAssertEqual(list?.height, 64)

        // NSCache may discard its entries. Check the image after the artifact tree changes.
        try writeIcon(makePNG(width: 16, height: 16), in: directory)
        let newTree = await icons.image(for: request(paths, tree: String(repeating: "d", count: 64), size: .hero))
        XCTAssertEqual(newTree?.width, 16)
        XCTAssertEqual(newTree?.height, 16)
    }

    @MainActor func testIconGeometryTiersAndCategoryRenderingModes() throws {
        let paths = CCHPaths(root: root)
        XCTAssertEqual(ExtensionRowMetrics.iconSlot, 32)
        XCTAssertEqual(ExtensionRowMetrics.iconSpacing, 12)
        XCTAssertEqual(ExtensionRowMetrics.textLeading, 44)
        XCTAssertEqual(ExtensionRowMetrics.tileSize(for: 32), 26)
        XCTAssertEqual(ExtensionRowMetrics.cornerRadius(forTile: 26), 6)
        XCTAssertEqual(ExtensionRowMetrics.tileSize(for: 48), 39)
        XCTAssertEqual(ExtensionRowMetrics.cornerRadius(forTile: 39), 9)

        let appIndex = PluginIcon.IndexIconSource(category: .app, sha256: archiveSHA256)
        let pluginIndex = PluginIcon.IndexIconSource(category: .plugin, sha256: archiveSHA256)
        let entry = try ExtensionsUXFixture.entry()

        let appListIcon = PluginIconView(name: "Claude Desktop", artifact: nil, paths: paths,
                                         size: ExtensionRowMetrics.iconSlot, fallback: .desktopApp,
                                         indexIcon: appIndex)
        XCTAssertEqual(appListIcon.thumbnailSize, .list)
        XCTAssertEqual(appListIcon.tileSize, 26)
        XCTAssertEqual(appListIcon.tileCornerRadius, 6)
        XCTAssertTrue(appListIcon.usesFullSlotDesktopAppRendering)

        let serviceListIcon = PluginIconView(name: "Magpie", artifact: entry, paths: paths,
                                             size: ExtensionRowMetrics.iconSlot, indexIcon: pluginIndex)
        XCTAssertEqual(serviceListIcon.thumbnailSize, .list)
        XCTAssertEqual(serviceListIcon.tileSize, 26)
        XCTAssertEqual(serviceListIcon.tileCornerRadius, 6)
        XCTAssertFalse(serviceListIcon.usesFullSlotDesktopAppRendering)

        let serviceIndexOnlyIcon = PluginIconView(name: "Magpie", artifact: nil, paths: paths,
                                                  size: ExtensionRowMetrics.iconSlot, indexIcon: pluginIndex)
        XCTAssertFalse(serviceIndexOnlyIcon.usesFullSlotDesktopAppRendering)

        let heroIcon = PluginIconView(name: "Magpie", artifact: entry, paths: paths, size: 48)
        XCTAssertEqual(heroIcon.thumbnailSize, .hero)
        XCTAssertEqual(heroIcon.tileSize, 39)
        XCTAssertEqual(heroIcon.tileCornerRadius, 9)
        XCTAssertFalse(heroIcon.usesFullSlotDesktopAppRendering)

        let fullSlotHero = PluginIconView(name: "Magpie", artifact: entry, paths: paths, size: 48, fillSlot: true)
        XCTAssertEqual(fullSlotHero.thumbnailSize, .hero)
        XCTAssertEqual(fullSlotHero.tileSize, 48)
        XCTAssertEqual(fullSlotHero.tileCornerRadius, 11)
        XCTAssertFalse(fullSlotHero.usesFullSlotDesktopAppRendering)
    }

    func testInvalidPNGsFallBack() async throws {
        let valid = try makePNG(width: 64, height: 64)
        let invalid: [(String, Data)] = [
            ("wrong signature", Data(repeating: 0, count: 8) + valid.dropFirst(8)),
            ("over 64 KiB", valid + Data(repeating: 0, count: 64 * 1024 + 1 - valid.count)),
            ("non-square", try makePNG(width: 64, height: 32)),
            ("over 512 px", try makePNG(width: 513, height: 513)),
            ("truncated PNG", valid.prefix(24))
        ]
        for (index, fixture) in invalid.enumerated() {
            let paths = CCHPaths(root: root.appendingPathComponent(String(index), isDirectory: true))
            let directory = try makeArtifact(in: paths, sha256: archiveSHA256)
            try writeIcon(fixture.1, in: directory)
            let image = await icons.image(for: request(paths, size: .list))
            XCTAssertNil(image, fixture.0)
        }
    }

    func testMissingAndNonRegularIconsFallBack() async throws {
        let paths = CCHPaths(root: root)
        let directory = try makeArtifact(in: paths, sha256: archiveSHA256)
        let icon = directory.appendingPathComponent("icon.png")
        let target = root.appendingPathComponent("target.png")
        try makePNG(width: 64, height: 64).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: target.path)

        let missing = await icons.image(for: request(paths, size: .list))
        XCTAssertNil(missing)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try FileManager.default.createSymbolicLink(at: icon, withDestinationURL: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let symlink = await icons.image(for: request(paths, size: .list))
        XCTAssertNil(symlink)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try FileManager.default.removeItem(at: icon)
        XCTAssertEqual(mkfifo(icon.path, 0o444), 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let fifo = await icons.image(for: request(paths, size: .list))
        XCTAssertNil(fifo)
    }

    func testSymlinkedArtifactDirectoryFallsBack() async throws {
        let paths = CCHPaths(root: root)
        let directory = try makeArtifact(in: paths, sha256: archiveSHA256)
        try writeIcon(makePNG(width: 64, height: 64), in: directory)
        let otherSHA256 = String(repeating: "c", count: 64)
        let alias = try XCTUnwrap(paths.pluginArtifact(otherSHA256))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let image = await icons.image(for: request(paths, sha256: otherSHA256, size: .list))
        XCTAssertNil(image)
    }

    func testArchivePublishesIconAsSealedResourceInTreeDigest() async throws {
        let paths = CCHPaths(root: root)
        let png = try makePNG(width: 64, height: 64)
        let manifest = Data(#"{"schema":0,"id":"hello-http","name":"Hello HTTP","version":"0.1.0","arch":"linux-arm64","entry":"bin/hello-http","health":{"path":"/healthz"},"http":{"methods":["GET"],"path_prefixes":["/"],"response_types":["text/plain"]},"capabilities":["http"]}"#.utf8)
        var elf = Data(repeating: 0, count: 64)
        elf.replaceSubrange(0..<7, with: [0x7f, 69, 76, 70, 2, 1, 1])
        elf[16] = 2
        elf[18] = 183
        elf[20] = 1
        elf[52] = 64

        let staging = root.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: staging.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let members: [(String, Data, Int)] = [("plugin.json", manifest, 0o644), ("bin/hello-http", elf, 0o755),
                                             ("icon.png", png, 0o644)]
        for (name, data, mode) in members {
            let url = staging.appendingPathComponent(name)
            try data.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }

        let archive = root.appendingPathComponent("hello-http.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = staging
        tar.arguments = ["--format=ustar", "--no-mac-metadata", "-czf", archive.path] + members.map { $0.0 }
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)

        let installed = try await PluginArtifactStore(paths: paths).addLocal(archive)
        XCTAssertEqual(installed.id, "hello-http")
        let directory = try XCTUnwrap(paths.pluginArtifact(installed.sha256))
        let icon = directory.appendingPathComponent("icon.png")
        XCTAssertEqual(try Data(contentsOf: icon), png)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: icon.path)[.posixPermissions] as? Int, 0o444)

        var nodes = members.map { name, data, mode in
            let digest = PluginTreeDigest.hex(SHA256.hash(data: data))
            return PluginTreeDigest.Node(name, contents: .file(length: data.count, sha256: digest, executable: mode == 0o755))
        }
        nodes.append(.init("bin", contents: .directory))
        XCTAssertEqual(installed.treeSHA256, PluginTreeDigest.digest(nodes))
        let image = await icons.image(for: request(paths, sha256: installed.sha256, tree: installed.treeSHA256, size: .list))
        XCTAssertEqual(image?.width, 64)
    }

    func testMonogramUsesFirstGraphemeAndUppercasesOnlyASCII() {
        XCTAssertEqual(PluginIcon.monogram(for: "hello-http"), "H")
        XCTAssertEqual(PluginIcon.monogram(for: "扩展"), "扩")
        XCTAssertEqual(PluginIcon.monogram(for: "éclair"), "é")
        XCTAssertEqual(PluginIcon.monogram(for: "👩🏽‍💻 tools"), "👩🏽‍💻")
    }

    @MainActor func testDesktopAppFallbackUsesNeutralMacwindowSymbol() {
        let paths = CCHPaths(root: root)
        XCTAssertEqual(PluginIcon.Fallback.desktopApp, .symbol("macwindow"))
        XCTAssertEqual(PluginIcon.fallback(for: DesktopAppUX.name, application: true), .symbol("macwindow"))
        XCTAssertEqual(PluginIcon.fallback(for: "Claude Desktop", application: true), .desktopApp)
        XCTAssertEqual(PluginIcon.fallback(for: "Hello HTTP", application: false), .monogram("H"))
        XCTAssertEqual(PluginIcon.fallback(for: "Hello HTTP"), .monogram("H"))

        let desktopIcon = PluginIconView(name: "Claude Desktop", artifact: nil, paths: paths, size: 20, fallback: .desktopApp)
        XCTAssertEqual(desktopIcon.resolvedFallback, .symbol("macwindow"))
        let serviceIcon = PluginIconView(name: "Hello HTTP", artifact: nil, paths: paths, size: 20)
        XCTAssertEqual(serviceIcon.resolvedFallback, .monogram("H"))
    }

    func testPrefetchValidatesCachesNotifiesAndReusesOnDiskCache() async throws {
        let paths = CCHPaths(root: root)
        let appPNG = try makePNG(width: 128, height: 128)
        let appDigest = PluginTreeDigest.hex(SHA256.hash(data: appPNG))
        let appRef = IndexIconRef(url: "https://cchouse.app/apps/icons/\(appDigest).png",
                                  sha256: appDigest, size: Int64(appPNG.count))

        let pluginPNG = try makePNG(width: 32, height: 32)
        let pluginDigest = PluginTreeDigest.hex(SHA256.hash(data: pluginPNG))
        let pluginRef = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(pluginDigest).png",
                                     sha256: pluginDigest, size: Int64(pluginPNG.count))

        let calls = OSAllocatedUnfairLock(initialState: 0)
        IconProtocol.set { request in
            calls.withLock { $0 += 1 }
            if request.url?.absoluteString == appRef.url { return .reply(200, [:], appPNG) }
            if request.url?.absoluteString == pluginRef.url { return .reply(200, [:], pluginPNG) }
            return .reply(404, [:], Data())
        }

        let events = OSAllocatedUnfairLock(initialState: [PluginIcon.IndexIconSource]())
        let cancellable = await MainActor.run {
            PluginIcon.didCacheIcon.sink { source in
                events.withLock { $0.append(source) }
            }
        }
        defer { cancellable.cancel() }

        let https = PluginHTTPS(testProtocol: IconProtocol.self)
        let appOK = await icons.prefetch(appRef, category: .app, in: paths, https: https)
        let pluginOK = await icons.prefetch(pluginRef, category: .plugin, in: paths, https: https)
        XCTAssertTrue(appOK)
        XCTAssertTrue(pluginOK)
        XCTAssertEqual(calls.withLock { $0 }, 2)

        // Cached files exist with 0o600 permissions inside Layout 3 icons directories.
        let appFile = paths.appIconsDir.appendingPathComponent("\(appDigest).png")
        let pluginFile = paths.pluginIconsDir.appendingPathComponent("\(pluginDigest).png")
        XCTAssertEqual(try Data(contentsOf: appFile), appPNG)
        XCTAssertEqual(try Data(contentsOf: pluginFile), pluginPNG)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: appFile.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: pluginFile.path)[.posixPermissions] as? Int, 0o600)

        // Second prefetch hits on-disk verified cache with zero network requests.
        let cachedApp = await icons.prefetch(appRef, category: .app, in: paths, https: https)
        let cachedPlugin = await icons.prefetch(pluginRef, category: .plugin, in: paths, https: https)
        XCTAssertTrue(cachedApp)
        XCTAssertTrue(cachedPlugin)
        XCTAssertEqual(calls.withLock { $0 }, 2)

        let received = events.withLock { $0 }
        XCTAssertTrue(received.contains(.init(category: .app, sha256: appDigest)))
        XCTAssertTrue(received.contains(.init(category: .plugin, sha256: pluginDigest)))

        // Both thumbnail sizes load cleanly from the verified local icon cache.
        let appHero = await icons.image(for: .init(paths: paths, indexIcon: .init(category: .app, sha256: appDigest), size: .hero))
        let appList = await icons.image(for: .init(paths: paths, indexIcon: .init(category: .app, sha256: appDigest), size: .list))
        XCTAssertEqual(appHero?.width, 96)
        XCTAssertEqual(appList?.width, 64)
        let pluginList = await icons.image(for: .init(paths: paths, indexIcon: .init(category: .plugin, sha256: pluginDigest), size: .list))
        XCTAssertEqual(pluginList?.width, 32)
    }

    func testPrefetchRejectsRedirectsWrongDigestNonPNGAndBadDimensions() async throws {
        let paths = CCHPaths(root: root)
        let https = PluginHTTPS(testProtocol: IconProtocol.self)
        let validPNG = try makePNG(width: 64, height: 64)
        let validDigest = PluginTreeDigest.hex(SHA256.hash(data: validPNG))
        let validRef = IndexIconRef(url: "https://cchouse.app/apps/icons/\(validDigest).png",
                                    sha256: validDigest, size: Int64(validPNG.count))

        // 1. Redirect rejected.
        IconProtocol.set { _ in
            .redirect(302, "https://cchouse.app/apps/icons/other.png")
        }
        let redirectOK = await icons.prefetch(validRef, category: .app, in: paths, https: https)
        XCTAssertFalse(redirectOK)

        // 2. Wrong digest (different PNG returned) rejected.
        let otherPNG = try makePNG(width: 32, height: 32)
        IconProtocol.set { _ in .reply(200, [:], otherPNG) }
        let wrongDigestOK = await icons.prefetch(validRef, category: .app, in: paths, https: https)
        XCTAssertFalse(wrongDigestOK)

        // 3. Oversized Content-Length rejected.
        IconProtocol.set { _ in .reply(200, ["Content-Length": "65537"], validPNG) }
        let oversizedOK = await icons.prefetch(validRef, category: .app, in: paths, https: https)
        XCTAssertFalse(oversizedOK)

        // 4. Non-PNG bytes with matching SHA-256 rejected.
        let fakeBytes = Data("not-a-png-file-at-all".utf8)
        let fakeDigest = PluginTreeDigest.hex(SHA256.hash(data: fakeBytes))
        let fakeRef = IndexIconRef(url: "https://cchouse.app/apps/icons/\(fakeDigest).png",
                                   sha256: fakeDigest, size: Int64(fakeBytes.count))
        IconProtocol.set { _ in .reply(200, [:], fakeBytes) }
        let nonPNGOK = await icons.prefetch(fakeRef, category: .app, in: paths, https: https)
        XCTAssertFalse(nonPNGOK)

        // 5. Non-square PNG with matching SHA-256 rejected.
        let rectPNG = try makePNG(width: 64, height: 32)
        let rectDigest = PluginTreeDigest.hex(SHA256.hash(data: rectPNG))
        let rectRef = IndexIconRef(url: "https://cchouse.app/apps/icons/\(rectDigest).png",
                                   sha256: rectDigest, size: Int64(rectPNG.count))
        IconProtocol.set { _ in .reply(200, [:], rectPNG) }
        let rectOK = await icons.prefetch(rectRef, category: .app, in: paths, https: https)
        XCTAssertFalse(rectOK)

        // 6. Over-512px PNG with matching SHA-256 rejected.
        let hugePNG = try makePNG(width: 513, height: 513)
        let hugeDigest = PluginTreeDigest.hex(SHA256.hash(data: hugePNG))
        let hugeRef = IndexIconRef(url: "https://cchouse.app/apps/icons/\(hugeDigest).png",
                                   sha256: hugeDigest, size: Int64(hugePNG.count))
        IconProtocol.set { _ in .reply(200, [:], hugePNG) }
        let hugeOK = await icons.prefetch(hugeRef, category: .app, in: paths, https: https)
        XCTAssertFalse(hugeOK)

        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.appIconsDir.path))
    }

    func testCachedIndexIconRejectsSymlinkWrongModeAndTamperedDigest() async throws {
        let paths = CCHPaths(root: root)
        let png = try makePNG(width: 32, height: 32)
        let digest = PluginTreeDigest.hex(SHA256.hash(data: png))
        try FileManager.default.createDirectory(at: paths.appIconsDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.appsDir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.appIconsDir.path)

        let iconFile = paths.appIconsDir.appendingPathComponent("\(digest).png")
        let req = PluginIcon.Request(paths: paths, indexIcon: .init(category: .app, sha256: digest), size: .list)

        // Wrong mode (0o644) rejected.
        try png.write(to: iconFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: iconFile.path)
        let wrongModeImg = await icons.image(for: req)
        XCTAssertNil(wrongModeImg)

        // Tampered bytes (valid PNG with different SHA-256) rejected even with mode 0o600.
        let otherPNG = try makePNG(width: 16, height: 16)
        try otherPNG.write(to: iconFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: iconFile.path)
        let tamperedImg = await icons.image(for: req)
        XCTAssertNil(tamperedImg)

        // Symlinked file rejected.
        let target = root.appendingPathComponent("outside.png")
        try png.write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.removeItem(at: iconFile)
        try FileManager.default.createSymbolicLink(at: iconFile, withDestinationURL: target)
        let symlinkImg = await icons.image(for: req)
        XCTAssertNil(symlinkImg)
    }

    func testIconPriorityArtifactOverCachedIndexOverFallback() async throws {
        let paths = CCHPaths(root: root)
        let directory = try makeArtifact(in: paths, sha256: archiveSHA256)

        // Cache a 32x32 index icon under plugins/icons/<digest>.png.
        let indexPNG = try makePNG(width: 32, height: 32)
        let indexDigest = PluginTreeDigest.hex(SHA256.hash(data: indexPNG))
        try FileManager.default.createDirectory(at: paths.pluginIconsDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.pluginIconsDir.path)
        let cachedFile = paths.pluginIconsDir.appendingPathComponent("\(indexDigest).png")
        try indexPNG.write(to: cachedFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cachedFile.path)

        let indexSource = PluginIcon.IndexIconSource(category: .plugin, sha256: indexDigest)
        let artifactSource = PluginIcon.ArtifactSource(sha256: archiveSHA256, treeSHA256: treeSHA256)

        // 1. Installed plugin WITHOUT artifact icon.png -> falls back to verified cached index-v2 icon (32x32).
        let fromIndex = await icons.image(for: .init(paths: paths, artifact: artifactSource, indexIcon: indexSource, size: .list))
        XCTAssertEqual(fromIndex?.width, 32)

        // 2. Installed plugin WITH artifact icon.png (16x16) -> prefers artifact icon.png over index-v2 icon!
        try writeIcon(makePNG(width: 16, height: 16), in: directory)
        let fromArtifact = await icons.image(for: .init(paths: paths, artifact: artifactSource, indexIcon: indexSource, size: .list))
        XCTAssertEqual(fromArtifact?.width, 16)

        // 3. Uninstalled plugin (artifact: nil) -> uses verified cached index-v2 icon (32x32).
        let uninstalled = await icons.image(for: .init(paths: paths, artifact: nil, indexIcon: indexSource, size: .list))
        XCTAssertEqual(uninstalled?.width, 32)
    }

    private final class IconProtocol: URLProtocol, @unchecked Sendable {
        enum Response: Sendable {
            case reply(Int, [String: String], Data)
            case redirect(Int, String)
        }
        private static let handler = OSAllocatedUnfairLock<(@Sendable (URLRequest) -> Response)?>(initialState: nil)
        static func set(_ block: (@Sendable (URLRequest) -> Response)?) { handler.withLock { $0 = block } }
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            guard let block = Self.handler.withLock({ $0 }), let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            switch block(request) {
            case let .reply(status, extra, data):
                var headers = extra
                if headers["Content-Length"] == nil { headers["Content-Length"] = "\(data.count)" }
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
                client?.urlProtocolDidFinishLoading(self)
            case let .redirect(status, location):
                let target = URL(string: location, relativeTo: url)!.absoluteURL
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                               headerFields: ["Location": location])!
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            }
        }
    }

    private func request(_ paths: CCHPaths, sha256: String? = nil, tree: String? = nil,
                         size: PluginIcon.ThumbnailSize) -> PluginIcon.Request {
        .init(paths: paths, sha256: sha256 ?? archiveSHA256, treeSHA256: tree ?? treeSHA256, size: size)
    }

    private func makeArtifact(in paths: CCHPaths, sha256: String) throws -> URL {
        let url = try XCTUnwrap(paths.pluginArtifact(sha256))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for (directory, mode) in [(paths.pluginsDir, 0o700), (paths.pluginSHA256Dir, 0o755), (url, 0o555)] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: directory.path)
        }
        return url
    }

    private func writeIcon(_ data: Data, in directory: URL) throws {
        let icon = directory.appendingPathComponent("icon.png")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try data.write(to: icon, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: icon.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.3, green: 0.4, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        return data as Data
    }
}
