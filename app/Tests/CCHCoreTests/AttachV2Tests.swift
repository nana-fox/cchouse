import CCHCore
import CryptoKit
import XCTest

final class AttachV2Tests: XCTestCase {
    func testPipeOpenAndRequestRoundTrip() throws {
        let session = AttachV2(cols: 0, rows: 0, tty: false, stdin: .null, cwd: .guestHome,
                               exec: ["claude", "--version"], env: ["LANG": "C"])
        let request = ControlRequest.attachV2(AccountID("test")!, session)
        XCTAssertEqual(try ControlRequest.parse(request.line()).get(), request)
        let open = PTYFrame.Open2(cols: 0, rows: 0, cmd: session.exec, tty: false, stdin: .null,
                                  cwd: .guestHome, requiredCaps: ["open2"], env: session.env)
        let frame = try open.frame()
        XCTAssertEqual(frame.kind, .open2)
        XCTAssertEqual(try frame.decode(PTYFrame.Open2.self), open)
    }

    func testFilterAcrossEveryBoundary() {
        let esc = "\u{1b}"
        let input = "a\(esc)]52;c;secret\u{7}\(esc)]5522;s\(esc)\\\(esc)[?2004;5522h\(esc)]1337;x\u{7}"
                  + "\(esc)Ptmux;\(esc)\(esc)]52;c;x\(esc)\(esc)\\\(esc)\\"
                  + "\(esc)P\(esc)]52;c;x\u{7}\(esc)\\\(esc)[>5u\(esc)]0;title\u{7}z"
        let expected = Data("a\(esc)[?2004h\(esc)[>5u\(esc)]0;title\u{7}z".utf8)
        let bytes = Data(input.utf8)
        for split in 0...bytes.count {
            var filter = TerminalEscapeFilter()
            XCTAssertEqual(filter.feed(bytes.prefix(split)) + filter.feed(bytes.dropFirst(split)), expected)
            XCTAssertTrue(String(decoding: filter.resetSequence(), as: UTF8.self).contains("\(esc)[?2004l"))
        }
    }

