import XCTest
@testable import CCHCore

/// v0.1.2: account IDs from any display name, the terminal-side 「共享当前目录？」 protocol, and the
/// 「有新版运行环境」 check.
final class AccountIDMakeTests: XCTestCase {
    func testChineseNameBecomesPinyinSlug() {
        XCTAssertEqual(AccountID.make(forDisplayName: "工作号", taken: []).rawValue, "gong-zuo-hao")
        XCTAssertEqual(AccountID.make(forDisplayName: "  个人 Work  ", taken: []).rawValue, "ge-ren-work")
        XCTAssertEqual(AccountID.make(forDisplayName: "Café Lab", taken: []).rawValue, "cafe-lab")
    }

    func testPlainSlugsAreKept() {
        XCTAssertEqual(AccountID.make(forDisplayName: "cc01", taken: []).rawValue, "cc01")
        XCTAssertEqual(AccountID.make(forDisplayName: "Work Account", taken: []).rawValue, "work-account")
    }

    func testDuplicatesGetNumberedSuffix() {
        XCTAssertEqual(AccountID.make(forDisplayName: "工作号", taken: ["gong-zuo-hao"]).rawValue, "gong-zuo-hao-2")
        XCTAssertEqual(AccountID.make(forDisplayName: "工作号", taken: ["gong-zuo-hao", "gong-zuo-hao-2"]).rawValue, "gong-zuo-hao-3")
    }

    func testNothingUsableFallsBackToAccountN() {
        XCTAssertEqual(AccountID.make(forDisplayName: "🚀🔥", taken: []).rawValue, "account-1")
        XCTAssertEqual(AccountID.make(forDisplayName: "   ", taken: ["account-1"]).rawValue, "account-2")
        XCTAssertEqual(AccountID.make(forDisplayName: "", taken: []).rawValue, "account-1")
    }

    func testLongNamesStayValidEvenWhenDeduplicated() {
        let long = String(repeating: "长", count: 40)
        let first = AccountID.make(forDisplayName: long, taken: [])
        XCTAssertTrue(AccountID.isValid(first.rawValue), first.rawValue)
        let second = AccountID.make(forDisplayName: long, taken: [first.rawValue])
        XCTAssertTrue(AccountID.isValid(second.rawValue), second.rawValue)
        XCTAssertTrue(second.rawValue.hasSuffix("-2"), second.rawValue)
        XCTAssertNotEqual(first, second)
        for name in ["a-b-c", "---", "日本語のなまえ", "Ünïcödé", "x".padding(toLength: 64, withPad: "y-", startingAt: 0)] {
            XCTAssertTrue(AccountID.isValid(AccountID.make(forDisplayName: name, taken: []).rawValue), name)
        }
    }
}

final class AttachShareProtocolTests: XCTestCase {
    let id = AccountID("cc01")!

    func testTokenRoundTripsFull64BitInodes() {
        let i = FolderIdentity(dev: UInt64(UInt32.max), ino: UInt64.max - 1)
        XCTAssertEqual(AttachShare.identity(token: AttachShare.token(i)), i)
        for bad in ["", "1", "1:", ":2", "a:b", "1:2:3", "-1:2"] { XCTAssertNil(AttachShare.identity(token: bad), bad) }
    }

    func testAttachShareRoundTripsOnTheWire() throws {
        for share in [AttachShare.ask, .skip, .allow(FolderIdentity(dev: 7, ino: 99))] {
            let req = ControlRequest.attach(id, cols: 80, rows: 24, cwd: "/Users/x/app", exec: ["claude"], share: share)
            XCTAssertEqual(try ControlRequest.parse(req.line()).get(), req)
        }
    }

    func testMalformedShareIsRejected() {
        let base = #"{"cmd":"attach","account":"cc01","cols":80,"rows":24,"cwd":"/x","exec":[]"#
        XCTAssertNoThrow(try ControlRequest.parse(Data((base + "}").utf8)).get()) // old cch: ask
        for tail in [#","share":"allow"}"#, #","share":"allow","share_token":"x"}"#, #","share":"always"}"#] {
            XCTAssertThrowsError(try ControlRequest.parse(Data((base + tail).utf8)).get(), tail)
        }
    }

