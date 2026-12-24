import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

final class HostSecretStoreTests: XCTestCase {
    /// AccountStore under XCTest uses memory and never writes secrets to the data directory.
    func testAccountStoreUsesMemoryUnderTest() throws {
        let paths = CCHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cch-kit-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = AccountStore(paths: paths)
        XCTAssertEqual(store.secrets.kind, .memory)
        try store.secrets.save(ProxySecret(exit: "socks5://u:p@192.0.2.1:1080"), for: AccountID("cc01")!)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.root.appendingPathComponent("secrets").path))
    }

    func testInjectedFileStoreIsUsed() throws {
        let paths = CCHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent("cch-kit-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: paths.root) }
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: paths.root))
        XCTAssertEqual(store.secrets.kind, .file)
        try store.secrets.save(ProxySecret(exit: "socks5://u:p@192.0.2.1:1080"), for: AccountID("cc01")!)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.root.appendingPathComponent("secrets/cc01.json").path))
    }

    /// The login-Keychain implementation is gone for good (storage-layout.md): no Security keychain calls.
    func testNoKeychainCodeRemains() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardizedFileURL
        let e = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var checked = 0
        for case let f as URL in e where f.pathExtension == "swift" {
            let text = try String(contentsOf: f, encoding: .utf8)
            for needle in ["SecItem", "kSecClass", "KeychainSecretStore", "SecCodeCopySelf"] {
                XCTAssertFalse(text.contains(needle), "\(f.lastPathComponent) contains \(needle)")
            }
            checked += 1
        }
        XCTAssertGreaterThan(checked, 10)
    }
}

/// Xray output goes through a Pipe → XrayDiagnosticLog; a child that echoes its whole config (as Xray
/// does on some parse errors) — including a password with quotes, backslashes and %-escapes, which
/// JSON-escapes into a different spelling — must leave zero bytes of it in xray.log.
final class XrayLogRedactionTests: XCTestCase {
    var dir: URL!
    let uuid = "7c1e4a2b-5d3f-4b8a-9e6c-2f1a0b9d8e47"
    /// Decoded trojan password: `Tr"0j\an/Pa%ss-HALF` (percent-encoded in the URI below).
    let trojanPass = #"Tr"0j\an/Pa%ss-HALF"#
    let pbk = "Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBrjqnAw"

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: FolderPolicy.realPath(NSTemporaryDirectory())!).appendingPathComponent("cch-xray-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testEchoedConfigNeverReachesDisk() throws {
        let fake = dir.appendingPathComponent("xray")
        let encoded = trojanPass.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        try """
        #!/bin/sh
        echo "Xray 26.11.9 started"
        printf '[Error] infra/conf: failed to parse config: '
        cat >&2
        echo "[Error] proxy/trojan: bad password \(encoded) for \(uuid)" >&2
        exit 23
        """.write(to: fake, atomically: true, encoding: .utf8)
        chmod(fake.path, 0o755)
        let environment = ProcessInfo.processInfo.environment
        defer {
            for key in ["CCH_XRAY", "CCH_NETHELPER"] {
                if let original = environment[key] { setenv(key, original, 1) } else { unsetenv(key) }
            }
        }
        let helper = environment["CCH_NETHELPER"].flatMap { $0.isEmpty ? nil : $0 }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../rust/target/release/cch-nethelper").standardizedFileURL.path
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper), "build rust/ first")
        setenv("CCH_XRAY", fake.path, 1)
        setenv("CCH_NETHELPER", helper, 1)

        let log = dir.appendingPathComponent("xray.log")
        let sup = XraySupervisor(logURL: log)
        let secret = ProxySecret(exit: "trojan://\(encoded)@192.0.2.30:443?sni=example.com",
                                 front: "vless://\(uuid)@192.0.2.20:443?security=reality&sni=example.com&pbk=\(pbk)&sid=a1b2&fp=chrome&type=tcp")
        XCTAssertThrowsError(try sup.start(secret: secret))

        // The termination handler writes the exit line last.
        var text = ""
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            if text.contains("已退出") { break }
            usleep(50_000)
        }
        XCTAssertTrue(text.contains("xray: 已退出 (status 23)"), "xray ran and exited: \(text)")
        XCTAssertTrue(text.contains("xray: 配置被拒绝"), text)
        let json = String(decoding: try JSONEncoder().encode(trojanPass), as: UTF8.self).dropFirst().dropLast()
        for s in [trojanPass, String(json), encoded, "HALF", "0j", uuid, pbk, "a1b2", "192.0.2", "outbounds", "{"] {
            XCTAssertFalse(text.contains(s), "leaked \(s): \(text)")
        }
        for line in text.split(separator: "\n") {
            let label = line.split(separator: " ", maxSplits: 2).last.map(String.init)?.replacingOccurrences(of: " (status 23)", with: "") ?? ""
            XCTAssertTrue(XrayDiagnostics.allLabels.contains(label), String(line))
        }
        var st = stat(); lstat(log.path, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }
}

