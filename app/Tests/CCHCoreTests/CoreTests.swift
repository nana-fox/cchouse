import XCTest
@testable import CCHCore

final class AccountIDTests: XCTestCase {
    func testRegex() {
        for ok in ["a", "work", "cc01", "0", "a-b-c", String(repeating: "a", count: 32)] { XCTAssertNotNil(AccountID(ok), ok) }
        for bad in ["", "-a", "A", "work_1", "工作", "a b", String(repeating: "a", count: 33), "a.b", "../x"] {
            XCTAssertNil(AccountID(bad), bad)
        }
    }

    func testSlug() {
        XCTAssertEqual(AccountID.slug(from: "Work Main!")?.rawValue, "work-main")
        XCTAssertEqual(AccountID.slug(from: "cc01")?.rawValue, "cc01")
        XCTAssertNil(AccountID.slug(from: "工作主力"))
    }

    func testDecodeRejectsInvalid() {
        XCTAssertThrowsError(try JSONDecoder().decode([AccountID].self, from: Data("[\"Bad\"]".utf8)))
    }
}

final class ConfigTests: XCTestCase {
    func sample() -> AccountConfig {
        AccountConfig(id: AccountID("work")!, displayName: "工作主力", macAddress: "02:11:22:33:44:55", cpus: 4, memoryMiB: 4096,
                      proxy: .init(mode: "single", proto: "socks5", endpointLabel: "SOCKS5 · 198.51.100.77:6159", keychainRef: "cchouse.proxy.work"),
                      lastProbe: .init(ip: "203.0.113.42", location: "Los Angeles, US", isp: "AT&T", latencyMs: 148,
                                       checkedAt: Date(timeIntervalSince1970: 1_796_000_000)),
                      sharedFolders: [.init(id: "proj-1", hostPath: "/Users/x/demo", guestMount: "/mnt/share/demo")],
                      createdAt: Date(timeIntervalSince1970: 1_796_000_000), machineIdB64: "AAAA")
    }

    func testContractKeysRoundTrip() throws {
        let data = try sample().encoded()
        let obj = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for key in ["id", "display_name", "mac_address", "cpus", "memory_mib", "proxy", "last_probe", "shared_folders",
                    "clipboard_sync", "created_at", "machine_id_b64"] {
            XCTAssertNotNil(obj[key], key)
        }
        let proxy = obj["proxy"] as! [String: Any]
        XCTAssertEqual(Set(proxy.keys), ["mode", "protocol", "endpoint_label", "keychain_ref"])
        let folder = (obj["shared_folders"] as! [[String: Any]])[0]
        XCTAssertEqual(Set(folder.keys), ["id", "host_path", "guest_mount", "read_only"])
        // M1b extension (pending contract sign-off): identity + sensitive ack, emitted only when set.
        var c = sample()
        c.sharedFolders[0] = .init(id: "proj-1", hostPath: "/Users/x/demo", guestMount: "/home/claude/share/demo",
                                   identity: FolderIdentity(dev: 16777230, ino: 42), sensitiveAck: true)
        let ext = (try JSONSerialization.jsonObject(with: c.encoded()) as! [String: Any])["shared_folders"] as! [[String: Any]]
        XCTAssertEqual(Set(ext[0].keys), ["id", "host_path", "guest_mount", "read_only", "host_dev", "host_ino", "sensitive_ack"])
        XCTAssertEqual(try AccountConfig.decode(c.encoded()), c)
        XCTAssertEqual((obj["last_probe"] as! [String: Any])["checked_at"] as? String, "2026-11-30T00:53:20Z")
        XCTAssertEqual(try AccountConfig.decode(data), sample())
    }

    func testDecodesContractExample() throws {
        let json = """
        {"id":"work","display_name":"工作主力","mac_address":"52:54:00:aa:bb:cc","cpus":4,"memory_mib":4096,
         "proxy":{"mode":"single","protocol":"socks5","endpoint_label":"us-west-isp-01","keychain_ref":"cchouse.proxy.work"},
         "last_probe":{"ip":"203.0.113.42","location":"Los Angeles, US","isp":"AT&T Residential","latency_ms":148,"checked_at":"2026-12-01T18:00:00Z"},
         "shared_folders":[{"id":"proj-1","host_path":"/Users/example/projects/demo","guest_mount":"/mnt/share/demo","read_only":false}],
         "clipboard_sync":true,"created_at":"2026-12-01T18:00:00Z","machine_id_b64":"Zm9v"}
        """
        let c = try AccountConfig.decode(Data(json.utf8))
        XCTAssertEqual(c.sharedFolders.first?.shareName, "demo")
        XCTAssertEqual(c.lastProbe?.latencyMs, 148)
    }

    func testNoSecretsInConfig() throws {
        let text = String(decoding: try sample().encoded(), as: UTF8.self)
        XCTAssertFalse(text.contains("pass"))
    }