    func testFolderUnsharedResponseCarriesPathAndToken() throws {
        let line = ControlResponse.error("当前目录未共享", code: "folder_unshared",
                                         extra: ["folder_path": "~/code/app", "share_token": "1:42"])
        let r = try XCTUnwrap(ControlResponse.parse(line.dropLast()))
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.code, "folder_unshared")
        XCTAssertEqual(r.folderPath, "~/code/app")
        XCTAssertEqual(r.shareToken, "1:42")
        let ok = try XCTUnwrap(ControlResponse.parse(ControlResponse.ok(["notice": "n", "cwd": NSNull()]).dropLast()))
        XCTAssertEqual(ok.notice, "n")
        XCTAssertNil(ok.cwd)
    }
}

final class AttachCwdTests: XCTestCase {
    var root: URL!, home: String!, data: String!, project: String!

    override func setUpWithError() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("cwd-\(UUID().uuidString.prefix(8))")
        home = root.appendingPathComponent("home").path
        data = root.appendingPathComponent("home/Library/Application Support/cchouse").path
        project = root.appendingPathComponent("home/code/app").path
        for d in [data!, project!, home + "/.ssh/keys", home + "/code/shared/sub"] {
            try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func resolve(_ cwd: String?, _ share: AttachShare = .ask, folders: [AccountConfig.SharedFolder] = []) -> AttachCwd.Outcome {
        AttachCwd.resolve(cwd, share: share, folders: folders, shareRoot: FolderPolicy.guestShareRoot, home: home, dataRoot: data)
    }

    private func sharedFolder() throws -> AccountConfig.SharedFolder {
        FolderPolicy.makeFolder(try FolderPolicy.inspect(home + "/code/shared"), existing: [])
    }

    func testNoCwdOrGuestPathsNeedNoQuestion() {
        XCTAssertEqual(resolve(nil), .home(notice: nil))
        XCTAssertEqual(resolve(""), .home(notice: nil))
        XCTAssertEqual(resolve("/mnt/share/app"), .guest("/home/claude/share/app"))
        XCTAssertEqual(resolve("/home/claude/share/app/src"), .guest("/home/claude/share/app/src"))
    }

    func testAlreadySharedFolderAndSubfolderMapWithoutAsking() throws {
        let f = try sharedFolder()
        XCTAssertEqual(resolve(home + "/code/shared", folders: [f]), .guest(f.guestMount))
        XCTAssertEqual(resolve(home + "/code/shared/sub", folders: [f]), .guest(f.guestMount + "/sub"))
        // Reached through a symlink: still the same shared folder.
        let link = root.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home + "/code/shared")
        XCTAssertEqual(resolve(link + "/sub", folders: [f]), .guest(f.guestMount + "/sub"))
    }

