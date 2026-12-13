import CCHCore
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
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
    }

    func testLoadsBothThumbnailSizesAndReflectsUpdatedTree() async throws {
        let paths = CCHPaths(root: root)
        let directory = try makeArtifact(in: paths, sha256: archiveSHA256)
        try writeIcon(makePNG(width: 512, height: 512), in: directory)

        let sheet = await icons.image(for: request(paths, size: .sheet))
        XCTAssertEqual(sheet?.width, 48)
        XCTAssertEqual(sheet?.height, 48)
        let card = await icons.image(for: request(paths, size: .card))
        XCTAssertEqual(card?.width, 40)
        XCTAssertEqual(card?.height, 40)

        // NSCache may discard its entries. Check the image after the artifact tree changes.
        try writeIcon(makePNG(width: 16, height: 16), in: directory)
        let newTree = await icons.image(for: request(paths, tree: String(repeating: "d", count: 64), size: .sheet))
        XCTAssertEqual(newTree?.width, 16)
        XCTAssertEqual(newTree?.height, 16)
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
            let image = await icons.image(for: request(paths, size: .sheet))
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

        let missing = await icons.image(for: request(paths, size: .sheet))
        XCTAssertNil(missing)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try FileManager.default.createSymbolicLink(at: icon, withDestinationURL: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let symlink = await icons.image(for: request(paths, size: .sheet))
        XCTAssertNil(symlink)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try FileManager.default.removeItem(at: icon)
        XCTAssertEqual(mkfifo(icon.path, 0o444), 0)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        let fifo = await icons.image(for: request(paths, size: .sheet))
        XCTAssertNil(fifo)
    }

    func testSymlinkedArtifactDirectoryFallsBack() async throws {
        let paths = CCHPaths(root: root)
        let directory = try makeArtifact(in: paths, sha256: archiveSHA256)
        try writeIcon(makePNG(width: 64, height: 64), in: directory)
        let otherSHA256 = String(repeating: "c", count: 64)
        let alias = try XCTUnwrap(paths.pluginArtifact(otherSHA256))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let image = await icons.image(for: request(paths, sha256: otherSHA256, size: .sheet))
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
        let image = await icons.image(for: request(paths, sha256: installed.sha256, tree: installed.treeSHA256, size: .sheet))
        XCTAssertEqual(image?.width, 48)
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