    func testGlobalStateDefaults() throws {
        let s = try JSONDecoder().decode(GlobalState.self, from: Data("{}".utf8))
        XCTAssertTrue(s.clipboardSync)
        XCTAssertNil(s.selectedAccount)
        XCTAssertNil(s.defaultAccount)

        // Legacy state.json with default_tier and clipboard_sync=false decodes cleanly without dropping
        // sibling fields, omits the retired default_tier key, and normalizes clipboardSync to true (#387).
        let legacy = try JSONDecoder().decode(
            GlobalState.self,
            from: Data(#"{"default_tier":"standard","clipboard_sync":false,"selected_account":"work"}"#.utf8)
        )
        XCTAssertTrue(legacy.clipboardSync)
        XCTAssertEqual(legacy.selectedAccount?.rawValue, "work")
        let encoded = try JSONEncoder().encode(legacy)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(obj["default_tier"])
        XCTAssertEqual(obj["clipboard_sync"] as? Bool, true)
        XCTAssertEqual(obj["selected_account"] as? String, "work")

        // Legacy AccountConfig with clipboard_sync=false decodes cleanly and normalizes to true (#387).
        let legacyAccountJSON = """
        {"id":"work","display_name":"Work","mac_address":"02:aa:bb:cc:dd:ee","cpus":2,"memory_mib":2048,
         "network":{"mode":"offline"},"shared_folders":[],"clipboard_sync":false,
         "created_at":"2026-12-01T18:00:00Z","machine_id_b64":"Zm9v"}
        """
        let decodedAccount = try AccountConfig.decode(Data(legacyAccountJSON.utf8))
        XCTAssertTrue(decodedAccount.clipboardSync)
        let reencodedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try decodedAccount.encoded()) as? [String: Any])
        XCTAssertEqual(reencodedObj["clipboard_sync"] as? Bool, true)
        let constructed = AccountConfig(id: AccountID("work")!, displayName: "Work", macAddress: "02:aa:bb:cc:dd:ee",
                                        cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                        clipboardSync: false, machineIdB64: "Zm9v")
        XCTAssertTrue(constructed.clipboardSync)
    }

    func testPaths() {
        let p = CCHPaths.resolve(environment: ["CCHOUSE_HOME": "/tmp/cch-x"])
        XCTAssertEqual(p.controlSocket.path, "/tmp/cch-x/run/control.sock")
        XCTAssertEqual(p.disk(AccountID("work")!).path, "/tmp/cch-x/accounts/work/disk.raw")
        XCTAssertEqual(p.baseDisk.lastPathComponent, "debian13-arm64.raw")
    }
}

final class NodeURITests: XCTestCase {
    func node(_ s: String) -> NodeSpec? { try? NodeURI.parse(s).get() }

    func testSocks() {
        let n = node("socks5://user:p%40ss@198.51.100.77:6159")!
        XCTAssertEqual(n.proto, .socks5); XCTAssertEqual(n.host, "198.51.100.77"); XCTAssertEqual(n.port, 6159)
        XCTAssertEqual(n.user, "user"); XCTAssertEqual(n.password, "p@ss")
        XCTAssertTrue(n.isDirectSOCKS5)
        XCTAssertEqual(n.preview, "SOCKS5 · 198.51.100.77:6159")
        XCTAssertFalse(node("socks5://proxy.example.com:1080")!.isDirectSOCKS5)
    }

    func testVlessReality() {
        let n = node("vless://8f2c1a2b-0000-4000-8000-000000000000@front.example.com:443?security=reality&pbk=KEY&sid=ab&type=tcp&flow=xtls-rprx-vision&sni=www.apple.com#jp")!
        XCTAssertEqual(n.proto, .vless); XCTAssertEqual(n.params["pbk"], "KEY"); XCTAssertEqual(n.fragment, "jp")
    }

    func testVmess() {
        let obj = #"{"v":"2","ps":"n","add":"1.2.3.4","port":"443","id":"uuid-1","aid":"0","net":"ws","path":"/w","tls":"tls"}"#
        let n = node("vmess://" + Data(obj.utf8).base64EncodedString())!
        XCTAssertEqual(n.proto, .vmess); XCTAssertEqual(n.port, 443); XCTAssertEqual(n.params["net"], "ws")
    }

    func testShadowsocks() {
        let sip = "ss://" + Data("aes-256-gcm:secret".utf8).base64EncodedString() + "@5.6.7.8:8388#x"
        XCTAssertEqual(node(sip)?.password, "secret")
        XCTAssertEqual(node(sip)?.user, "aes-256-gcm")
        let legacy = "ss://" + Data("chacha20-ietf-poly1305:pw@9.9.9.9:1234".utf8).base64EncodedString()
        XCTAssertEqual(node(legacy)?.host, "9.9.9.9"); XCTAssertEqual(node(legacy)?.port, 1234)
    }

    func testErrors() {
        if case .failure(.unsupportedScheme) = NodeURI.parse("ftp://a:1") {} else { XCTFail() }
        if case .failure = NodeURI.parse("vless://host:443") {} else { XCTFail("vless needs uuid") }
    }