    func testNestedSharesPreferMostSpecificRegardlessOfOrder() throws {
        let fm = FileManager.default
        let workspace = home + "/workspace"
        let backend = workspace + "/backend"
        let deep = backend + "/src/v1"
        let combiningSub = backend + "/\u{0301}sub"
        let sibling = workspace + "/backend-v2"
        let outside = home + "/workspace-other"
        for d in [deep, combiningSub, sibling, outside] {
            try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        let parent = FolderPolicy.makeFolder(try FolderPolicy.inspect(workspace), existing: [], alias: "workspace")
        let child = FolderPolicy.makeFolder(try FolderPolicy.inspect(backend), existing: [parent], alias: "api")
        let linkToDeep = root.appendingPathComponent("link-deep").path
        try fm.createSymbolicLink(atPath: linkToDeep, withDestinationPath: deep)
        let outsideSnap = try FolderPolicy.inspect(outside)

        for folders in [[parent, child], [child, parent]] {
            XCTAssertEqual(resolve(workspace, folders: folders), .guest("/home/claude/share/workspace"))
            XCTAssertEqual(resolve(backend, folders: folders), .guest("/home/claude/share/api"))
            XCTAssertEqual(resolve(deep, folders: folders), .guest("/home/claude/share/api/src/v1"))
            XCTAssertEqual(resolve(combiningSub, folders: folders), .guest("/home/claude/share/api/\u{0301}sub"))
            XCTAssertEqual(resolve(linkToDeep, folders: folders), .guest("/home/claude/share/api/src/v1"))
            XCTAssertEqual(resolve(sibling, folders: folders), .guest("/home/claude/share/workspace/backend-v2"))
            XCTAssertEqual(resolve(outside, folders: folders), .ask(outsideSnap))
        }
    }

    func testNestedSharesExcludeUnauthorizedEntriesInBothOrders() throws {
        let fm = FileManager.default
        let workspace = home + "/workspace-auth"
        let backend = workspace + "/backend"
        let deep = backend + "/src"
        let sibling = workspace + "/backend-v2"
        for d in [deep, sibling] {
            try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        let parent = FolderPolicy.makeFolder(try FolderPolicy.inspect(workspace), existing: [], alias: "workspace")
        let child = FolderPolicy.makeFolder(try FolderPolicy.inspect(backend), existing: [parent], alias: "api")

        // Unauthorized child (missing identity / stale identity / symlink hostPath) must not be selected over verified parent.
        let noIdentityChild = AccountConfig.SharedFolder(id: "child-no-id", hostPath: child.hostPath, guestMount: child.guestMount, identity: nil)
        let staleIdentityChild = AccountConfig.SharedFolder(id: "child-stale-id", hostPath: child.hostPath, guestMount: child.guestMount, identity: FolderIdentity(dev: 0, ino: 0))
        let childLink = root.appendingPathComponent("link-backend").path
        try fm.createSymbolicLink(atPath: childLink, withDestinationPath: backend)
        let symlinkChild = AccountConfig.SharedFolder(id: "child-symlink", hostPath: childLink, guestMount: child.guestMount, identity: child.identity)
        for badChild in [noIdentityChild, staleIdentityChild, symlinkChild] {
            for folders in [[parent, badChild], [badChild, parent]] {
                XCTAssertEqual(resolve(backend, folders: folders), .guest("/home/claude/share/workspace/backend"))
                XCTAssertEqual(resolve(deep, folders: folders), .guest("/home/claude/share/workspace/backend/src"))
            }
        }

        // Unauthorized parent must not match sibling or parent itself, while verified child still matches.
        let noIdentityParent = AccountConfig.SharedFolder(id: "parent-no-id", hostPath: parent.hostPath, guestMount: parent.guestMount, identity: nil)
        let siblingSnap = try FolderPolicy.inspect(sibling)
        let workspaceSnap = try FolderPolicy.inspect(workspace)
        for folders in [[noIdentityParent, child], [child, noIdentityParent]] {
            XCTAssertEqual(resolve(backend, folders: folders), .guest("/home/claude/share/api"))
            XCTAssertEqual(resolve(deep, folders: folders), .guest("/home/claude/share/api/src"))
            XCTAssertEqual(resolve(sibling, folders: folders), .ask(siblingSnap))
            XCTAssertEqual(resolve(workspace, folders: folders), .ask(workspaceSnap))
        }

        // Unacknowledged sensitive folder must never be authorized or selected in either order.
        let sshKeys = home + "/.ssh/keys"
        let unackedSsh = FolderPolicy.makeFolder(try FolderPolicy.inspect(home + "/.ssh"), existing: [parent], sensitiveAck: false, alias: "ssh")
        for folders in [[parent, unackedSsh], [unackedSsh, parent]] {
            guard case .home(let notice?) = resolve(sshKeys, folders: folders) else {
                return XCTFail("unacknowledged sensitive folder must stay home")
            }
            XCTAssertTrue(notice.contains("~/.ssh"), notice)
        }
    }

    func testUnsharedProjectAsksThenSharesOnlyTheConfirmedDirectory() throws {
        let snap = try FolderPolicy.inspect(project)
        XCTAssertEqual(resolve(project), .ask(snap))
        XCTAssertEqual(resolve(project, .skip), .home(notice: AttachCwd.skippedNotice))
        XCTAssertEqual(resolve(project, .allow(snap.identity)), .share(snap))
    }

    func testDecliningWinsOverConcurrentShareAndGuestPaths() throws {
        let f = try sharedFolder()
        for cwd in [home + "/code/shared/sub", "/mnt/share/app", "/home/claude/share/app", nil] {
            XCTAssertEqual(resolve(cwd, .skip, folders: [f]), .home(notice: AttachCwd.skippedNotice))
        }
    }

    func testDirectorySwappedAfterTheQuestionIsRefused() throws {
        let asked = try FolderPolicy.inspect(project)
        try FileManager.default.removeItem(atPath: project)
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: false)
        guard case .refuse(let msg) = resolve(project, .allow(asked.identity)) else { return XCTFail("swap must refuse") }
        XCTAssertTrue(msg.contains("已拒绝共享"), msg)
        // A bogus identity is refused too.
        guard case .refuse = resolve(project, .allow(FolderIdentity(dev: 1, ino: 1))) else { return XCTFail() }
    }

    /// Home, credential, data and system directories are never offered from the terminal, whatever
    /// the CLI sends (even a matching `allow`).
    func testDangerousDirectoriesNeverAskAndNeverShare() throws {
        for (dir, needle) in [(home!, "是你的整个家目录"), (home + "/.ssh/keys", "存放密钥或凭据的「~/.ssh」"),
                              (data!, "cchouse 数据目录"), (root.path, "是你的整个家目录"), ("/", "系统根目录"),
                              ("/System/Volumes/Data", "系统根目录")] {
            let snap = try FolderPolicy.inspect(dir)
            let oldShare = FolderPolicy.makeFolder(snap, existing: [], sensitiveAck: true)
            for share in [AttachShare.ask, .allow(snap.identity)] {
                let folders = FolderPolicy.warning(for: snap, home: home, dataRoot: data)?.isBlocking == true ? [oldShare] : []
                guard case .home(let notice?) = resolve(dir, share, folders: folders) else {
                    return XCTFail("\(dir) \(share) must stay home")
                }
                XCTAssertTrue(notice.contains(needle), "\(dir): \(notice)")
                XCTAssertTrue(notice.contains("~"), notice)
            }
        }
    }

    func testMissingOrFileCwdRunsInHome() throws {
        guard case .home(let n?) = resolve(home + "/nope") else { return XCTFail() }
        XCTAssertTrue(n.contains("无法共享"), n)
        let file = home + "/code/file.txt"
        try Data().write(to: URL(fileURLWithPath: file))
        guard case .home(let m?) = resolve(file, .allow(FolderIdentity(dev: 0, ino: 0))) else { return XCTFail() }
        XCTAssertTrue(m.contains("不是文件夹"), m)
    }
}

final class BaseFreshnessTests: XCTestCase {
    let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)

