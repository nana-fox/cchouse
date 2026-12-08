import CCHCore
import XCTest

final class GitWorktreeDiagnosticTests: XCTestCase {
    func testNonGitDirectoryAndStandardRepositoryHaveNoNotice() throws {
        try withFixture { fixture in
            XCTAssertNil(fixture.notice(roots: []))
            try FileManager.default.createDirectory(at: fixture.dotGit, withIntermediateDirectories: false)
            XCTAssertNil(fixture.notice(roots: []))
        }
    }

    func testRelativeGitDirAndCommondirWithinSingleSharedRootHaveNoNotice() throws {
        try withFixture { fixture in
            try fixture.writePointer("../../main/.git/worktrees/wt")
            try fixture.writeCommondir("../..")
            XCTAssertNil(fixture.notice(roots: [fixture.root]))
        }
    }

    func testUnsharedWorktreeTargetDetectedFromSubdirectoryWithoutFollowingPrefixMatches() throws {
        try withFixture { fixture in
            try fixture.writePointer("../../main/.git/worktrees/wt")
            let notice = try XCTUnwrap(fixture.notice(roots: [fixture.worktree, fixture.root.appendingPathComponent("mai")]))
            XCTAssertTrue(notice.contains("主仓库（~/main）"))
            XCTAssertTrue(notice.contains("请将主仓库目录一并加入共享"))
        }
    }

    func testAbsoluteGitDirWithinSingleSharedRootSuggestsRelativePaths() throws {
        try withFixture { fixture in
            try fixture.writePointer(fixture.admin.path)
            let notice = try XCTUnwrap(fixture.notice(roots: [fixture.root]))
            XCTAssertTrue(notice.contains("绝对路径（~/main）"))
            XCTAssertTrue(notice.contains("git worktree repair --relative-paths"))
            XCTAssertNil(fixture.notice(roots: [fixture.root], samePathActive: true))
        }
    }

    func testAbsoluteCommondirWithinSingleSharedRootSuggestsRelativePaths() throws {
        try withFixture { fixture in
            try fixture.writePointer("../../main/.git/worktrees/wt")
            try fixture.writeCommondir(fixture.main.appendingPathComponent(".git").path)
            let notice = try XCTUnwrap(fixture.notice(roots: [fixture.root]))
            XCTAssertTrue(notice.contains("绝对路径（~/main）"))
            XCTAssertTrue(notice.contains("git worktree repair --relative-paths"))
            XCTAssertNil(fixture.notice(roots: [fixture.root], samePathActive: true))
        }
    }

    func testSeparateSharesRequireSamePathMappingForRelativeAndAbsoluteGitDir() throws {
        try withFixture { fixture in
            try fixture.writeCommondir("../..")
            let shared = [fixture.worktree, fixture.main]
            for pointer in ["../../main/.git/worktrees/wt", fixture.admin.path] {
                try fixture.writePointer(pointer)
                let notice = try XCTUnwrap(fixture.notice(roots: shared), pointer)
                XCTAssertTrue(notice.contains("与主仓库（~/main）位于不同共享目录"), notice)
                XCTAssertTrue(notice.contains("共享二者的共同父目录"), notice)
                XCTAssertNil(fixture.notice(roots: shared, samePathActive: true))
            }
        }
    }

    func testCommondirCanReferOutsideTheSharedGitDir() throws {
        try withFixture { fixture in
            let admin = fixture.worktree.appendingPathComponent("admin")
            try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: false)
            try fixture.writePointer("admin")
            try Data("../../../main/.git\n".utf8).write(to: admin.appendingPathComponent("commondir"))
            let notice = try XCTUnwrap(fixture.notice(roots: [fixture.worktree]))
            XCTAssertTrue(notice.contains("主仓库（~/main）"))
            XCTAssertTrue(notice.contains("不在当前账号的共享目录内"))
            let separate = try XCTUnwrap(fixture.notice(roots: [fixture.worktree, fixture.main]))
            XCTAssertTrue(separate.contains("位于不同共享目录"), separate)
        }
    }

    func testDotGitSymlinkAndOversizeFileAreIgnored() throws {
        try withFixture { fixture in
            let pointer = fixture.root.appendingPathComponent("git-pointer")
            try Data("gitdir: \(fixture.admin.path)\n".utf8).write(to: pointer)
            try FileManager.default.createSymbolicLink(at: fixture.dotGit, withDestinationURL: pointer)
            XCTAssertNil(fixture.notice(roots: []))

            try FileManager.default.removeItem(at: fixture.dotGit)
            try fixture.writePointer(fixture.admin.path + "\n" + String(repeating: "x", count: 4096))
            XCTAssertNil(fixture.notice(roots: []))
        }
    }

    func testUnavailableGitDirUsesLexicalFallback() throws {
        try withFixture { fixture in
            try FileManager.default.removeItem(at: fixture.main)
            try fixture.writePointer("../../missing/../main/.git/worktrees/wt")
            let display = FolderPolicy.display(fixture.main.path, home: fixture.root.path)
            let notice = try XCTUnwrap(fixture.notice(roots: [fixture.worktree]))
            XCTAssertTrue(notice.contains("主仓库（\(display)）"), notice)
            XCTAssertNil(fixture.notice(roots: [fixture.worktree, fixture.main], samePathActive: true))
        }
    }

    private struct Fixture {
        let root: URL
        var main: URL { root.appendingPathComponent("main") }
        var worktree: URL { root.appendingPathComponent("trees/wt") }
        var subdirectory: URL { worktree.appendingPathComponent("src/file") }
        var dotGit: URL { worktree.appendingPathComponent(".git") }
        var admin: URL { main.appendingPathComponent(".git/worktrees/wt") }

        func writePointer(_ target: String) throws {
            try Data("gitdir: \(target)\n".utf8).write(to: dotGit)
        }

        func writeCommondir(_ target: String) throws {
            try Data("\(target)\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        }

        func notice(roots: [URL], samePathActive: Bool = false) -> String? {
            GitWorktreeDiagnostic.notice(hostCwd: subdirectory.path, sharedRoots: roots.map(\.path),
                                         samePathActive: samePathActive, home: root.path)
        }
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = Fixture(root: root)
        try FileManager.default.createDirectory(at: fixture.subdirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fixture.admin, withIntermediateDirectories: true)
        try body(fixture)
    }
}
