import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

/// Issue #131: on macOS `/tmp` is a symlink to `/private/tmp`, and Foundation only rewrites `/private/tmp/…`
/// to `/tmp/…` once the path exists. The staging check must give the same answer before and after the
/// directories are created, without loosening its containment rules.
final class BaseStagingPathTests: XCTestCase {
    private func privateTmpHome() throws -> URL {
        let top = URL(fileURLWithPath: "/private/tmp/cch-test-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: top) }
        return top.appendingPathComponent("home", isDirectory: true)
    }

    private func mkdir(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func testPrivateTmpStagingIsAcceptedBeforeAndAfterCreation() throws {
        let paths = CCHPaths(root: try privateTmpHome())
        let staging = paths.baseStagingDir(UUID())
        XCTAssertTrue(paths.root.path.hasPrefix("/private/tmp/"))
        XCTAssertTrue(paths.isBaseStagingDirectory(staging), "nothing exists yet")
        try mkdir(paths.root)
        XCTAssertTrue(paths.isBaseStagingDirectory(staging), "root exists, run does not")
        try mkdir(paths.runDir)
        XCTAssertTrue(paths.isBaseStagingDirectory(staging), "run exists, staging does not")
        try mkdir(staging)
        XCTAssertTrue(paths.isBaseStagingDirectory(staging), "staging exists (commitBaseStaging)")
    }

    func testPathsBuiltAfterRootExistsStillAcceptStaging() throws {
        let home = try privateTmpHome()
        try mkdir(home.appendingPathComponent("run", isDirectory: true))
        let paths = CCHPaths(root: home)
        let staging = paths.baseStagingDir(UUID())
        XCTAssertTrue(paths.isBaseStagingDirectory(staging))
        try mkdir(staging)
        XCTAssertTrue(paths.isBaseStagingDirectory(staging))
        let listed = try FileManager.default.contentsOfDirectory(at: paths.runDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(listed.filter(paths.isBaseStagingDirectory).count, 1, "cleanStaging still finds it")
    }

    func testUnsafeOrMisnamedPathsAreRejected() throws {
        let paths = CCHPaths(root: try privateTmpHome())
        try mkdir(paths.runDir)
        let name = "base-staging-\(UUID().uuidString)"
        let run = paths.runDir.path
        let rejected = [
            run + "/../run/" + name,
            run + "/./" + name,
            run + "/x/../" + name,
            paths.root.path + "/" + name,
            paths.root.path + "/base/" + name,
            "/private/tmp/" + name,
            run + "/base-staging-not-a-uuid",
            run + "/base-staging-",
            run + "/staging-" + UUID().uuidString,
            run + "/" + name + "/inner",
        ]
        for path in rejected {
            XCTAssertFalse(paths.isBaseStagingDirectory(URL(fileURLWithPath: path, isDirectory: true)), path)
        }
    }

    func testSymlinkedRunOrStagingIsRejected() throws {
        let home = try privateTmpHome()
        let outside = home.deletingLastPathComponent().appendingPathComponent("outside", isDirectory: true)
        try mkdir(home)
        try mkdir(outside)
        let paths = CCHPaths(root: home)
        let name = "base-staging-\(UUID().uuidString)"

        try FileManager.default.createSymbolicLink(at: paths.runDir, withDestinationURL: outside)
        XCTAssertFalse(paths.isBaseStagingDirectory(paths.runDir.appendingPathComponent(name, isDirectory: true)))
        try mkdir(outside.appendingPathComponent(name, isDirectory: true))
        XCTAssertFalse(paths.isBaseStagingDirectory(paths.runDir.appendingPathComponent(name, isDirectory: true)))

        try FileManager.default.removeItem(at: paths.runDir)
        try mkdir(paths.runDir)
        let link = paths.runDir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertFalse(paths.isBaseStagingDirectory(link), "staging itself must not be a symlink")

        let alias = home.deletingLastPathComponent().appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: paths.runDir)
        let viaAlias = alias.appendingPathComponent("base-staging-\(UUID().uuidString)", isDirectory: true)
        XCTAssertFalse(paths.isBaseStagingDirectory(viaAlias), "a path outside root/run must not get in via a link")
    }

    /// PR #133 review: a `run` that `realpath` cannot walk must not be rebuilt as a literal missing `run`.
    func testUnwalkableRunIsRejected() throws {
        let home = try privateTmpHome()
        try mkdir(home)
        let paths = CCHPaths(root: home)
        let staging = paths.baseStagingDir(UUID())
        let fm = FileManager.default

        try fm.createSymbolicLink(atPath: paths.runDir.path, withDestinationPath: home.path + "/missing")
        XCTAssertFalse(paths.isBaseStagingDirectory(staging), "run is a dangling symlink")
        try fm.removeItem(at: paths.runDir)

        XCTAssertTrue(fm.createFile(atPath: paths.runDir.path, contents: Data()))
        XCTAssertFalse(paths.isBaseStagingDirectory(staging), "run is a regular file")
        try fm.removeItem(at: paths.runDir)

        try mkdir(paths.runDir)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: paths.runDir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: paths.runDir.path) }
        XCTAssertFalse(paths.isBaseStagingDirectory(staging), "run is unsearchable")
    }

    func testUnusableStagingEntryIsRejected() throws {
        let paths = CCHPaths(root: try privateTmpHome())
        try mkdir(paths.runDir)
        let fm = FileManager.default

        let dangling = paths.baseStagingDir(UUID())
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: paths.root.path + "/missing")
        XCTAssertFalse(paths.isBaseStagingDirectory(dangling), "staging is a dangling symlink")

        let file = paths.baseStagingDir(UUID())
        XCTAssertTrue(fm.createFile(atPath: file.path, contents: Data()))
        XCTAssertFalse(paths.isBaseStagingDirectory(file), "staging is a regular file")
    }
}