    func testMatchingArchiveDigestSuppressesUpdate() {
        XCTAssertFalse(BaseFreshness.officialUpdateAvailable(officialSHA256: a, officialVersion: "9", installedArchiveSHA256: a.uppercased(), installedVersion: "1"))
    }

    func testVersionsWhenNoHashRecorded() {
        XCTAssertTrue(BaseFreshness.officialUpdateAvailable(officialSHA256: a, officialVersion: "0.1.10", installedArchiveSHA256: nil, installedVersion: "0.1.9"))
        XCTAssertFalse(BaseFreshness.officialUpdateAvailable(officialSHA256: a, officialVersion: "0.1.1", installedArchiveSHA256: nil, installedVersion: "0.1.1"))
        XCTAssertFalse(BaseFreshness.officialUpdateAvailable(officialSHA256: a, officialVersion: "0.1.0", installedArchiveSHA256: nil, installedVersion: "0.1.1"))
    }

    func testDifferentArchiveRequiresNewerOfficialVersion() {
        let installed = "13.20261202.1208"
        XCTAssertFalse(updates(from: installed, to: installed, installedDigest: b), "same version")
        XCTAssertFalse(updates(from: installed, to: "13.20261201.1208", installedDigest: b), "older official version")
        XCTAssertTrue(updates(from: installed, to: "13.20261203.1208", installedDigest: b), "newer official version")
    }

    func testUnknownVersionDoesNotOfferUpdate() {
        let version = "13.20261202.1208"
        let unknownVersions: [String?] = [nil, "", "未知版本", "13..1208"]
        for digest in [nil, b] as [String?] {
            for unknown in unknownVersions {
                XCTAssertFalse(updates(from: version, to: unknown, installedDigest: digest), "unknown official version: \(String(describing: unknown))")
                XCTAssertFalse(updates(from: unknown, to: version, installedDigest: digest), "unknown installed version: \(String(describing: unknown))")
            }
        }
    }

    func testNoValidOfficialHashMeansNoUpdate() {
        for bad in [nil, "", "xyz", String(repeating: "g", count: 64)] as [String?] {
            XCTAssertFalse(BaseFreshness.officialUpdateAvailable(officialSHA256: bad, officialVersion: "9", installedArchiveSHA256: b, installedVersion: "1"))
        }
    }

    private func updates(from installedVersion: String?, to officialVersion: String?, installedDigest: String?) -> Bool {
        BaseFreshness.officialUpdateAvailable(officialSHA256: a, officialVersion: officialVersion,
                                              installedArchiveSHA256: installedDigest, installedVersion: installedVersion)
    }
}