/// VirtioFS share construction: every folder is pinned (open fd) and checked against the data root.
final class VMShareTests: XCTestCase {
    var base: URL!
    override func setUpWithError() throws {
        base = URL(fileURLWithPath: FolderPolicy.realPath(NSTemporaryDirectory())!).appendingPathComponent("cch-share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("proj"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("data/secrets"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }

    func testShareUsesPinnedKernelPathsAndRejectsDataRoot() throws {
        let data = base.appendingPathComponent("data").path
        let ok = FolderPolicy.makeFolder(try FolderPolicy.inspect(base.appendingPathComponent("proj").path), existing: [])
        let secrets = FolderPolicy.makeFolder(try FolderPolicy.inspect(data + "/secrets"), existing: [ok], sensitiveAck: true)
        let s = VMFactory.share(for: [ok, secrets], dataRoot: data)
        XCTAssertEqual(Array(s.share.directories.keys), [ok.shareName])
        XCTAssertEqual(s.share.directories[ok.shareName]?.url.path, ok.hostPath)
        XCTAssertEqual(s.pins.map(\.path), [ok.hostPath])
        XCTAssertTrue(s.pins.allSatisfy { fcntl($0.fd, F_GETFD) != -1 })
        XCTAssertEqual(s.rejected.map(\.folder.id), [secrets.id])
        XCTAssertTrue(s.rejected[0].reason.contains("数据目录"))
    }

    func testSwappedFolderIsLeftOut() throws {
        let path = base.appendingPathComponent("proj").path
        let f = FolderPolicy.makeFolder(try FolderPolicy.inspect(path), existing: [])
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: base.appendingPathComponent("data").path)
        let s = VMFactory.share(for: [f], dataRoot: "/nonexistent-data")
        XCTAssertTrue(s.share.directories.isEmpty)
        XCTAssertTrue(s.pins.isEmpty)
        XCTAssertEqual(s.rejected.count, 1)
    }

    func testDataVolumeNeverGetsAVirtioFSDirectory() throws {
        let snapshot = try FolderPolicy.inspect("/System/Volumes/Data")
        let approved = FolderPolicy.makeFolder(snapshot, existing: [], sensitiveAck: true)
        let share = VMFactory.share(for: [approved], dataRoot: base.path)
        XCTAssertTrue(share.share.directories.isEmpty)
        XCTAssertTrue(share.pins.isEmpty)
        XCTAssertEqual(share.rejected.map(\.folder.id), [approved.id])
        XCTAssertTrue(share.rejected.first?.reason.contains("系统根目录") == true)
    }

    @MainActor
    func testTerminalRefreshPreservesOtherSharesAndRefusesAnotherSwap() throws {
        let paths = CCHPaths(root: base.appendingPathComponent("runtime"))
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let fm = FileManager.default
        // SamePathPolicy accepts only project directories under Users or Volumes.
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent("cch-test-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let project = root.appendingPathComponent("project")
        let other = root.appendingPathComponent("other")
        for dir in [project, other] { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        let sibling = FolderPolicy.makeFolder(try FolderPolicy.inspect(other.path), existing: [],
                                              readOnly: true, sensitiveAck: true, alias: "stable")
        let original = try FolderPolicy.inspect(project.path)
        try fm.moveItem(at: project, to: root.appendingPathComponent("old"))
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        let snap = try FolderPolicy.inspect(project.path)
        for samePath in [false, true] {
            for readOnly in [false, true] {
                var stale = FolderPolicy.makeFolder(original, existing: [sibling], readOnly: readOnly, alias: "beta")
                if !readOnly { stale.guestMount = FolderPolicy.guestShareRoot + "/legacy alias" }
                let id = try XCTUnwrap(AccountID("test-\(samePath)-\(readOnly)"))
                let config = AccountConfig(id: id, displayName: id.rawValue, macAddress: "02:11:22:33:44:55",
                                           cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                           sharedFolders: [sibling, stale],
                                           samePath: samePath, machineIdB64: "AAAA")
                let rt = AccountRuntime(config: try store.save(config), store: store)
                rt.folderIssues[stale.id] = "changed"
                let approval = AttachShare.allow(snap.identity, readOnly: readOnly)
                let intent = AttachCwd.strict(.host(project.path), share: approval, tty: true,
                                              folders: [sibling, stale], dataRoot: paths.root.path)
                guard case .share(let approved) = intent else { return XCTFail("Expected strict approval") }
                let moved = root.appendingPathComponent("moved")
                try fm.moveItem(at: project, to: moved)
                try fm.createDirectory(at: project, withIntermediateDirectories: false)
                let before = try Data(contentsOf: paths.configFile(id))
                XCTAssertThrowsError(try rt.shareFromTerminal(approved, approval: approval))
                XCTAssertEqual(try Data(contentsOf: paths.configFile(id)), before)
                try fm.removeItem(at: project)
                try fm.moveItem(at: moved, to: project)

                let updated = try rt.shareFromTerminal(approved, approval: approval)
                var expected = stale
                expected.hostDev = snap.identity.dev
                expected.hostIno = snap.identity.ino
                expected.hostVolume = snap.volume
                XCTAssertEqual(updated, expected)
                XCTAssertNil(rt.folderIssues[stale.id])
                XCTAssertEqual(try store.load(id).sharedFolders, [sibling, expected])
                XCTAssertEqual(rt.config.sharedFolders, [sibling, expected])
            }
        }
    }

    func testStaleReadOnlyBoundaryUsesTheContainingVolumesCaseRules() {
        let root = "/Volumes/test/beta"
        for value in [-1, 0, 1] {
            for path in ["/Volumes/test/Beta", "/Volumes/test/BETA/sub"] {
                let conflicts = FolderPolicy.conflictsWithReadOnlyRoot(root, candidate: path) { parent in
                    XCTAssertEqual(parent, "/Volumes/test/")
                    return value
                }
                XCTAssertEqual(conflicts, value != 1)
            }
        }
        for path in [root, root + "-other", "/Volumes/test/Betamax/sub"] {
            XCTAssertFalse(FolderPolicy.conflictsWithReadOnlyRoot(root, candidate: path))
        }
        XCTAssertTrue(FolderPolicy.conflictsWithReadOnlyRoot(root, candidate: "/Volumes/test"))
        XCTAssertTrue(FolderPolicy.conflictsWithReadOnlyRoot(root, candidate: root + "/child") { _ in 1 })
    }

    func testReadOnlyOverlapUsesCanonicalEquivalenceWithoutFoldingDistinctCase() {
        let root = "/Volumes/test/caf\u{e9}"
        let alias = "/Volumes/test/cafe\u{301}"
        for value in [-1, 0, 1] {
            for (stored, candidate) in [(root, alias), (alias, root), (root, alias + "/sub"), (alias + "/sub", root)] {
                XCTAssertTrue(FolderPolicy.conflictsWithReadOnlyRoot(stored, candidate: candidate) { _ in value })
            }
            XCTAssertEqual(FolderPolicy.conflictsWithReadOnlyRoot(root + "/sub", candidate: "/Volumes/test/CAFE\u{301}") {
                _ in value
            }, value != 1)
        }
        XCTAssertFalse(FolderPolicy.conflictsWithReadOnlyRoot(root, candidate: "/Volumes/test/cafe"))
        XCTAssertFalse(FolderPolicy.conflictsWithReadOnlyRoot(root, candidate: alias + "-other"))
    }

    @MainActor
    func testStaleReadOnlyRootBlocksNewTerminalShares() throws {
        let store = AccountStore(paths: CCHPaths(root: base.appendingPathComponent("runtime")))
        try store.prepareDirectories()
        let fm = FileManager.default
        let project = base.appendingPathComponent("proj")
        let original = try FolderPolicy.inspect(project.path)
        let stale = FolderPolicy.makeFolder(original, existing: [], readOnly: true, alias: "beta")
        let cfg = AccountConfig(id: try XCTUnwrap(AccountID("stale")), displayName: "Stale",
                                macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                                network: .offline, proxy: nil, sharedFolders: [stale], machineIdB64: "AAAA")
        let rt = AccountRuntime(config: try store.save(cfg), store: store)
        try fm.moveItem(at: project, to: base.appendingPathComponent("moved"))
        let before = try Data(contentsOf: store.paths.configFile(cfg.id))
        for name in ["proj", "Proj"] {
            let replacement = base.appendingPathComponent(name)
            let child = replacement.appendingPathComponent("nested/sub")
            try fm.createDirectory(at: child, withIntermediateDirectories: true)
            let rootSnap = try FolderPolicy.inspect(replacement.path)
            let childSnap = try FolderPolicy.inspect(child.path)
            let sameSpelling = name == "proj"
            let distinct = !sameSpelling && pathconf(base.path, _PC_CASE_SENSITIVE) == 1
            if sameSpelling {
                XCTAssertEqual(try rt.terminalFolder(for: rootSnap), stale)
            } else if distinct {
                XCTAssertNil(try rt.terminalFolder(for: rootSnap))
            } else {
                XCTAssertThrowsError(try rt.terminalFolder(for: rootSnap))
            }
            if distinct {
                XCTAssertNil(try rt.terminalFolder(for: childSnap))
            } else {
                XCTAssertThrowsError(try rt.terminalFolder(for: childSnap))
                XCTAssertThrowsError(try rt.shareFromTerminal(childSnap, approval: .allow(childSnap.identity)))
            }
            XCTAssertEqual(rt.config.sharedFolders, [stale])
            XCTAssertEqual(try Data(contentsOf: store.paths.configFile(cfg.id)), before)
            try fm.removeItem(at: replacement)
        }
    }

    @MainActor
    func testStaleReadOnlyChildDoesNotBlockReauthorizingAnExistingParent() throws {
        let store = AccountStore(paths: CCHPaths(root: base.appendingPathComponent("runtime")))
        try store.prepareDirectories()
        let snap = try FolderPolicy.inspect(base.appendingPathComponent("proj").path)
        var child = FolderPolicy.makeFolder(snap, existing: [], readOnly: true, alias: "vendor")
        child.hostPath += "/vendor"
        for readOnly in [true, false] {
            let id = try XCTUnwrap(AccountID(readOnly ? "nestedro" : "nestedrw"))
            var parent = FolderPolicy.makeFolder(snap, existing: [child], readOnly: readOnly)
            parent.hostIno = 0
            let cfg = AccountConfig(id: id, displayName: "Nested", macAddress: "02:11:22:33:44:55",
                                    cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                    sharedFolders: [parent, child], machineIdB64: "AAAA")
            let rt = AccountRuntime(config: try store.save(cfg), store: store)
            XCTAssertEqual(try rt.terminalFolder(for: snap), parent)
            let renewed = try rt.shareFromTerminal(snap, approval: .allow(snap.identity, readOnly: readOnly))
            XCTAssertEqual(renewed.readOnly, readOnly)
            XCTAssertEqual(renewed.id, parent.id)
            XCTAssertEqual(try store.load(id).sharedFolders, [renewed, child])
            rt.config.sharedFolders = [child]
            XCTAssertThrowsError(try rt.terminalFolder(for: snap)) { error in
                XCTAssertTrue(String(describing: error).contains("移除授权"))
            }
        }
    }

    @MainActor
    func testTerminalKeepsValidCoverageAndWritableParentBehavior() throws {
        let paths = CCHPaths(root: base.appendingPathComponent("runtime"))
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let project = base.appendingPathComponent("proj")
        let child = project.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let snap = try FolderPolicy.inspect(child.path)
        var stale = FolderPolicy.makeFolder(try FolderPolicy.inspect(project.path), existing: [], readOnly: true)
        stale.hostIno = 0
        let live = FolderPolicy.makeFolder(snap, existing: [stale])
        let cfg = AccountConfig(id: try XCTUnwrap(AccountID("covered")), displayName: "Covered",
                                macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                                network: .offline, proxy: nil, sharedFolders: [stale, live], machineIdB64: "AAAA")
        try store.save(cfg)
        let model = try AppModel(paths: paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let server = ControlServer(path: paths.controlSocket, model: model)
        rt.folderIssues[stale.id] = "changed"
        let resolved = try server.resolveCwd(child.path, share: .ask, rt: rt, model: model).get()
        XCTAssertEqual(resolved.0, live.guestMount)
        guard case .mounted(let name, _, _, _) = AttachCwd.strict(.host(child.path), share: .ask, tty: true,
                                                                 folders: [stale, live], dataRoot: paths.root.path)
        else { return XCTFail("A valid child share must still be usable") }
        XCTAssertEqual(name, live.shareName)
        XCTAssertEqual(rt.config.sharedFolders, [stale, live])

        stale.readOnly = false
        rt.config.sharedFolders = [stale]
        let added = try rt.shareFromTerminal(snap, approval: .allow(snap.identity))
        XCTAssertFalse(added.readOnly)
        XCTAssertEqual(try store.load(cfg.id).sharedFolders, [stale, added])
    }

    @MainActor
    func testTerminalRecordMatchingUsesStoredBytes() throws {
        let store = AccountStore(paths: CCHPaths(root: base.appendingPathComponent("runtime")))
        try store.prepareDirectories()
        let snap = try FolderPolicy.inspect(base.appendingPathComponent("proj").path)
        let cfg = AccountConfig(id: try XCTUnwrap(AccountID("spelling")), displayName: "Spelling",
                                macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                                network: .offline, proxy: nil, machineIdB64: "AAAA")
        let rt = AccountRuntime(config: cfg, store: store)
        // Construct raw strings directly. URL.path can decompose the stored spelling on macOS.
        for (stored, asked) in [("Project", "project"), ("caf\u{e9}", "cafe\u{301}")] {
            var variant = FolderPolicy.makeFolder(snap, existing: [], readOnly: true)
            variant.hostPath = base.path + "/" + stored
            rt.config.sharedFolders = [variant]
            let probe = FolderSnapshot(realPath: base.path + "/" + asked, identity: snap.identity)
            XCTAssertFalse(variant.hostPath.utf8.elementsEqual(probe.realPath.utf8))
            if stored != "Project" || pathconf(base.path, _PC_CASE_SENSITIVE) != 1 {
                XCTAssertThrowsError(try rt.terminalFolder(for: probe))
            } else {
                XCTAssertNil(try rt.terminalFolder(for: probe))
            }
        }
    }

    @MainActor
    func testTerminalReauthorizesStaleReadOnlyShare() throws {
        let dataRoot = base.appendingPathComponent("cchouse-data", isDirectory: true)
        let paths = CCHPaths(root: dataRoot)
        let store = AccountStore(paths: paths, secrets: FileSecretStore(root: dataRoot))
        try store.prepareDirectories()
        let project = base.appendingPathComponent("proj", isDirectory: true)
        let originalSnap = try FolderPolicy.inspect(project.path)
        let stale = FolderPolicy.makeFolder(originalSnap, existing: [], readOnly: true, alias: "proj")

        // Replace directory on disk so the existing share entry's identity becomes stale.
        try FileManager.default.moveItem(at: project, to: base.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let freshSnap = try FolderPolicy.inspect(project.path)
        XCTAssertNotEqual(freshSnap.identity, originalSnap.identity)

        let id = try XCTUnwrap(AccountID("stale-share-test"))
        let config = AccountConfig(
            id: id, displayName: "StaleShare", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
            network: .offline, proxy: nil, lastProbe: nil, sharedFolders: [stale], clipboardSync: true,
            createdAt: Date(timeIntervalSince1970: 0), machineIdB64: "AAAA"
        )
        try store.save(config)

        let model = try AppModel(paths: paths)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.runtimes.first(where: { $0.id == id }))
        let server = ControlServer(path: paths.controlSocket, model: model)

        // CLI first asks: stale entry is rejected by verify, so user is prompted to share.
        guard case .failure(let prompt) = server.resolveCwd(project.path, share: .ask, rt: rt, model: model) else {
            return XCTFail("stale share must not match without re-confirmation")
        }

        XCTAssertEqual(ControlResponse.parse(prompt.data)?.shareReadOnly, true)
        XCTAssertNil(try server.resolveCwd(project.path, share: .skip, rt: rt, model: model).get().0)
        XCTAssertEqual(try store.load(id).sharedFolders, [stale])
        XCTAssertTrue(VMFactory.share(for: rt.config.sharedFolders, dataRoot: paths.root.path).share.directories.isEmpty)
        // Old CLI confirms with just the identity token.
        let resolved = try server.resolveCwd(project.path, share: .allow(freshSnap.identity), rt: rt, model: model).get()
        let vmShare = VMFactory.share(for: rt.config.sharedFolders, dataRoot: paths.root.path)
        XCTAssertEqual(Array(vmShare.share.directories.keys), ["proj"])
        XCTAssertTrue(vmShare.rejected.isEmpty)
        XCTAssertEqual(rt.config.sharedFolders.map(\.id), [stale.id])
        XCTAssertEqual(vmShare.share.directories["proj"]?.isReadOnly, true)
        XCTAssertEqual(resolved.0, "/home/claude/share/proj")
        XCTAssertNil(resolved.1)
    }
}

/// Release builds only trust helpers sealed in the .app bundle (m1-retake-plan.md §2.2 item 4).
final class HelperLookupTests: XCTestCase {
    func testDevelopmentFallbacksAreDebugOnly() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/XraySupervisor.swift").standardizedFileURL
        let text = try String(contentsOf: src, encoding: .utf8)
        let body = try XCTUnwrap(text.range(of: "static func candidates").map { String(text[$0.lowerBound...]) })
        let fn = String(body[..<body.range(of: "static func find")!.lowerBound])
        // Outside `#if DEBUG … #endif`, only the bundle's Resources/bin is consulted.
        var releaseOnly = ""
        var inDebug = false
        for line in fn.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "#if DEBUG" { inDebug = true; continue }
            if t == "#endif" { inDebug = false; continue }
            if !inDebug { releaseOnly += t + "\n" }
        }
        XCTAssertTrue(releaseOnly.contains("resourceURL"))
        for needle in ["environment[env]", "/opt/homebrew", "/usr/local", "executableURL"] {
            XCTAssertFalse(releaseOnly.contains(needle), "release path consults \(needle)")
        }
        XCTAssertFalse(text.contains("XrayConfig.build"), "no Swift fallback config builder")
    }

    func testDebugStillHonorsOverrides() {
        let c = Helpers.candidates("xray", env: "CCH_XRAY", environment: ["CCH_XRAY": "/tmp/x"])
        #if DEBUG
        XCTAssertEqual(c.first, "/tmp/x")
        XCTAssertTrue(c.contains("/opt/homebrew/bin/xray"))
        #else
        XCTAssertFalse(c.contains("/tmp/x"))
        #endif
    }

    func testAccountStoreRefusesLegacyRoot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-legacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("cc01"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("cc01/instance.env"))
        let store = AccountStore(paths: CCHPaths(root: root))
        XCTAssertThrowsError(try store.prepareDirectories())
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("accounts").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("run").path))
    }
}

