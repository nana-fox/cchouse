import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

/// Downloads every pinned component from its real source. The manual macOS verification enables it.
final class ColdDownloadTests: XCTestCase {
    func testPinnedComponentsDownloadIntoAnEmptyRoot() async throws {
        guard ProcessInfo.processInfo.environment["CCH_COLD_DOWNLOAD"] == "1" else {
            throw XCTSkip("set CCH_COLD_DOWNLOAD=1 to download about 776 MB")
        }
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources").standardizedFileURL
        let manifest = try JSONDecoder().decode(
            RuntimeManifest.self, from: Data(contentsOf: resources.appendingPathComponent("runtime-manifest.json")))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-cold-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        // The downloader publishes a file only after its size and SHA-256 match the manifest.
        let downloader = ComponentDownloader(paths: CCHPaths(root: root), resources: resources)
        let system = try await downloader.prepareSystemComponents(manifest) { _ in }
        guard system.debPackages.count == manifest.debPackages.count else {
            return XCTFail("downloaded \(system.debPackages.count) of \(manifest.debPackages.count) packages")
        }
        _ = try await downloader.prepareClaudeCode(manifest) { _ in }
        print("Cold download verified \(manifest.debPackages.count + 2) components")
    }
}