    func testHttpProxyWhitelistAndSubscriptionRejection() throws {
        // Subscription URLs and plain webpages must NOT be accepted as HTTP proxies (#207).
        for rejected in [
            "https://sub.example.com/api/v1/client/subscribe?token=test_secret_token_99",
            "https://cchouse.app/cloud",
            "http://example.com",
            "https://example.com:8443/link/abc?clash=1",
            "http://198.51.100.7:8080/sub",
            "http://198.51.100.7:8080?token=test_secret_token_99",
        ] {
            if case .success(let spec) = NodeURI.parse(rejected) {
                XCTFail("expected \(rejected) to be rejected, got \(spec)")
            }
        }

        // Valid HTTP/HTTPS proxies must continue to pass without regression.
        for accepted in [
            "http://u:p@198.51.100.7:8080",
            "http://198.51.100.7:3128",
            "http://198.51.100.7:8080/",
            "https://u:p@proxy.example.com",
            "https://proxy.example.com:443/",
            "http://proxy.example.com:8080?dial_ip=192.0.2.1",
            "https://u:p@proxy.example.com:8443?sni=proxy.example.com&fp=chrome",
            "http://proxy.example.com:8080#office",
        ] {
            XCTAssertNoThrow(try NodeURI.parse(accepted).get(), "expected valid HTTP proxy: \(accepted)")
        }

        // Legacy stored backup secrets (`http://<ip>` on default port 80) continue to parse via `parseStored`.
        XCTAssertEqual(try NodeURI.parseStored("http://198.51.100.7").get().port, 80)
        if case .success = NodeURI.parse("http://198.51.100.7") {
            XCTFail("interactive parse must still reject portless unauthenticated http://<ip>")
        }
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该账号的代理信息（文件）"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该账号的节点信息（文件）"), "node_missing")
    }

    func testDiagnosticErrorCodeSupportsAccountAndEnvironmentMissingNodeWording() {
        // Legacy "账号" wording
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该账号的代理信息（文件）"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该账号的节点信息（文件）"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该账号的代理"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该账号的节点"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该账号的网络信息（文件）"), "node_missing")

        // New "环境" wording
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该环境的代理信息（文件）"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该环境的节点信息（文件）"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该环境的代理"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该环境的节点"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("没有找到该环境的网络信息（文件）"), "node_missing")

        // Unrelated errors keep their own categories
        XCTAssertNotEqual(DiagnosticFields.errorCode("没有找到该环境的网络接口"), "node_missing")
        XCTAssertEqual(DiagnosticFields.errorCode("网络连接已断开"), "network")
        XCTAssertEqual(DiagnosticFields.errorCode("环境响应超时"), "timeout")
    }

    func testParseErrorsNeverEchoCredentials() {
        let multiline = "198.51.100.77:6159:test_user_secret_01:test_pass_secret_88\nsocks5://198.51.100.77:1080"
        let spaceSeparated = "socks5://test_user_secret_01:test_pass_secret_88@198.51.100.77:1080 socks5://198.51.100.78:1080"
        let malformedScheme = "test_user_secret_01:test_pass_secret_88@198.51.100.77://1080"
        let subWithToken = "https://sub.example.com/subscribe?token=test_pass_secret_88"
        for raw in [multiline, spaceSeparated, malformedScheme, subWithToken] {
            switch NodeURI.parse(raw) {
            case .success:
                XCTFail("expected failure for malformed input: \(raw)")
            case .failure(let err):
                let text = err.description
                XCTAssertFalse(text.contains("test_user_secret_01"), "leaked username in: \(text)")
                XCTAssertFalse(text.contains("test_pass_secret_88"), "leaked secret in: \(text)")
            }
            let classified = NodeInput.classify(raw)
            if let text = classified.blockingMessage {
                XCTAssertFalse(text.contains("test_user_secret_01"), "leaked username in classify: \(text)")
                XCTAssertFalse(text.contains("test_pass_secret_88"), "leaked secret in classify: \(text)")
            } else {
                XCTFail("expected blocking message for \(raw)")
            }
        }
    }

    func testNodeInputClassificationAndConversionRoundTrip() throws {
        XCTAssertEqual(NodeInput.classify("   \n\t "), .empty)

        // 1. Bare residential proxy `IP:port:user:pass` (including colons, `@`, and `%` inside password).
        guard case .convert(let conv1) = NodeInput.classify("198.51.100.77:6159:user_01:p@ss:w%40rd") else {
            return XCTFail("expected conversion for IP:port:user:pass")
        }
        XCTAssertEqual(conv1.hint, "识别到 IP:端口:用户名:密码 格式")
        XCTAssertFalse(conv1.hint.contains("user_01"))
        XCTAssertFalse(conv1.hint.contains("p@ss"))
        let socksSpec = try NodeURI.parse(conv1.socks5).get()
        XCTAssertEqual(socksSpec.proto, .socks5)
        XCTAssertEqual(socksSpec.host, "198.51.100.77")
        XCTAssertEqual(socksSpec.port, 6159)
        XCTAssertEqual(socksSpec.user, "user_01")
        XCTAssertEqual(socksSpec.password, "p@ss:w%40rd")
        let httpSpec = try NodeURI.parse(conv1.http).get()
        XCTAssertEqual(httpSpec.proto, .http)
        XCTAssertEqual(httpSpec.password, "p@ss:w%40rd")

        // 2. Domain `host:port:user:pass`, `user:pass@host:port`, and `host:port`.
        guard case .convert(let convDomain) = NodeInput.classify("gate.example.com:8080:u1:p1") else {
            return XCTFail("expected conversion for domain:port:user:pass")
        }
        XCTAssertEqual(convDomain.hint, "识别到 地址:端口:用户名:密码 格式")
        XCTAssertEqual(try NodeURI.parse(convDomain.socks5).get().host, "gate.example.com")

        guard case .convert(let convAt) = NodeInput.classify("u1:p@ss@198.51.100.77:6159") else {
            return XCTFail("expected conversion for user:pass@IP:port")
        }
        XCTAssertEqual(try NodeURI.parse(convAt.socks5).get().password, "p@ss")

        guard case .convert(let convHostPort) = NodeInput.classify("198.51.100.77:1080") else {
            return XCTFail("expected conversion for IP:port")
        }
        XCTAssertEqual(convHostPort.socks5, "socks5://198.51.100.77:1080")
        XCTAssertEqual(convHostPort.http, "http://198.51.100.77:1080")
        XCTAssertNoThrow(try NodeURI.parse(convHostPort.http).get())

        // 3. IPv6 literals, broken IPv4s, and single-label hosts must NEVER false-trigger conversion.
        for nonConvertible in ["2001:4860:4860:8888", "::1", "[2001:db8::1]:1080", "198.51.100.999:1080", "localhost:1080"] {
            if case .convert(let bad) = NodeInput.classify(nonConvertible) {
                XCTFail("unexpected conversion for \(nonConvertible): \(bad)")
            }
        }

        // 4. Subscription import links, unsupported protocols, Base64 subscription blobs, and disabled Hysteria2.
        if case .invalid(let msg) = NodeInput.classify("clash://install-config?url=https://example.com/sub") {
            XCTAssertTrue(msg.contains("订阅导入链接"), msg)
        } else { XCTFail("expected clash:// rejection") }

        if case .invalid(let msg) = NodeInput.classify("tuic://uuid:pass@203.0.113.9:443") {
            XCTAssertTrue(msg.contains("TUIC"), msg)
        } else { XCTFail("expected tuic:// rejection") }

        let b64Sub = Data("vless://8f2c1a2b-0000-4000-8000-000000000000@203.0.113.1:443\ntrojan://pw@203.0.113.2:443".utf8).base64EncodedString()
        if case .invalid(let msg) = NodeInput.classify(b64Sub) {
            XCTAssertTrue(msg.contains("订阅内容"), msg)
        } else { XCTFail("expected base64 subscription rejection") }

        XCTAssertEqual(NodeInput.classify("hysteria2://pw@203.0.113.5:443").tone, .warning)
        XCTAssertEqual(NodeInput.classify("socks5://198.51.100.77:1080").tone, .valid)
    }

    func testIPv4Literal() {
        XCTAssertTrue(IPv4.isLiteral("127.0.0.1"))
        for bad in ["1.2.3", "256.1.1.1", "01.2.3.4", "a.b.c.d", "1.2.3.4.5", "::1"] { XCTAssertFalse(IPv4.isLiteral(bad), bad) }
    }
}