/// P1-4: the data-root guard is never swallowed after launch.
final class DataRootGuardTests: XCTestCase {
    /// A refusal that turns up after startup is reported on *every* write and nothing is written.
    func testEveryWriteRechecksTheRootAndReportsEachRefusal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-reguard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        var refusals: [DataLayout.Refusal] = []
        store.onLayoutRefusal = { refusals.append($0) }
        try store.prepareDirectories()
        let id = AccountID("cc01")!
        let config = AccountConfig(id: id, displayName: "x", macAddress: "02:00:00:00:00:01", cpus: 2, memoryMiB: 2048,
                                   proxy: .init(mode: "single", proto: "socks5", endpointLabel: "e", keychainRef: "k"),
                                   lastProbe: nil, sharedFolders: [], clipboardSync: true, createdAt: Date(), machineIdB64: "")
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: true)
        try store.save(config)
        XCTAssertTrue(refusals.isEmpty)

        // cchouse-cli traces appear in the root after launch.
        try Data().write(to: root.appendingPathComponent("front.env"))
        let before = try Data(contentsOf: store.paths.configFile(id))
        XCTAssertThrowsError(try store.save(config))
        XCTAssertThrowsError(try store.save(config)) // second refusal is not swallowed either
        store.saveState(GlobalState())
        XCTAssertThrowsError(try store.reset(id))
        XCTAssertThrowsError(try store.delete(id))
        XCTAssertThrowsError(try store.create(id: AccountID("cc02")!, displayName: "y",
                                              node: try NodeURI.parse("socks5://u:p@192.0.2.1:1080").get(),
                                              secret: ProxySecret(exit: "socks5://u:p@192.0.2.1:1080"), probe: nil))
        XCTAssertEqual(refusals.count, 6)
        XCTAssertTrue(refusals.allSatisfy { if case .legacyCLI = $0 { return true } else { return false } })
        XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.stateFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.accountDir(id).path))
        XCTAssertTrue(store.loadAll().isEmpty) // old data is not read either
    }

    /// A removed marker (root replaced under us) is refused, not silently re-adopted.
    func testMissingMarkerRefusesWrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-reguard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        try store.prepareDirectories()
        try FileManager.default.removeItem(at: DataLayout.marker(in: root))
        var n = 0
        store.onLayoutRefusal = { _ in n += 1 }
        store.saveState(GlobalState())
        store.saveState(GlobalState())
        XCTAssertEqual(n, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.stateFile.path))
    }

    /// AppModel must not swallow the guard (`try?`) and must surface each later refusal.
    func testAppModelDoesNotSwallowGuard() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/CCHouseKit").standardizedFileURL
        let model = try String(contentsOf: dir.appendingPathComponent("AppModel.swift"), encoding: .utf8)
        XCTAssertFalse(model.contains("try? store.prepareDirectories"))
        XCTAssertTrue(model.contains("init(paths: CCHPaths = .resolve()) throws"))
        XCTAssertTrue(model.contains("store.onLayoutRefusal = { [weak self] r in"))
        XCTAssertTrue(model.contains("DispatchQueue.main.async { self?.layoutRefused(r) }"))
        let delegate = try String(contentsOf: dir.appendingPathComponent("AppDelegate.swift"), encoding: .utf8)
        XCTAssertTrue(delegate.contains("model = try AppModel(paths: paths)"))
        XCTAssertEqual(delegate.components(separatedBy: "handleDataRootRefusal(paths, error, allowArchive: true)").count - 1, 1)
        XCTAssertEqual(delegate.components(separatedBy: "refuseDataRoot(paths, error)").count - 1, 1)
    }
}