    func testControlProtocolRejectsMalformedRequestsWithoutEchoingEnvironment() throws {
        let session = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestPath("/work"), exec: [])
        let valid = ControlRequest.attachV2(AccountID("test")!, session).line()
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        let marker = "test-marker-private"
        let invalid: [[String: Any]] = [
            ["env": ["ANTHROPIC_API_KEY": marker]], ["env": ["LANG=": marker]],
            ["env": ["LANG\0": marker]], ["env": ["LANG": marker + "\0"]],
            ["env": ["MAX_THIN\u{212A}ING_TOKENS": marker]],
            ["env": ["LANG": marker + String(repeating: "世", count: 1500)]],
            ["env": Dictionary(uniqueKeysWithValues: (1...17).map { ("EXTRA_\($0)", marker) })],
            ["env": ["LANG": 15]], ["env": NSNull()], ["cols": true], ["rows": 0], ["tty": 1],
            ["stdin": "null"], ["cwd": ["kind": "guest_home", "path": "/x"]], ["extra": marker],
        ]
        for update in invalid {
            let line = try JSONSerialization.data(withJSONObject: fields.merging(update) { _, rhs in rhs })
            guard case .failure(let error) = ControlRequest.parse(line) else { XCTFail("Accepted invalid fields"); continue }
            XCTAssertFalse(error.description.contains(marker))
        }
        let allowed = Dictionary(uniqueKeysWithValues: AttachEnvironment.names.map { ($0, "=") })
        XCTAssertEqual(allowed.count, 9)
        XCTAssertTrue(AttachEnvironment.isValid(allowed))
        XCTAssertTrue(AttachEnvironment.isValid(["LANG": String(repeating: "a", count: 4092)]))
        XCTAssertFalse(AttachEnvironment.isValid(["LANG": String(repeating: "a", count: 4093)]))
    }

    func testOpen2StrictNestedFieldsAndTerminalPayloads() throws {
        let boot = "0123456789abcdef0123456789abcdef"
        let cwd = PTYFrame.Open2.Cwd.hostPath(shareName: "project", relativeComponents: ["sub"], guestdBootID: boot,
                                              generation: UInt64.max)
        let open = PTYFrame.Open2(cols: 80, rows: 24, cmd: [], tty: true, stdin: nil, cwd: cwd, requiredCaps: ["open2"])
        let frame = try open.frame()
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
        XCTAssertNil(fields["stdin"])
        XCTAssertEqual(try frame.decode(PTYFrame.Open2.self), open)
        let badTop = try JSONSerialization.data(withJSONObject: fields.merging(["extra": true]) { _, rhs in rhs })
        XCTAssertThrowsError(try PTYFrame(.open2, badTop).decode(PTYFrame.Open2.self))
        let badCwd = try JSONSerialization.data(withJSONObject: fields.merging(["cwd": ["kind": "guest_path", "path": "/home",
                                                                                       "extra": true]]) { _, rhs in rhs })
        XCTAssertThrowsError(try PTYFrame(.open2, badCwd).decode(PTYFrame.Open2.self))
        let opened = PTYFrame.Opened(caps: ["open2", "require_cgroup_reap"], cgroupReap: false, guestdBootID: boot)
        let encoder = JSONEncoder()
        XCTAssertEqual(try PTYFrame(.opened, encoder.encode(opened)).decode(PTYFrame.Opened.self), opened)
        XCTAssertFalse(opened.supports(["open2", "require_cgroup_reap"]))
        XCTAssertEqual(try PTYFrame.Signal.interrupt.frame().decode(PTYFrame.SignalPayload.self).sig, .interrupt)
        XCTAssertEqual(try PTYFrame(.window, encoder.encode(PTYFrame.Window(bytes: 262_144))).decode(PTYFrame.Window.self).bytes,
                       262_144)
        let error = PTYFrame.ErrorPayload(code: "output_incomplete", message: "incomplete", exitCode: 0)
        XCTAssertEqual(try PTYFrame(.error, encoder.encode(error)).decode(PTYFrame.ErrorPayload.self), error)
        XCTAssertNil(PTYFrame(.exit, Data("{\"code\":false}".utf8)).exitCode)
    }

    func testShareFenceWireAndPingCapabilityTypes() throws {
        let begin = GuestProtocol.Request.shareFenceBegin(guestdBootID: "boot", txID: "tx", generation: UInt64.max)
        let commit = GuestProtocol.Request.shareFenceCommit(guestdBootID: "boot", txID: "tx", generation: UInt64.max,
                     expectedShares: [.init(shareName: "repo", requireNewInode: true,
                                            expectedBirthSeconds: 100, expectedBirthNanoseconds: 37)])
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: begin.line(id: "1")) as? [String: Any])
        let second = try XCTUnwrap(JSONSerialization.jsonObject(with: commit.line(id: "2")) as? [String: Any])
        XCTAssertEqual(first["op"] as? String, "share_fence_begin")
        XCTAssertEqual(second["op"] as? String, "share_fence_commit")
        XCTAssertEqual((first["generation"] as? NSNumber)?.uint64Value, UInt64.max)
        let shares = try XCTUnwrap(second["expected_shares"] as? [[String: Any]])
        XCTAssertEqual(shares.first?["share_name"] as? String, "repo")
        XCTAssertEqual(shares.first?["expected_btime_sec"] as? Int, 100)
        XCTAssertEqual(shares.first?["expected_btime_nsec"] as? Int, 37)
        XCTAssertEqual(shares.first?["require_new_inode"] as? Bool, true)
        XCTAssertNil(shares.first?["host_ino"])
        XCTAssertNil(begin.validate())
        XCTAssertNil(commit.validate())
        XCTAssertNotNil(GuestProtocol.Request.shareFenceBegin(guestdBootID: "boot", txID: "invalid\n", generation: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.shareFenceCommit(guestdBootID: "boot", txID: "tx", generation: 1,
                         expectedShares: [.init(shareName: AttachCwd.reservedShare, requireNewInode: false)]).validate())
        let reply = Data(#"{"id":"1","ok":true,"guestd_boot_id":"boot","generation":18446744073709551615,"capabilities":["open2","share_fence"],"cgroup_reap":false}"#.utf8)
        guard case .response(_, true, let body)? = GuestProtocol.decode(line: reply) else { return XCTFail("Invalid ping") }
        XCTAssertEqual(body["generation"]?.uint64, UInt64.max)
        XCTAssertEqual(body["guestd_boot_id"]?.string, "boot")
        XCTAssertEqual(body["capabilities"]?.strings, ["open2", "share_fence"])
        XCTAssertEqual(body["cgroup_reap"]?.bool, false)
    }

    func testStrictHostCwdNeverFallsBackForProtectedDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-strict-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let secret = home.appendingPathComponent(".ssh")
        let data = root.appendingPathComponent("data")
        let reserved = home.appendingPathComponent(AttachCwd.reservedShare)
        let project = home.appendingPathComponent("repo")
        let sub = project.appendingPathComponent("lib")
        for url in [secret, data, reserved, sub] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let approved = try FolderPolicy.inspect(project.path)
        let folder = FolderPolicy.makeFolder(approved, existing: [])
        func resolve(_ path: URL, share: AttachShare = .ask, folders: [AccountConfig.SharedFolder] = []) -> AttachCwd.StrictOutcome {
            AttachCwd.strict(.host(path.path), share: share, tty: false, folders: folders, home: home.path, dataRoot: data.path)
        }
        for path in [secret, home, data, reserved, URL(fileURLWithPath: "/"), home.appendingPathComponent("missing")] {
            XCTAssertEqual(resolve(path), .unavailable)
        }
        XCTAssertEqual(resolve(project), .ask(approved))
        XCTAssertEqual(resolve(sub, folders: [folder]),
                       .mounted(name: "repo", components: ["lib"], displayPath: folder.guestMount + "/lib", root: approved))
        XCTAssertEqual(AttachCwd.strict(.guestPath("/mnt/share/" + AttachCwd.reservedShare), share: .ask, tty: true,
                                      folders: [], home: home.path, dataRoot: data.path), .unavailable)
        XCTAssertEqual(AttachCwd.resolve("/mnt/share/" + AttachCwd.reservedShare, share: .ask, folders: [],
                                        shareRoot: FolderPolicy.guestRoot), .unavailable)
    }

    func testStrictHostCwdRejectsSymlinksBelowAVerifiedShare() throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("cch-strict-\(UUID())")
        defer { try? files.removeItem(at: root) }
        let project = root.appendingPathComponent("main-repo")
        let sub = project.appendingPathComponent("sub")
        let outside = root.appendingPathComponent("unshared-project")
        let home = root.appendingPathComponent("home")
        let data = root.appendingPathComponent("data")
        for directory in [sub, outside, home, data] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let approved = try FolderPolicy.inspect(project.path)
        let folder = FolderPolicy.makeFolder(approved, existing: [])
        let outsideSnapshot = try FolderPolicy.inspect(outside.path)
        for (link, target) in [("escape", "/etc"), ("outside", outside.path), ("alias", sub.path),
                               ("dangling", project.path + "/missing")] {
            try files.createSymbolicLink(atPath: project.path + "/" + link, withDestinationPath: target)
        }
        XCTAssertTrue(files.createFile(atPath: project.path + "/file", contents: Data()))

        func resolve(_ path: String, tty: Bool, share: AttachShare = .ask) -> AttachCwd.StrictOutcome {
            AttachCwd.strict(.host(path), share: share, tty: tty, folders: [folder],
                             home: home.path, dataRoot: data.path)
        }
        for tty in [false, true] {
            for tail in ["escape", "outside", "alias", "dangling", "missing", "file", "sub/.."] {
                XCTAssertEqual(resolve(project.path + "/" + tail, tty: tty), .unavailable, tail)
            }
            XCTAssertEqual(resolve(project.path + "/outside", tty: tty, share: .allow(outsideSnapshot.identity)),
                           .unavailable)
            XCTAssertNotEqual(project.path, approved.realPath)
            XCTAssertEqual(resolve(sub.path, tty: tty),
                           .mounted(name: "main-repo", components: ["sub"], displayPath: folder.guestMount + "/sub",
                                    root: approved))
            XCTAssertEqual(resolve(outside.path, tty: tty), .ask(outsideSnapshot))
        }
    }

    func testResetTracksOnlyModesDeliveredAndStillActive() {
        let esc = "\u{1b}"
        var filter = TerminalEscapeFilter()
        let base = "\(esc)[0m\(esc)[?25h"
        XCTAssertEqual(String(decoding: filter.resetSequence(), as: UTF8.self), base)
        let on = "\(esc)[?1049;1000;1004;1006;2004;2026h\(esc)[>5u\(esc)[>5u\(esc)[>4;2m"
        XCTAssertEqual(filter.feed(Data(on.utf8)), Data(on.utf8))
        _ = filter.feed(Data("\(esc)[?1000;1004l\(esc)[<u".utf8))
        let reset = "\(esc)[?2026l\(esc)[?1049l\(esc)[?1006l\(esc)[?2004l\(esc)[<1u\(esc)[>4;0m" + base
        XCTAssertEqual(String(decoding: filter.resetSequence(), as: UTF8.self), reset)
        _ = filter.feed(Data("\(esc)[?1049;1006;2004;2026l\(esc)[<15u\(esc)[>4m".utf8))
        XCTAssertEqual(String(decoding: filter.resetSequence(), as: UTF8.self), base)
    }

    func testFilterRejectsOversizedStringsAndPreservesOrdinaryTerminalTraffic() {
        let esc = "\u{1b}"
        let good = "雪\(esc)[31m\(esc)[?u\(esc)]2;window\(esc)\\\(esc)]8;;https://example.test\(esc)\\link\(esc)]8;;\(esc)\\"
        let bad = "\(esc)\n]052;c;x\u{7}\(esc)[?02004;5522:0h\(esc)]52;" + String(repeating: "x", count: 70 * 1024) + "\u{7}"
        var filter = TerminalEscapeFilter()
        XCTAssertEqual(filter.feed(Data((bad + good).utf8)), Data(("\(esc)[?02004h" + good).utf8))
    }

    func testCurrentCacheRejectsTamperMissingReceiptAndSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-cache-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let version = "2.1.334"
        let dir = paths.claudeVersionsDir.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data((version + "\n").utf8).write(to: paths.claudeCurrentFile)
        let binary = dir.appendingPathComponent("claude")
        let manifest = dir.appendingPathComponent("manifest.json")
        let payload = Data([1, 2, 3])
        let checksum = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        try JSONEncoder().encode(ClaudeCacheReceipt(checksum: checksum, size: 3)).write(to: manifest)
        try payload.write(to: binary)
        XCTAssertEqual(ClaudeCacheVerification.verifiedCurrent(in: paths), version)
        try Data([1, 2, 4]).write(to: binary)
        XCTAssertNil(ClaudeCacheVerification.verifiedCurrent(in: paths))
        try payload.write(to: binary)
        let hidden = dir.appendingPathComponent("old-receipt")
        try FileManager.default.moveItem(at: manifest, to: hidden)
        XCTAssertNil(ClaudeCacheVerification.verifiedCurrent(in: paths))
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: hidden)
        XCTAssertNil(ClaudeCacheVerification.verifiedCurrent(in: paths))
    }
}