final class XrayConfigTests: XCTestCase {
    let rendered: [String: Any] = [
        "log": ["access": "none", "error": "none", "loglevel": "none"],
        "inbounds": [["listen": "127.0.0.1", "port": 40123, "protocol": "socks"]],
        "outbounds": [["tag": "reject", "protocol": "blackhole"], ["tag": "exit", "protocol": "vless"]],
    ]

    func testValidateRejects() {
        XCTAssertThrowsError(try XrayConfig.validate(["inbounds": [["listen": "0.0.0.0"]], "outbounds": [["protocol": "blackhole"]]]))
        XCTAssertThrowsError(try XrayConfig.validate(["inbounds": [["listen": "127.0.0.1"]], "outbounds": [["protocol": "blackhole"], ["protocol": "freedom"]]]))
        XCTAssertThrowsError(try XrayConfig.validate(["inbounds": [["listen": "127.0.0.1"]], "outbounds": [["protocol": "vless"]]]))
        XCTAssertNoThrow(try XrayConfig.validate(rendered))
    }

    /// nethelper's `warning` hides outbound handshake failures (Info in Xray 26.x); the child logs `info` to its pipe,
    /// with no error-file redirect and no access log.
    func testDiagnosticsLoggingOverride() throws {
        let c = XrayConfig.withDiagnosticsLogging(rendered)
        let log = try XCTUnwrap(c["log"] as? [String: Any])
        XCTAssertEqual(log["loglevel"] as? String, "info")
        XCTAssertEqual(log["access"] as? String, "none")
        XCTAssertNil(log["error"], "error must go to stdout/stderr (the classified pipe), not a file or 'none'")
        XCTAssertNoThrow(try XrayConfig.validate(c))
        XCTAssertEqual((c["outbounds"] as? [[String: Any]])?.count, 2)
    }

    func testHysteria2IsDisabledInThisRelease() throws {
        let n = try NodeURI.parse("hysteria2://pw@203.0.113.5:443?sni=example.com").get()
        XCTAssertNotNil(n.unsupportedReason)
        XCTAssertNil(try NodeURI.parse("vless://id@203.0.113.5:443?security=reality&pbk=K").get().unsupportedReason)
        XCTAssertNil(try NodeURI.parse("socks5://u:p@203.0.113.5:1080").get().unsupportedReason)
    }
}

final class FrameTests: XCTestCase {
    func testRoundTripAndPartial() throws {
        let frames = [PTYFrame.open(cols: 120, rows: 36, cwd: "/mnt/share/a", cmd: ["claude"]), .data(Data("hi\r\n".utf8)),
                      .resize(cols: 140, rows: 40), PTYFrame(.exit, Data("{\"code\":3}".utf8))]
        let wire = frames.map { $0.encoded() }.reduce(Data(), +)
        var dec = PTYFrameDecoder()
        var got: [PTYFrame] = []
        for b in wire { got += try dec.feed(Data([b])) }
        XCTAssertEqual(got, frames)
        XCTAssertEqual(got[3].exitCode, 3)
        XCTAssertEqual(wire.prefix(5), Data([0x01, 0, 0, 0, UInt8(frames[0].payload.count)]))
        let open = try JSONSerialization.jsonObject(with: frames[0].payload) as! [String: Any]
        XCTAssertEqual(open["cwd"] as? String, "/mnt/share/a")
    }

    func testRejectsBad() {
        var d = PTYFrameDecoder()
        XCTAssertThrowsError(try d.feed(Data([0x0C, 0, 0, 0, 0])))
        var e = PTYFrameDecoder()
        XCTAssertThrowsError(try e.feed(Data([0x02, 0xFF, 0xFF, 0xFF, 0xFF])))
    }
}

final class GuestProtocolTests: XCTestCase {
    func testRequestLines() throws {
        let line = try GuestProtocol.Request.clipboardSet("你好").line(id: "7")
        XCTAssertEqual(line.last, 0x0A)
        let o = try JSONSerialization.jsonObject(with: line.dropLast()) as! [String: Any]
        XCTAssertEqual(o["op"] as? String, "clipboard_set"); XCTAssertEqual(o["id"] as? String, "7"); XCTAssertEqual(o["text"] as? String, "你好")
    }

    func testLimits() {
        XCTAssertNotNil(GuestProtocol.Request.clipboardSet(String(repeating: "a", count: 1024 * 1024 + 1)).validate())
        // The limit is the encoded line: exactly 1 MiB of text no longer fits once wrapped in JSON.
        XCTAssertNotNil(GuestProtocol.Request.clipboardSet(String(repeating: "a", count: 1024 * 1024)).validate())
        XCTAssertNil(GuestProtocol.Request.clipboardSet(String(repeating: "a", count: 1024 * 1024 - 128)).validate())
        XCTAssertNotNil(GuestProtocol.Request.pasteText(String(repeating: "中", count: 22000)).validate())
        XCTAssertNotNil(GuestProtocol.Request.openURL("file:///etc/passwd").validate())
        XCTAssertNotNil(GuestProtocol.Request.openURL("javascript:alert(1)").validate())
        XCTAssertNil(GuestProtocol.Request.openURL("https://claude.ai/oauth/authorize?x=1").validate())
        XCTAssertNil(GuestProtocol.Request.chromiumPause(ttlSecs: 120).validate())
        XCTAssertNotNil(GuestProtocol.Request.chromiumPause(ttlSecs: 9).validate())
        XCTAssertNil(GuestProtocol.Request.chromiumPause(ttlSecs: 660).validate())
        XCTAssertNil(GuestProtocol.Request.chromiumPause(ttlSecs: 900).validate())
        XCTAssertNotNil(GuestProtocol.Request.chromiumPause(ttlSecs: 901).validate())
        XCTAssertNil(GuestProtocol.Request.chromiumResume(leaseToken: "abc123").validate())
        XCTAssertNotNil(GuestProtocol.Request.chromiumResume(leaseToken: "").validate())
        XCTAssertNotNil(GuestProtocol.Request.chromiumResume(leaseToken: String(repeating: "a", count: 129)).validate())
    }

