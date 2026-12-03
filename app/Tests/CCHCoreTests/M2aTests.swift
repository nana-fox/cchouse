import XCTest
@testable import CCHCore

final class NetworkModeTests: XCTestCase {
    private let base = """
    {"id":"work","display_name":"W","mac_address":"02:11:22:33:44:55","cpus":4,"memory_mib":4096,
     "last_probe":null,"shared_folders":[],"clipboard_sync":true,"created_at":"2026-12-01T18:00:00Z","machine_id_b64":"Zm9v"
    """
    private let proxy = #""proxy":{"mode":"single","protocol":"socks5","endpoint_label":"x","keychain_ref":"r"}"#

    func testOneWayLockTowardFixedNode() {
        for from in NetworkMode.allCases {
            for to in NetworkMode.allCases {
                XCTAssertEqual(NetworkMode.canTransition(from: from, to: to), from == to || to == .fixedNode, "\(from)→\(to)")
            }
        }
    }

    func testDecodeDefaultsToFixedNodeAndRequiresProxy() throws {
        let legacy = try AccountConfig.decode(Data((base + "," + proxy + "}").utf8))
        XCTAssertEqual(legacy.network, .fixedNode)
        XCTAssertThrowsError(try AccountConfig.decode(Data((base + "}").utf8)))
        XCTAssertThrowsError(try AccountConfig.decode(Data((base + #","network":{"mode":"fixed_node"}}"#).utf8)))
        for mode in ["offline", "host_direct"] {
            let c = try AccountConfig.decode(Data((base + #","network":{"mode":"\#(mode)"}}"#).utf8))
            XCTAssertEqual(c.network.rawValue, mode)
            XCTAssertNil(c.proxy)
            let obj = try JSONSerialization.jsonObject(with: c.encoded()) as! [String: Any]
            XCTAssertEqual((obj["network"] as? [String: Any])?["mode"] as? String, mode)
            XCTAssertEqual(try AccountConfig.decode(c.encoded()), c)
        }
        XCTAssertThrowsError(try AccountConfig.decode(Data((base + #","network":{"mode":"direct"}}"#).utf8)))
    }

    func testGlobalDefaultAccount() throws {
        let g = try JSONDecoder().decode(GlobalState.self, from: Data(#"{"clipboard_sync":true,"default_account":"cc01"}"#.utf8))
        XCTAssertEqual(g.defaultAccount?.rawValue, "cc01")
        let bad = try JSONDecoder().decode(GlobalState.self, from: Data(#"{"clipboard_sync":true,"default_account":"BAD"}"#.utf8))
        XCTAssertNil(bad.defaultAccount)
        let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(g)) as! [String: Any]
        XCTAssertEqual(obj["default_account"] as? String, "cc01")
    }
}

final class ShareAliasTests: XCTestCase {
    func testMigrationAndDisplay() throws {
        let new = FolderPolicy.guestShareRoot, old = FolderPolicy.guestRoot
        XCTAssertEqual(FolderPolicy.reroot("/mnt/share/demo", to: new), "/home/claude/share/demo")
        XCTAssertEqual(FolderPolicy.reroot("/home/claude/share/demo", to: new), "/home/claude/share/demo")
        XCTAssertEqual(FolderPolicy.reroot("/home/claude/share/demo/src", to: old), "/mnt/share/demo/src")
        XCTAssertEqual(FolderPolicy.reroot("/mnt/sharex", to: new), "/mnt/sharex")
        XCTAssertEqual(FolderPolicy.reroot("/mnt/share", to: new), new)
        XCTAssertEqual(FolderPolicy.guestDisplay("/home/claude/share/demo"), "~/share/demo")
        XCTAssertEqual(FolderPolicy.guestDisplay("/mnt/share/demo"), "/mnt/share/demo")
        XCTAssertEqual(FolderPolicy.guestDisplay("/home/claude"), "~")
        XCTAssertEqual(FolderPolicy.guestDisplay("/tmp"), "/tmp")
        let json = """
        {"id":"work","display_name":"W","mac_address":"02:11:22:33:44:55","cpus":4,"memory_mib":4096,
         "proxy":{"mode":"single","protocol":"socks5","endpoint_label":"x","keychain_ref":"r"},
         "shared_folders":[{"id":"p","host_path":"/Users/x/demo","guest_mount":"/mnt/share/demo","read_only":false}],
         "clipboard_sync":true,"created_at":"2026-12-01T18:00:00Z","machine_id_b64":"Zm9v"}
        """
        // Old clone (no capabilities): the legacy /mnt/share path is kept, not broken.
        let c = try AccountConfig.decode(Data(json.utf8))
        XCTAssertEqual(c.sharedFolders[0].guestMount, "/mnt/share/demo")
        XCTAssertEqual(c.shareRoot, "/mnt/share")
        XCTAssertEqual(c.sharedFolders[0].shareName, "demo")
        XCTAssertFalse(String(decoding: try c.encoded(), as: UTF8.self).contains("guest_capabilities"))
        // A share_bind disk exposes the same folder at ~/share/<alias>; unknown capability names are ignored.
        let tagged = json.replacingOccurrences(of: #""clipboard_sync""#, with: #""guest_capabilities":["share_bind","future_x"],"clipboard_sync""#)
        let n = try AccountConfig.decode(Data(tagged.utf8))
        XCTAssertEqual(n.guestCapabilities, [.shareBind])
        XCTAssertEqual(n.sharedFolders[0].guestMount, "/home/claude/share/demo")
        XCTAssertEqual(n.shareRoot, "/home/claude/share")
        XCTAssertEqual(try AccountConfig.decode(n.encoded()), n)
        let obj = try JSONSerialization.jsonObject(with: n.encoded()) as! [String: Any]
        XCTAssertEqual(obj["guest_capabilities"] as? [String], ["share_bind"])
    }

    func testMakeFolderUsesAccountShareRoot() {
        let snap = FolderSnapshot(realPath: "/Users/x/app", identity: FolderIdentity(dev: 1, ino: 2))
        XCTAssertEqual(FolderPolicy.makeFolder(snap, existing: [], alias: "app").guestMount, "/home/claude/share/app")
        XCTAssertEqual(FolderPolicy.makeFolder(snap, existing: [], alias: "app", root: FolderPolicy.guestRoot).guestMount, "/mnt/share/app")
    }

    func testBaseManifestCapabilities() {
        XCTAssertEqual(BaseManifest.capabilities(nil), [])
        XCTAssertEqual(BaseManifest.capabilities(Data(#"{"name":"debian13-arm64"}"#.utf8)), [])
        XCTAssertEqual(BaseManifest.capabilities(Data("garbage".utf8)), [])
        XCTAssertEqual(BaseManifest.capabilities(Data(#"{"capabilities":["netmode_dhcp","share_bind","x"]}"#.utf8)),
                       [.netmodeDHCP, .shareBind])
    }

    func testValidateAlias() {
        XCTAssertNil(FolderPolicy.validateAlias("my-app_v1.2", existing: ["other"]))
        XCTAssertEqual(FolderPolicy.validateAlias("", existing: []), .empty)
        for bad in ["a b", "a/b", "项目", "../x", "a\\b", "é"] {
            XCTAssertEqual(FolderPolicy.validateAlias(bad, existing: []), .invalidChars, bad)
        }
        XCTAssertEqual(FolderPolicy.validateAlias("..", existing: []), .reserved)
        XCTAssertEqual(FolderPolicy.validateAlias(".", existing: []), .reserved)
        XCTAssertEqual(FolderPolicy.validateAlias("demo", existing: ["demo"]), .taken("demo"))
    }

    func testShareNameIsAlwaysAValidAlias() {
        for p in ["/Users/x/项目", "/Users/x/my app", "/Users/x/demo"] {
            let n = FolderPolicy.shareName(for: p, existing: ["demo"])
            XCTAssertNil(FolderPolicy.validateAlias(n, existing: ["demo"]), "\(p) → \(n)")
        }
    }

    // Issue #32: default aliases must fit the 64-byte limit, and overlong aliases must say so.
    func testIssue32LongFolderNameDefaultsToValidAlias() {
        let long80 = String(repeating: "a", count: 80)
        let n = FolderPolicy.shareName(for: "/Users/x/" + long80, existing: [])
        XCTAssertLessThanOrEqual(n.utf8.count, 64, n)
        XCTAssertNil(FolderPolicy.validateAlias(n, existing: []), n)
    }

    func testIssue32DedupSuffixStaysWithinLimit() {
        let long64 = String(repeating: "b", count: 64)
        let long80 = String(repeating: "b", count: 80)
        for folder in [long64, long80] {
            var existing = [long64]
            let second = FolderPolicy.shareName(for: "/Users/x/" + folder, existing: existing)
            XCTAssertTrue(second.hasSuffix("-2"), second)
            XCTAssertLessThanOrEqual(second.utf8.count, 64, second)
            XCTAssertNil(FolderPolicy.validateAlias(second, existing: existing), second)
            existing.append(second)
            // Fill -2 ... -9 so the next name needs a two-digit suffix.
            while existing.count < 9 {
                existing.append(FolderPolicy.shareName(for: "/Users/x/" + folder, existing: existing))
            }
            let tenth = FolderPolicy.shareName(for: "/Users/x/" + folder, existing: existing)
            XCTAssertTrue(tenth.hasSuffix("-10"), tenth)
            XCTAssertLessThanOrEqual(tenth.utf8.count, 64, tenth)
            XCTAssertNil(FolderPolicy.validateAlias(tenth, existing: existing), tenth)
            XCTAssertEqual(Set(existing + [tenth]).count, existing.count + 1)
        }
    }

    func testIssue32OverlongAliasReportsLengthError() {
        XCTAssertNil(FolderPolicy.validateAlias(String(repeating: "a", count: 64), existing: []))
        let err = FolderPolicy.validateAlias(String(repeating: "a", count: 65), existing: [])
        XCTAssertNotNil(err)
        XCTAssertNotEqual(err, .invalidChars)
        XCTAssertEqual(err, .tooLong)
        XCTAssertTrue(err?.description.contains("64") ?? false, err?.description ?? "nil")
        // Character rules still win over length for non-ASCII / separators.
        XCTAssertEqual(FolderPolicy.validateAlias(String(repeating: "项", count: 30), existing: []), .invalidChars)
        XCTAssertEqual(FolderPolicy.validateAlias(String(repeating: "a/", count: 40), existing: []), .invalidChars)
    }
}

final class DialIPTests: XCTestCase {
    func testWithDialIP() {
        XCTAssertEqual(NodeURI.withDialIP("vless://u@node.example.com:443?security=reality&sni=a.com#HK", ip: "203.0.113.9"),
                       "vless://u@node.example.com:443?security=reality&sni=a.com&dial_ip=203.0.113.9#HK")
        XCTAssertEqual(NodeURI.withDialIP("trojan://p@h.example.com:443?dial_ip=1.1.1.1&sni=x#n", ip: "203.0.113.9"),
                       "trojan://p@h.example.com:443?sni=x&dial_ip=203.0.113.9#n")
        XCTAssertEqual(NodeURI.withDialIP("trojan://p@h.example.com:443?dial_ip=1.1.1.1", ip: nil), "trojan://p@h.example.com:443")
        XCTAssertEqual(NodeURI.withDialIP("vmess://eyJ9", ip: "203.0.113.9"), "vmess://eyJ9?dial_ip=203.0.113.9")
    }

    func testDialIPParsedOnlyAsIPv4Literal() throws {
        let ok = try NodeURI.parse("trojan://p@h.example.com:443?dial_ip=203.0.113.9#n").get()
        XCTAssertEqual(ok.dialIP, "203.0.113.9")
        XCTAssertEqual(ok.host, "h.example.com")
        let bad = try NodeURI.parse("trojan://p@h.example.com:443?dial_ip=evil.example#n").get()
        XCTAssertNil(bad.dialIP)
    }

    func testVmessKeepsDialIPQuery() throws {
        let body = Data(#"{"v":"2","ps":"n","add":"v.example.com","port":"443","id":"11111111-2222-3333-4444-555555555555","aid":"0","net":"tcp"}"#.utf8)
            .base64EncodedString()
        let spec = try NodeURI.parse(NodeURI.withDialIP("vmess://" + body, ip: "203.0.113.9")).get()
        XCTAssertEqual(spec.host, "v.example.com")
        XCTAssertEqual(spec.dialIP, "203.0.113.9")
    }

    func testLegacyShadowsocksKeepsDialIPQuery() throws {
        let b64 = Data("aes-256-gcm:pw@s.example.com:8388".utf8).base64EncodedString()
        let spec = try NodeURI.parse(NodeURI.withDialIP("ss://\(b64)#n", ip: "203.0.113.9")).get()
        XCTAssertEqual(spec.host, "s.example.com")
        XCTAssertEqual(spec.port, 8388)
        XCTAssertEqual(spec.dialIP, "203.0.113.9")
    }

    func testHelperRequestAndReply() throws {
        let req = try JSONSerialization.jsonObject(with: DialIP.request(host: "a.example.com", timeoutMs: 4000)) as! [String: Any]
        XCTAssertEqual(Set(req.keys), ["host", "timeout_ms"])
        let r = try DialIP.parse(Data(#"{"host":"a.example.com","ip":"203.0.113.9","source":"google_doh"}"#.utf8), host: "a.example.com")
        XCTAssertEqual(r.ip, "203.0.113.9")
        XCTAssertEqual(r.source, "google_doh")
        XCTAssertThrowsError(try DialIP.parse(Data(#"{"host":"b.example.com","ip":"203.0.113.9"}"#.utf8), host: "a.example.com"))
        XCTAssertThrowsError(try DialIP.parse(Data(#"{"host":"a.example.com","ip":"::1"}"#.utf8), host: "a.example.com"))
        XCTAssertThrowsError(try DialIP.parse(Data("nope".utf8), host: "a.example.com"))
        XCTAssertThrowsError(try DialIP.resolve(host: "a.example.com", helper: nil))
    }
}

final class ScrollTests: XCTestCase {
    func testScrollRequest() throws {
        let line = try GuestProtocol.Request.scroll(dx: -30, dy: 120).line(id: "9")
        let obj = try JSONSerialization.jsonObject(with: line.dropLast()) as! [String: Any]
        XCTAssertEqual(obj["op"] as? String, "scroll")
        XCTAssertEqual(obj["dx"] as? Int, -30)
        XCTAssertEqual(obj["dy"] as? Int, 120)
        XCTAssertNil(GuestProtocol.Request.scroll(dx: 0, dy: 1).validate())
        XCTAssertNotNil(GuestProtocol.Request.scroll(dx: 0, dy: 0).validate())
        XCTAssertNotNil(GuestProtocol.Request.scroll(dx: 0, dy: GuestProtocol.Request.scrollMax + 1).validate())
    }

    func testSyncTimeRequest() throws {
        let line = try GuestProtocol.Request.syncTime(unixSecs: 1_796_180_000).line(id: "7")
        XCTAssertEqual(line.last, 0x0A)
        let obj = try JSONSerialization.jsonObject(with: line.dropLast()) as! [String: Any]
        XCTAssertEqual(Set(obj.keys), ["id", "op", "unix_secs"])
        XCTAssertEqual(obj["op"] as? String, "sync_time")
        XCTAssertEqual(obj["unix_secs"] as? Int, 1_796_180_000)
        XCTAssertNil(GuestProtocol.Request.syncTime(unixSecs: 1_796_180_000).validate())
        XCTAssertNotNil(GuestProtocol.Request.syncTime(unixSecs: 0).validate()) // guestd requires a positive value
    }

    func testMapperCarriesFractionsAndSigns() {
        var m = ScrollMapper()
        m.add(scrollingDeltaX: 0, scrollingDeltaY: 0.2) // 0.6 units
        XCTAssertNil(m.takeUnits())
        m.add(scrollingDeltaX: 0, scrollingDeltaY: 0.2)
        XCTAssertEqual(m.takeUnits()?.dy, 1)
        m.reset()
        m.add(scrollingDeltaX: 40, scrollingDeltaY: -40) // one detent each way
        let u = m.takeUnits()!
        XCTAssertEqual(u.dx, -120)
        XCTAssertEqual(u.dy, -120)
        XCTAssertNil(m.takeUnits())
    }

    func testMapperClampsAndLines() {
        var m = ScrollMapper()
        m.add(scrollingDeltaX: 0, scrollingDeltaY: 10_000)
        XCTAssertEqual(m.takeUnits(max: 1000)?.dy, 1000)
        XCTAssertEqual(m.takeUnits(max: 1000)?.dy, 1000)
        m.reset()
        m.add(scrollingDeltaX: 0, scrollingDeltaY: 40) // 120 units = 3 lines
        XCTAssertEqual(m.takeLines()?.dy, 3)
        XCTAssertNil(m.takeLines())
    }
}

final class DefaultAccountProtocolTests: XCTestCase {
    func testGetSetDefault() throws {
        guard case .success(.getDefault) = ControlRequest.parse(Data(#"{"cmd":"get_default"}"#.utf8)) else { return XCTFail() }
        guard case .success(.setDefault(let id)) = ControlRequest.parse(Data(#"{"cmd":"set_default","account":"cc01"}"#.utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(id.rawValue, "cc01")
        guard case .failure(.badAccount) = ControlRequest.parse(Data(#"{"cmd":"set_default","account":"BAD"}"#.utf8)) else {
            return XCTFail()
        }
        let some = ControlResponse.parse(ControlResponse.defaultAccount(AccountSummary(id: "cc01", displayName: "主力", state: .stopped)))
        XCTAssertEqual(some?.ok, true)
        XCTAssertEqual(some?.account, "cc01")
        XCTAssertEqual(some?.displayName, "主力")
        let list = ControlResponse.parse(ControlResponse.list([AccountSummary(id: "off", displayName: "o", state: .offline)]))
        XCTAssertEqual(list?.accounts.map(\.state), [.offline])
        XCTAssertEqual(AccountPhase.offline.label, "离线")
        XCTAssertEqual(ControlResponse.parse(ControlResponse.ok(["cwd": "/home/claude/share/app"]))?.cwd, "/home/claude/share/app")
        XCTAssertNil(ControlResponse.parse(ControlResponse.ok(["cwd": NSNull()]))?.cwd)
        let none = ControlResponse.parse(ControlResponse.defaultAccount(nil))
        XCTAssertEqual(none?.ok, true)
        XCTAssertNil(none?.account)
    }
}

final class BaseManifestReleaseTests: XCTestCase {
    private let h = String(repeating: "ab", count: 32)

    private func manifest(_ caps: [String], disk: [String: Any]? = nil) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "version": "0.1.0", "capabilities": caps,
            "disk": disk ?? ["sha256": h.uppercased(), "size_bytes": 12],
            "efi": ["sha256": "sha256:" + h],
        ])
    }

    func testRelease() throws {
        let r = try BaseManifest.release(manifest(["share_bind", "netmode_dhcp", "display_scale", "future_thing"]))
        XCTAssertEqual(r.diskSHA256, h)
        XCTAssertEqual(r.efiSHA256, h)
        XCTAssertEqual(r.diskSize, 12)
        XCTAssertEqual(r.version, "0.1.0")
        XCTAssertThrowsError(try BaseManifest.release(manifest(["share_bind"]))) {
            XCTAssertEqual($0 as? BaseManifest.ManifestError, .lacksCapabilities(["display_scale", "netmode_dhcp"]))
        }
        XCTAssertThrowsError(try BaseManifest.release(manifest(["share_bind", "netmode_dhcp"]))) {
            XCTAssertEqual($0 as? BaseManifest.ManifestError, .lacksCapabilities(["display_scale"]))
        }
        XCTAssertThrowsError(try BaseManifest.release(manifest(["share_bind", "netmode_dhcp", "display_scale"], disk: ["size_bytes": 1]))) {
            XCTAssertEqual($0 as? BaseManifest.ManifestError, .missing("disk.sha256"))
        }
        XCTAssertThrowsError(try BaseManifest.release(Data("{".utf8))) {
            XCTAssertEqual($0 as? BaseManifest.ManifestError, .unreadable)
        }
    }

    func testNormalizeSHA256() {
        XCTAssertEqual(BaseManifest.normalizeSHA256("  \(h.uppercased())  cchouse-base.tar.zst\n"), h)
        XCTAssertEqual(BaseManifest.normalizeSHA256("SHA256:\(h)"), h)
        XCTAssertNil(BaseManifest.normalizeSHA256(String(h.dropLast())))
        XCTAssertNil(BaseManifest.normalizeSHA256(String(repeating: "g", count: 64)))
    }
}