    func testChromiumLeaseRequestLines() throws {
        let pauseLine = try GuestProtocol.Request.chromiumPause(ttlSecs: 180).line(id: "p1")
        let pauseObj = try XCTUnwrap(JSONSerialization.jsonObject(with: pauseLine.dropLast()) as? [String: Any])
        XCTAssertEqual(pauseObj["op"] as? String, "chromium_pause")
        XCTAssertEqual(pauseObj["ttl_secs"] as? Int, 180)
        XCTAssertNil(pauseObj["for_export"])
        let line = try GuestProtocol.Request.chromiumPause(ttlSecs: 180, forExport: true).line(id: "export")
        let export = try XCTUnwrap(JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
        XCTAssertEqual(export["op"] as? String, "chromium_pause")
        XCTAssertEqual(export["for_export"] as? Bool, true)

        let resumeLine = try GuestProtocol.Request.chromiumResume(leaseToken: "deadbeef").line(id: "r1")
        let resumeObj = try XCTUnwrap(JSONSerialization.jsonObject(with: resumeLine.dropLast()) as? [String: Any])
        XCTAssertEqual(resumeObj["op"] as? String, "chromium_resume")
        XCTAssertEqual(resumeObj["lease_token"] as? String, "deadbeef")
    }

    func testIndependentUsageWindowsAndUnknownStatus() {
        let now = Date(timeIntervalSince1970: 100)
        var body: [String: SendableJSON] = ["claude_status_version": .unsigned(2), "logged_in": .bool(true),
            "source": .string("claude_auth_status"), "auth_state": .string("logged_in"),
            "browser_logged_in": .bool(true), "browser_email": .string("other@example.invalid"),
            "usage_cache": .object(["five_hour": .object(["used_percentage": .number(26), "resets_at": .unsigned(203)]),
                                    "seven_day": .object(["used_percentage": .number(55)])])]
        let status = ClaudeStatus(body: body, fetchedAt: now)
        XCTAssertTrue(status.loggedIn)
        XCTAssertNil(status.email)
        XCTAssertNil(status.browserEmail)
        XCTAssertEqual(status.visibleUsage(at: now).map(\.percent), [26])
        XCTAssertTrue(status.visibleUsage(at: now.addingTimeInterval(103)).isEmpty)
        XCTAssertTrue(status.visibleUsage(at: now.addingTimeInterval(-1)).isEmpty)
        var filtered = status
        filtered.suppressUsage(since: now)
        XCTAssertTrue(filtered.usageCache.isEmpty)
        var later = status
        later.suppressUsage(since: now.addingTimeInterval(-5 * 3600))
        XCTAssertEqual(later.usageCache.count, 1)
        body["auth_state"] = .string("unknown")
        XCTAssertNil(ClaudeStatus(body: body).login)
        body["auth_state"] = .string("logged_out")
        XCTAssertNil(ClaudeStatus(body: body).login)
        body["logged_in"] = .bool(false)
        let out = ClaudeStatus(body: body, fetchedAt: now)
        XCTAssertTrue(out.usageCache.isEmpty)
        XCTAssertEqual(out.browserEmail, "other@example.invalid")
    }

    func testLegacyStatusCannotClaimIdentity() {
        let status = ClaudeStatus(body: ["logged_in": .bool(true), "email": .string("old@example.invalid"),
                                         "plan": .string("Max"), "source": .string("claude_auth_status"),
                                         "rate_5h_pct": .number(26)])
        XCTAssertFalse(status.loggedIn)
        XCTAssertNil(status.email)
        XCTAssertNil(status.plan)
        XCTAssertNil(status.login)
        XCTAssertTrue(status.usageCache.isEmpty)
    }

    func testDecode() {
        if case .response(let id, let ok, let body)? = GuestProtocol.decode(line: Data(#"{"id":"3","ok":true,"logged_in":true,"auth_state":"logged_in","source":"claude_auth_status","claude_status_version":2,"plan":"Max 5x"}"#.utf8)) {
            XCTAssertEqual(id, "3"); XCTAssertTrue(ok)
            let s = ClaudeStatus(body: body)
            XCTAssertTrue(s.loggedIn); XCTAssertEqual(s.plan, "Max 5x")
        } else { XCTFail() }
        if case .event(.guiReady(2560, 1600))? = GuestProtocol.decode(line: Data(#"{"event":"gui_ready","width":2560,"height":1600}"#.utf8)) {} else { XCTFail() }
        for wire in [#"{"event":"browser_opened"}"#,
                     #"{"event":"oauth_url","url":"https://example.invalid/ordinary"}"#,
                     #"{"event":"oauth_url","url":"file:///x"}"#] {
            guard case .event(.browserOpened)? = GuestProtocol.decode(line: Data(wire.utf8)) else {
                return XCTFail("The event carries no URL or login information")
            }
        }
    }

    /// Older guests omit browser_logged_in. Browser state is independent of the CLI.
    func testClaudeStatusBrowserSession() throws {
        func status(_ json: String) throws -> ClaudeStatus {
            guard case .response(_, true, let body)? = GuestProtocol.decode(line: Data(json.utf8)) else {
                throw CocoaError(.coderReadCorrupt)
            }
            return ClaudeStatus(body: body)
        }
        XCTAssertFalse(try status(#"{"id":"1","ok":true,"logged_in":false}"#).browserLoggedIn)
        XCTAssertFalse(try status(#"{"id":"1","ok":true,"logged_in":true,"email":"a@example.invalid"}"#).browserLoggedIn)
        XCTAssertFalse(try status(#"{"id":"1","ok":true,"logged_in":false,"browser_logged_in":false}"#).browserLoggedIn)
        XCTAssertFalse(try status(#"{"id":"1","ok":true,"logged_in":false,"browser_logged_in":"yes"}"#).browserLoggedIn)
        let browser = try status(#"{"id":"1","ok":true,"logged_in":false,"browser_logged_in":true,"source":"claude_auth_status","claude_status_version":2,"auth_state":"logged_out"}"#)
        XCTAssertTrue(browser.browserLoggedIn)
        XCTAssertFalse(browser.loggedIn)
        XCTAssertNil(browser.email)
        XCTAssertFalse(ClaudeStatus(loggedIn: false).browserLoggedIn)
    }

    /// Issue #169: the browser account is display-only, decoded strictly and only for a browser-only session,
    /// and never feeds `loggedIn` / `email` / `plan`.
    func testClaudeStatusBrowserAccountIsStrict() throws {
        func status(_ fields: String) throws -> ClaudeStatus {
            let json = #"{"id":"1","ok":true,"source":"claude_auth_status","claude_status_version":2,"auth_state":"logged_out","# + fields + "}"
            guard case .response(_, true, let body)? = GuestProtocol.decode(line: Data(json.utf8)) else {
                throw CocoaError(.coderReadCorrupt)
            }
            return ClaudeStatus(body: body)
        }
        let live = #""logged_in":false,"browser_logged_in":true"#
        let full = try status(live + #","browser_email":"alice@example.invalid","browser_plan":"Max""#)
        XCTAssertEqual(full.browserEmail, "alice@example.invalid")
        XCTAssertEqual(full.browserPlan, "Max")
        XCTAssertFalse(full.loggedIn)
        XCTAssertNil(full.email)
        XCTAssertNil(full.plan)
        for plan in ["Free", "Pro", "Max", "Max 5x", "Max 20x", "Team", "Enterprise"] {
            XCTAssertEqual(try status(live + #","browser_plan":"\#(plan)""#).browserPlan, plan)
        }

        // Gated on a browser-only session.
        for gate in [#""logged_in":true,"browser_logged_in":true"#, #""logged_in":false,"browser_logged_in":false"#,
                     #""logged_in":false"#, #""browser_logged_in":true,"logged_in":"false""#] {
            let s = try status(gate + #","browser_email":"alice@example.invalid","browser_plan":"Max""#)
            XCTAssertNil(s.browserEmail, gate)
            XCTAssertNil(s.browserPlan, gate)
        }

        // Only JSON strings, never coerced numbers, and only values guestd itself would send.
        let invalidEmails = [
            #""browser_email":42"#, #""browser_email":true"#, #""browser_email":null"#,
            #""browser_email":["a@example.invalid"]"#, #""browser_email":"""#,
            #""browser_email":"no-at.invalid""#, #""browser_email":"a@b@example.invalid""#,
            #""browser_email":"@example.invalid""#, #""browser_email":"a@""#,
            #""browser_email":"a b@example.invalid""#, #""browser_email":"a\t@example.invalid""#,
            #""browser_email":"a\u0000@example.invalid""#, #""browser_email":"a\u0085@example.invalid""#,
            #""browser_email":"a\u3000@example.invalid""#, #""browser_email":"a\u2028@example.invalid""#,
            #""browser_email":"a\u202e@example.invalid""#, #""browser_email":"a\u2066@example.invalid""#,
            #""browser_email":"a\u061c@example.invalid""#, #""browser_email":"a\u200f@example.invalid""#,
            #""browser_email":"\#(String(repeating: "a", count: 305))@example.invalid""#,
        ]
        for field in invalidEmails {
            XCTAssertNil(try status(live + "," + field).browserEmail, field)
        }
        XCTAssertEqual(try status(live + #","browser_email":"\#(String(repeating: "a", count: 304))@example.invalid""#)
            .browserEmail?.utf8.count, 320)
        XCTAssertEqual(try status(live + #","browser_email":"ü@例え.テスト""#).browserEmail, "ü@例え.テスト")
        for plan in [#"5"#, #"true"#, #""free""#, #""max""#, #""Max 10x""#, #""Claude Pro""#, #""Pro ""#, #""""#] {
            XCTAssertNil(try status(live + #","browser_plan":"# + plan).browserPlan, plan)
        }

        // `@` is counted per Unicode scalar, as guestd does: a combining mark right after it cannot fold
        // it into one grapheme to hide a second `@`, and is otherwise an ordinary domain character.
        XCTAssertFalse(ClaudeStatus.isValidBrowserEmail("a@\u{0301}@b"))
        XCTAssertFalse(ClaudeStatus.isValidBrowserEmail("a@\u{0301}@example.invalid"))
        XCTAssertNil(try status(live + #","browser_email":"a@\u0301@b""#).browserEmail)
        XCTAssertTrue(ClaudeStatus.isValidBrowserEmail("a@\u{0301}b"))
        XCTAssertFalse(ClaudeStatus.isValidBrowserEmail("\u{0301}@b@c"))

        // Each snapshot replaces the last: an account the newer one omits is gone.
        XCTAssertEqual(full.browserEmail, "alice@example.invalid")
        let later = try status(live)
        XCTAssertNil(later.browserEmail)
        XCTAssertNil(later.browserPlan)
        XCTAssertTrue(later.browserLoggedIn)
    }

    func testLineSplitter() {
        var s = LineSplitter(maxLine: 8)
        XCTAssertEqual(s.feed(Data("ab\r\ncd".utf8)), [Data("ab".utf8)])
        XCTAssertEqual(s.feed(Data("e\n0123456789xyz\nok\n".utf8)), [Data("cde".utf8), Data("ok".utf8)])
        XCTAssertEqual(s.droppedOversized, 1)
    }
}

final class ControlProtocolTests: XCTestCase {
    func testRoundTrip() {
        let reqs: [ControlRequest] = [.list, .start(AccountID("work")!), .stop(AccountID("work")!),
                                      .attach(AccountID("cc01")!, cols: 120, rows: 36, cwd: "/Users/x/p", exec: ["claude"]),
                                      .attach(AccountID("cc01")!, cols: 80, rows: 24, cwd: nil, exec: []),
                                      .sshProxy(AccountID("work")!),
                                      .guestClipboardSet(AccountID("cc01")!, text: "clip-1234"),
                                      .guestClipboardWait(AccountID("cc01")!, timeoutMs: 8000)]
        for r in reqs { XCTAssertEqual(try ControlRequest.parse(r.line().dropLast()).get(), r) }
    }

    func testRejects() {
        XCTAssertEqual(try? ControlRequest.parse(Data(#"{"cmd":"start","account":"../etc"}"#.utf8)).get(), nil)
        if case .failure(.unknownCommand) = ControlRequest.parse(Data(#"{"cmd":"rm","account":"a"}"#.utf8)) {} else { XCTFail() }
        if case .failure(.badArgs) = ControlRequest.parse(Data(#"{"cmd":"attach","account":"a","cols":0,"rows":1}"#.utf8)) {} else { XCTFail() }
    }

    /// L2 gate's vsock clipboard probe: bounded input, digest-only output.
    func testGuestClipboardCommands() throws {
        let big = String(repeating: "x", count: ControlRequest.maxProbeClipboardBytes + 1)
        let line = try JSONSerialization.data(withJSONObject: ["cmd": "guest_clipboard_set", "account": "cc01", "text": big])
        if case .failure(.badArgs) = ControlRequest.parse(line) {} else { XCTFail("oversized probe text accepted") }
        if case .failure(.badArgs) = ControlRequest.parse(Data(#"{"cmd":"guest_clipboard_set","account":"cc01","text":""}"#.utf8)) {} else { XCTFail() }
        if case .failure(.badArgs) = ControlRequest.parse(Data(#"{"cmd":"guest_clipboard_wait","account":"cc01","timeout_ms":999999}"#.utf8)) {} else { XCTFail() }
        XCTAssertEqual(try ControlRequest.parse(Data(#"{"cmd":"guest_clipboard_wait","account":"cc01"}"#.utf8)).get(),
                       .guestClipboardWait(AccountID("cc01")!, timeoutMs: 10_000))
        XCTAssertEqual(GuestClipboardDigest.sha256Hex("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/ControlServer.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertTrue(src.contains(#"ControlResponse.ok(["sha256": GuestClipboardDigest.sha256Hex(text), "bytes": text.utf8.count])"#))
        XCTAssertFalse(src.contains(#"["text": text"#))
    }

    func testListResponse() {
        let data = ControlResponse.list([AccountSummary(id: "work", displayName: "工作", state: .pausedDisconnected)])
        let p = ControlResponse.parse(data.dropLast())!
        XCTAssertTrue(p.ok); XCTAssertEqual(p.accounts.first?.state, .pausedDisconnected)
        XCTAssertEqual(ControlResponse.parse(ControlResponse.error("x", code: "not_found").dropLast())?.code, "not_found")
    }
}

final class FolderPolicyTests: XCTestCase {
    let home = "/Users/tester"

    func testWarnings() {
        let data = "/Volumes/elsewhere/cchouse" // current instance is separate from the default root
        XCTAssertEqual(FolderPolicy.warning(for: "/Users/tester", home: home, dataRoot: data), .dataDirectory)
        XCTAssertEqual(FolderPolicy.warning(for: "/Users/tester/", home: home, dataRoot: data), .dataDirectory)
        XCTAssertEqual(FolderPolicy.warning(for: "/Users", home: home, dataRoot: data), .dataDirectory)
        XCTAssertEqual(FolderPolicy.warning(for: "/Users/tester/.ssh", home: home, dataRoot: data), .sensitive("~/.ssh"))
        XCTAssertEqual(FolderPolicy.warning(for: "/Users/tester/.aws/x", home: home, dataRoot: data), .sensitive("~/.aws"))
        XCTAssertEqual(FolderPolicy.warning(for: "/", home: home, dataRoot: data), .systemRoot)
        XCTAssertNil(FolderPolicy.warning(for: "/Users/tester/projects/demo", home: home, dataRoot: data))
        // With the default data root under ~/Library, $HOME and its ancestors are hard-blocked.
        XCTAssertEqual(FolderPolicy.warning(for: "/Users/tester", home: home, dataRoot: "/Users/tester/Library/Application Support/cchouse"), .dataDirectory)
        XCTAssertEqual(FolderPolicy.warning(for: "/Users", home: home, dataRoot: "/Users/tester/Library/Application Support/cchouse"), .dataDirectory)
        XCTAssertTrue(FolderPolicy.Warning.dataDirectory.isBlocking)
    }

    func testGeneratedShareNameReservesSuffixWithinByteLimit() {
        let maxName = String(repeating: "a", count: 64)
        let shortName = String(maxName.prefix(62))
        XCTAssertEqual(FolderPolicy.shareName(for: "/tmp/\(maxName)a", existing: []), maxName)
        let taken = [maxName] + (2...9).map { "\(shortName)-\($0)" }
        let deduplicated = FolderPolicy.shareName(for: "/tmp/\(maxName)", existing: taken)
        XCTAssertEqual(deduplicated, String(maxName.prefix(61)) + "-10")
        XCTAssertNil(FolderPolicy.validateAlias(deduplicated, existing: taken))

        let unicodePath = "/tmp/" + String(repeating: "文", count: 60) + "📁end"
        let first = FolderPolicy.shareName(for: unicodePath, existing: [])
        let second = FolderPolicy.shareName(for: unicodePath, existing: [first])
        XCTAssertNil(FolderPolicy.validateAlias(first, existing: []))
        XCTAssertNil(FolderPolicy.validateAlias(second, existing: [first]))
        XCTAssertTrue(second.hasSuffix("-2"))
    }

    func testShareNamesAndMapping() {
        XCTAssertEqual(FolderPolicy.shareName(for: "/a/demo app", existing: []), "demo-app")
        XCTAssertEqual(FolderPolicy.shareName(for: "/b/demo", existing: ["demo", "demo-2"]), "demo-3")
        let folders = [AccountConfig.SharedFolder(id: "1", hostPath: "/tmp/cchx/proj", guestMount: "/mnt/share/proj")]
        XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/proj/src", folders: folders), "/mnt/share/proj/src")
        XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/proj", folders: folders), "/mnt/share/proj")
        XCTAssertNil(FolderPolicy.guestPath(forHost: "/tmp/cchx/project2", folders: folders))
        XCTAssertEqual(FolderPolicy.display("/Users/tester/projects/a", home: home), "~/projects/a")
    }

    func testGuestPathPrefersMostSpecificNestedShareRegardlessOfOrder() {
        let parent = AccountConfig.SharedFolder(id: "1", hostPath: "/tmp/cchx/workspace", guestMount: "/home/claude/share/workspace")
        let child = AccountConfig.SharedFolder(id: "2", hostPath: "/tmp/cchx/workspace/backend", guestMount: "/home/claude/share/api")
        for folders in [[parent, child], [child, parent]] {
            XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/workspace", folders: folders), "/home/claude/share/workspace")
            XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/workspace/backend", folders: folders), "/home/claude/share/api")
            XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/workspace/backend/src/v1", folders: folders), "/home/claude/share/api/src/v1")
            XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/workspace/backend/\u{0301}sub", folders: folders), "/home/claude/share/api/\u{0301}sub")
            XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/workspace/backend-v2", folders: folders), "/home/claude/share/workspace/backend-v2")
            XCTAssertNil(FolderPolicy.guestPath(forHost: "/tmp/cchx/workspace-other", folders: folders))
        }

        // Same hostPath tie-break must be consistent at root and subdirectories (using guestMount, not full path).
        let a = AccountConfig.SharedFolder(id: "a", hostPath: "/tmp/cchx/workspace/backend", guestMount: "/home/claude/share/backend")
        let b = AccountConfig.SharedFolder(id: "b", hostPath: "/tmp/cchx/workspace/backend", guestMount: "/home/claude/share/backend-2")
        for folders in [[a, b], [b, a]] {
            XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/workspace/backend", folders: folders), "/home/claude/share/backend")
            XCTAssertEqual(FolderPolicy.guestPath(forHost: "/tmp/cchx/workspace/backend/src", folders: folders), "/home/claude/share/backend/src")
        }
    }

    func testClipboardGate() {
        let on = ClipboardPolicy.Context(syncEnabled: true, appActive: true, windowKey: true, isSelectedAccount: true, browserVisible: true)
        XCTAssertTrue(ClipboardPolicy.mayExchange(on))
        for kp in [\ClipboardPolicy.Context.syncEnabled, \.appActive, \.windowKey, \.isSelectedAccount, \.browserVisible] {
            var c = on; c[keyPath: kp] = false
            XCTAssertFalse(ClipboardPolicy.mayExchange(c))
        }
    }
}

final class FileOpsTests: XCTestCase {
    func testCloneIsIndependent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-clone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a"), b = dir.appendingPathComponent("b")
        try Data("base".utf8).write(to: a)
        try FileOps.clone(a, to: b)
        try Data("changed".utf8).write(to: b)
        XCTAssertEqual(try Data(contentsOf: a), Data("base".utf8))
        XCTAssertThrowsError(try FileOps.clone(a, to: b)) // refuses to overwrite
    }

    func testAtomicWriteMode() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("cch-\(UUID().uuidString)/s.json")
        defer { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) }
        try FileOps.writeAtomically(Data("{}".utf8), to: f, mode: 0o600)
        let mode = (try FileManager.default.attributesOfItem(atPath: f.path)[.posixPermissions] as! NSNumber).intValue
        XCTAssertEqual(mode, 0o600)
    }

    /// The storage-layout.md §2 example (no machine_id_b64) must load.
    func testContractExampleConfigDecodes() throws {
        let json = """
        {"id":"work","display_name":"工作主力","mac_address":"02:54:00:12:34:56","cpus":4,"memory_mib":4096,
         "proxy":{"mode":"single","protocol":"socks5","endpoint_label":"us-west-isp-01","keychain_ref":"cchouse.proxy.work"},
         "last_probe":{"ip":"203.0.113.42","location":"Los Angeles, US","isp":"AT&T Residential","latency_ms":148,"checked_at":"2026-12-01T18:00:00Z"},
         "shared_folders":[{"id":"proj-1","host_path":"/Users/example/projects/demo","guest_mount":"/mnt/share/demo","read_only":false}],
         "clipboard_sync":true,"created_at":"2026-12-01T18:00:00Z"}
        """
        let c = try AccountConfig.decode(Data(json.utf8))
        XCTAssertEqual(c.machineIdB64, "")
        XCTAssertEqual(c.sharedFolders.first?.shareName, "demo")
        XCTAssertEqual(c.lastProbe?.latencyMs, 148)
        let again = try AccountConfig.decode(c.encoded())
        XCTAssertEqual(again.displayName, "工作主力")
    }

    func testResetLabel() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        XCTAssertNil(Fmt.resetLabel(nil, now: now))
        XCTAssertEqual(Fmt.resetLabel("下午 3 点", now: now), "下午 3 点")
        XCTAssertEqual(Fmt.resetLabel("1799999000", now: now), "已重置")
        XCTAssertEqual(Fmt.resetLabel("1800000600", now: now), "10 分钟后重置")
        XCTAssertEqual(Fmt.resetLabel(String(now.addingTimeInterval(600).timeIntervalSince1970), now: now), "10 分钟后重置")
        XCTAssertEqual(Fmt.resetLabel("1800007500", now: now), "2 小时 5 分后重置")
        XCTAssertEqual(Fmt.resetLabel("1800172800", now: now, calendar: cal), "1月17日 16:00 重置")
    }
}
