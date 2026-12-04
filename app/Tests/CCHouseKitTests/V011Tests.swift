import CCHCore
import CryptoKit
import Darwin
import XCTest
@testable import CCHouseKit

/// Temp data root prepared like the app's (marker + base/accounts/run), without touching ~/.cchouse.
private func isolatedStore() throws -> AccountStore {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-v011-\(UUID().uuidString)")
    try DataLayout.prepare(root)
    let store = AccountStore(paths: CCHPaths(root: root))
    for d in [store.paths.baseDir, store.paths.accountsDir, store.paths.runDir] {
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    }
    return store
}

private func installBase(_ store: AccountStore, disk: String, version: String,
                         capabilities: [String] = BaseManifest.required.map(\.rawValue).sorted(), builtAt: String = "2026-11-30T08:00:00Z") throws {
    try Data(disk.utf8).write(to: store.paths.baseDisk)
    try Data("efi-\(version)".utf8).write(to: store.paths.baseEFI)
    try JSONSerialization.data(withJSONObject: ["name": "debian13-arm64", "version": version, "built_at": builtAt,
                                                "capabilities": capabilities,
                                                "disk": ["sha256": fixtureDigest(disk)], "efi": ["sha256": fixtureDigest("efi-\(version)")]] as [String: Any])
        .write(to: store.paths.baseManifest)
}

private func readString(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

// MARK: - 检查更新

final class UpdateCheckTests: XCTestCase {
    func testReleaseVersionOrdering() throws {
        func v(_ s: String) -> ReleaseVersion { ReleaseVersion(s)! }
        XCTAssertLessThan(v("0.1.0-beta"), v("0.1.0"))
        XCTAssertLessThan(v("0.1.0"), v("v0.1.1"))
        XCTAssertLessThan(v("0.1.1"), v("0.2.0-beta"))
        XCTAssertLessThan(v("0.2.0-beta"), v("0.2.0-rc.1"))
        XCTAssertLessThan(v("0.9.9"), v("0.10.0"))
        XCTAssertEqual(v("v0.1.1"), v("0.1.1.0"))
        XCTAssertNil(ReleaseVersion("latest"))
        XCTAssertNil(ReleaseVersion("v1..2"))
    }

    private func release(_ tag: String, url: String = "https://github.com/nana-fox/cchouse/releases/tag/v0.2.0") -> Data {
        try! JSONSerialization.data(withJSONObject: ["tag_name": tag, "html_url": url])
    }

    func testEvaluateNewerSameAndOlder() {
        XCTAssertEqual(UpdateChecker.evaluate(release("v0.2.0"), current: "0.1.1"),
                       .available(version: "0.2.0", page: URL(string: "https://github.com/nana-fox/cchouse/releases/tag/v0.2.0")!))
        XCTAssertEqual(UpdateChecker.evaluate(release("v0.1.1"), current: "0.1.1"), .upToDate("0.1.1"))
        XCTAssertEqual(UpdateChecker.evaluate(release("v0.1.0-beta"), current: "0.1.1"), .upToDate("0.1.0-beta"))
        if case .failed = UpdateChecker.evaluate(Data("{}".utf8), current: "0.1.1") {} else { XCTFail("garbage must fail") }
    }

    /// A release page outside this repository is never opened; the canonical page is used instead.
    func testForeignPageIsReplaced() {
        let s = UpdateChecker.evaluate(release("v9.0.0", url: "https://example.com/evil"), current: "0.1.1")
        XCTAssertEqual(s, .available(version: "9.0.0", page: URL(string: "https://github.com/nana-fox/cchouse/releases/latest")!))
        XCTAssertFalse(UpdateChecker.isOfficialPage(URL(string: "http://github.com/nana-fox/cchouse/releases")!))
        XCTAssertFalse(UpdateChecker.isOfficialPage(URL(string: "https://github.com/other/cchouse/releases")!))
    }

    func testAPIEndpointIsGitHubReleasesLatest() {
        XCTAssertEqual(UpdateChecker.latestAPI.absoluteString, "https://api.github.com/repos/nana-fox/cchouse/releases/latest")
    }
}

// MARK: - 续传

final class BaseResumeTests: XCTestCase {
    func testPersistsPrivatelyAndMatchesOnlySameSource() throws {
        let store = try isolatedStore()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let runDir = store.paths.runDir
        let sha = String(repeating: "ab", count: 32)
        let resumeData = try PropertyListSerialization.data(fromPropertyList: ["NSURLSessionResumeBytesReceived": 123_456_789],
                                                            format: .binary, options: 0)
        // The offset comes from URLSession's progress callbacks (#62), never parsed out of resumeData.
        let point = BaseResume(url: "https://example.com/base.tar.zst", expectedSHA256: sha, resumeData: resumeData,
                               receivedBytes: 123_456_789)
        try point.save(runDir: runDir)
        var st = stat()
        XCTAssertEqual(stat(BaseResume.file(runDir: runDir).path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let loaded = try XCTUnwrap(BaseResume.load(runDir: runDir))
        XCTAssertEqual(loaded, point)
        XCTAssertEqual(loaded.receivedBytes, 123_456_789)

        XCTAssertTrue(loaded.matches(url: " https://example.com/base.tar.zst\n", expectedSHA256: sha))
        XCTAssertFalse(loaded.matches(url: "https://example.com/other.tar.zst", expectedSHA256: sha))
        XCTAssertFalse(loaded.matches(url: "https://example.com/base.tar.zst", expectedSHA256: nil)) // hash changed → start over

        // Not swept as an install leftover (only base-staging-* / base-download-* are).
        BaseInstaller.cleanLeftovers(runDir: runDir)
        XCTAssertNotNil(BaseResume.load(runDir: runDir))
        BaseResume.clear(runDir: runDir)
        XCTAssertNil(BaseResume.load(runDir: runDir))
    }
}

// MARK: - 脱敏

final class RedactorTests: XCTestCase {
    func testScrubsCredentialsAndPublicAddresses() {
        let r = Redactor(literals: ["/Users/example", "example"])
        let input = """
        node vless://11111111-2222-4333-8444-555555555555@203.0.113.10:443?security=reality&pbk=QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo&sid=0a1b#n
        mail someone@example.com home /Users/example/Projects/x and /Users/alice/y
        exit 198.51.100.23 gw 192.168.1.1 lan 10.98.0.2/24 mask 255.255.255.0 cgnat 100.72.1.2 lo 127.0.0.1
        v6 2001:db8::8a2e:370:7334 lo ::1 at 12:30:45 sha \(String(repeating: "0f", count: 32))
        password=hunter2-secret token: QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5
        https://user:pass@example.net/path
        """
        let out = r.redact(input)
        for leak in ["vless://", "11111111-2222", "203.0.113.10", "QUJDREVG", "someone@example.com", "example",
                     "/Users/alice", "198.51.100.23", "2001:db8", "hunter2", "user:pass"] {
            XCTAssertFalse(out.contains(leak), "leaked \(leak) in:\n\(out)")
        }
        for kept in ["192.168.1.1", "10.98.0.2/24", "255.255.255.0", "100.72.1.2", "127.0.0.1", "::1", "12:30:45",
                     String(repeating: "0f", count: 32), "/Users/<user>"] {
            XCTAssertTrue(out.contains(kept), "lost \(kept) in:\n\(out)")
        }
    }

    func testVersionStringsAreNotAddresses() {
        XCTAssertEqual(Redactor().redact("base 13.20261130.0800 macOS 15.1.0"), "base 13.20261130.0800 macOS 15.1.0")
    }
}

// MARK: - 诊断包：零泄露回归

final class DiagnosticsExportTests: XCTestCase {
    /// Synthetic credentials planted everywhere an account keeps state; the exported zip must contain none of them.
    func testExportedZipLeaksNothing() throws {
        let store = try isolatedStore()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("cch-diag-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: store.paths.root); try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try installBase(store, disk: "disk", version: "13.20261130.0800")
        // Extra / malformed manifest fields must not survive the allow-list.
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: store.paths.baseManifest)) as? [String: Any])
        manifest["builder"] = "/Users/example/build on 192.168.77.1 pw=Zq9x"
        manifest["claude_code_version"] = "2.0.0 (example-user)"
        manifest["capabilities"] = ["share_bind", "netmode_dhcp", "display_scale", "/Users/example", "gw 192.168.77.1"]
        manifest["release_policy"] = ["requires_reset": false, "note": "Zq9x"]
        try JSONSerialization.data(withJSONObject: manifest).write(to: store.paths.baseManifest)

        let uuid = "9f1c2d3e-4b5a-4c6d-8e7f-0a1b2c3d4e5f"
        let password = "Synth3tic-Passw0rd-XYZ"
        let pbk = "c3ludGhldGljLXB1YmxpYy1rZXktZm9yLXRlc3Rz"
        let nodeHost = "203.0.113.77"
        let exitIP = "198.51.100.42"
        let email = "tester@example.com"
        let link = "vless://\(uuid)@\(nodeHost):8443?security=reality&pbk=\(pbk)&sid=ab12#synthetic"
        let ssLink = "ss://YWVzLTI1Ni1nY206\(password)@\(nodeHost):8388#x"

        let id = AccountID("cc01")!
        try FileManager.default.createDirectory(at: store.paths.logsDir(id), withIntermediateDirectories: true)
        // The secret lives where the app keeps it (file store), and must never be read.
        let secrets = FileSecretStore(root: store.paths.root)
        try secrets.save(ProxySecret(exit: link), for: id)
        let config = AccountConfig(
            id: id, displayName: "personal-\(email)", macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 3072,
            network: .fixedNode,
            proxy: .init(mode: "single", proto: "vless", endpointLabel: "VLESS · \(nodeHost):8443", keychainRef: "cchouse.proxy.cc01"),
            lastProbe: .init(ip: exitIP, location: "Synthetic City", isp: "Synthetic ISP", latencyMs: 88, checkedAt: Date()),
            sharedFolders: [.init(id: "f1", hostPath: "/Users/example/secret-project", guestMount: "/home/claude/share/secret-project")],
            machineIdB64: "AAAA", guestCapabilities: [.shareBind, .netmodeDHCP], baseVersion: "13.20261130.0800")
        try store.save(config)
        try Data("2026-12-01T00:00:00Z xray: 连接上游失败\n2026-12-01T00:00:01Z xray: 已退出 (status 23)\n2026-12-01T00:00:02Z xray: \(password)\nleaked \(link) \(password)\n".utf8)
            .write(to: store.paths.logsDir(id).appendingPathComponent("xray.log"))
        try Data("console \(link) \(password) \(email)\n".utf8).write(to: store.paths.logsDir(id).appendingPathComponent("console.log"))

        var exporter = DiagnosticsExporter(
            paths: store.paths,
            accounts: [.init(config: config, vmState: "running", netConnected: false,
                             lastError: "出口 IP 已变化（\(exitIP) → 192.0.2.9）\(ssLink) /Users/example/secret-project 网关 192.168.77.1 pw=Zq9x",
                             claudeLoggedIn: true, claudePlan: "Claude Max · example-user's Workspace",
                             upgradeAvailable: false)],
            secretStore: .file, appVersion: "0.1.1", appBuild: "2",
            screens: [(2, CGSize(width: 1512, height: 982))])
        exporter.redactor = Redactor(literals: ["/Users/example", "example-user"])
        exporter.routingTable = { "default            \(exitIP)        UGScg          en0\ndefault  192.168.77.1  UGScIg  en1\n10.0.0/8  link#20  UCS  utun3\n" }
        let zip = work.appendingPathComponent("diag.zip")
        try exporter.export(to: zip)

        let out = work.appendingPathComponent("unzipped")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, out.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        var blob = Data()
        var names: [String] = []
        let e = FileManager.default.enumerator(at: out, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let f as URL in e where (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            names.append(f.resolvingSymlinksInPath().path.replacingOccurrences(of: out.resolvingSymlinksInPath().path + "/", with: ""))
            blob.append(try Data(contentsOf: f))
        }
        let text = String(decoding: blob, as: UTF8.self)
        XCTAssertTrue(names.contains("cchouse-diagnostics/summary.json"), "\(names)")
        XCTAssertTrue(names.contains("cchouse-diagnostics/accounts.json"))
        XCTAssertTrue(names.contains("cchouse-diagnostics/base-manifest.json"))
        XCTAssertTrue(names.contains("cchouse-diagnostics/routing.txt"))
        XCTAssertTrue(names.contains("cchouse-diagnostics/logs/account-1-xray.log"))
        XCTAssertFalse(names.contains { $0.contains("secrets") || $0.contains("console") || $0.contains("config.json") }, "\(names)")

        for needle in [uuid, password, pbk, nodeHost, exitIP, "192.0.2.9", email, "vless://", "ss://", "YWVzLTI1Ni1nY206",
                       "example-user", "secret-project", "Synthetic City", "Synthetic ISP", "personal-", "02:11:22:33:44:55",
                       "cchouse.proxy.cc01", "192.168.77.1", "Zq9x", "/Users/", "Workspace", "2.0.0", "builder", "\"note\""] {
            XCTAssertEqual(text.components(separatedBy: needle).count - 1, 0, "diagnostics leaked \(needle)")
        }
        // Useful facts survive.
        XCTAssertTrue(text.contains("连接上游失败"))
        XCTAssertTrue(text.contains("已退出 (status 23)"))
        XCTAssertTrue(text.contains("已丢弃 2 行"))
        XCTAssertTrue(text.contains("13.20261130.0800"))
        XCTAssertTrue(text.contains("\"network_mode\" : \"fixed_node\""))
        XCTAssertTrue(text.contains("\"last_error_code\" : \"exit_ip_changed\""), text)
        XCTAssertTrue(text.contains("\"claude_plan\" : \"max\""))
        XCTAssertTrue(text.contains("\"requires_reset\" : false"))
        XCTAssertTrue(text.contains("display_scale"))
        XCTAssertTrue(text.contains("default dev en1 (gateway: private)"))
        XCTAssertTrue(text.contains("default dev en0 (gateway: public)"))
        XCTAssertTrue(text.contains("utun 接口数：1"))
    }
}

// MARK: - 1x / 2x, display_scale

final class DisplayScaleTests: XCTestCase {
    func testPhysicalPixelsFollowScale() {
        XCTAssertEqual(DisplayMetrics.pixels(points: CGSize(width: 1920, height: 1080), scale: 1), CGSize(width: 1920, height: 1080))
        XCTAssertEqual(DisplayMetrics.pixels(points: CGSize(width: 1512, height: 982), scale: 2), CGSize(width: 3024, height: 1964))
        XCTAssertEqual(DisplayMetrics.pixels(points: CGSize(width: 800, height: 500), scale: 1), CGSize(width: 1024, height: 640)) // floor
    }

    func testDisplayScaleOp() throws {
        let line = try GuestProtocol.Request.displayScale(1).line(id: "4")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
        XCTAssertEqual(obj["op"] as? String, "display_scale")
        XCTAssertEqual(obj["scale"] as? Int, 1)
        XCTAssertNil(GuestProtocol.Request.displayScale(2).validate())
        XCTAssertNotNil(GuestProtocol.Request.displayScale(3).validate())
    }
}

// MARK: - 网络切换

final class NetworkChangeFilterTests: XCTestCase {
    func testClassifiesPathChangesAfterBaseline() {
        var f = NetworkChangeFilter()
        typealias S = NetworkChangeFilter.Signature
        XCTAssertEqual(f.transition(to: S(satisfied: true, interfaces: ["en0"])), .unchanged)
        XCTAssertEqual(f.transition(to: S(satisfied: true, interfaces: ["en0"])), .unchanged)
        XCTAssertEqual(f.transition(to: S(satisfied: true, interfaces: ["en7"])), .switched)
        XCTAssertEqual(f.transition(to: S(satisfied: false, interfaces: [])), .lost)
        XCTAssertEqual(f.transition(to: S(satisfied: false, interfaces: [])), .unchanged)
        XCTAssertEqual(f.transition(to: S(satisfied: true, interfaces: ["en7"])), .restored)
        XCTAssertEqual(f.transition(to: S(satisfied: true, interfaces: ["en7", "en0"])), .switched)
    }

    @MainActor
    func testInvalidatesSynchronouslyOnSwitchAndLoss() async {
        typealias S = NetworkChangeFilter.Signature
        let wifi = S(satisfied: true, interfaces: ["en0"])
        let wired = S(satisfied: true, interfaces: ["en7"])
        let offline = S(satisfied: false, interfaces: [])
        var invalidated: [S] = []
        var recovered: [S] = []
        let watcher = HostNetworkWatcher(debounce: 0.02, pathActions: .init(
            invalidate: { invalidated.append($0) }, recover: { recovered.append($0) }
        ))
        defer { watcher.stop() }

        watcher.observe(wifi)
        watcher.observe(wifi)
        XCTAssertTrue(invalidated.isEmpty)
        watcher.observe(wired)
        XCTAssertEqual(invalidated, [wired])
        watcher.observe(wired)
        watcher.observe(offline)
        watcher.observe(offline)
        XCTAssertEqual(invalidated, [wired, offline])
        XCTAssertTrue(recovered.isEmpty)
    }

    @MainActor
    func testReorderedInterfacesAndGatewaysDoNotInvalidateOrRecover() async {
        let recovery = expectation(description: "interface and gateway order do not schedule recovery")
        recovery.isInverted = true
        var invalidated = false
        let watcher = HostNetworkWatcher(debounce: 0.02, pathActions: .init(
            invalidate: { _ in invalidated = true }, recover: { _ in recovery.fulfill() }
        ))
        defer { watcher.stop() }

        let wifi = NetworkChangeFilter.Signature(satisfied: true, interfaces: ["en0", "en7"], gateways: [
            .hostPort(host: "192.0.2.1", port: .any), .hostPort(host: "2001:db8::1", port: .any),
        ])
        watcher.observe(wifi)
        watcher.observe(.init(satisfied: true, interfaces: ["en7", "en0"], gateways: [
            .hostPort(host: "2001:db8::1", port: .any), .hostPort(host: "192.0.2.1", port: .any),
        ]))
        XCTAssertFalse(invalidated)
        await fulfillment(of: [recovery], timeout: 0.15)
    }

    @MainActor
    func testStopIgnoresQueuedObservationsAndRecovery() async {
        typealias S = NetworkChangeFilter.Signature
        let wired = S(satisfied: true, interfaces: ["en7"])
        let wifi = S(satisfied: true, interfaces: ["en0"])
        let recovery = expectation(description: "stopped watcher does not recover")
        recovery.isInverted = true
        let observed = expectation(description: "queued observations reached the watcher")
        var invalidated: [S] = []
        let watcher = HostNetworkWatcher(debounce: 0.02, pathActions: .init(
            invalidate: { invalidated.append($0) }, recover: { _ in recovery.fulfill() }
        ))

        watcher.observe(wifi)
        watcher.observe(wired)
        DispatchQueue.main.async {
            watcher.observe(.init(satisfied: false, interfaces: []))
            watcher.observe(wifi)
            observed.fulfill()
        }
        watcher.stop()

        await fulfillment(of: [observed, recovery], timeout: 0.15)
        XCTAssertEqual(invalidated, [wired])
    }

    @MainActor
    func testLossCancelsPendingPathRecovery() async {
        let recovery = expectation(description: "offline path is not recovered")
        recovery.isInverted = true
        let watcher = HostNetworkWatcher(debounce: 0.02, pathActions: .init(
            invalidate: { _ in }, recover: { _ in recovery.fulfill() }
        ))
        defer { watcher.stop() }

        watcher.observe(.init(satisfied: true, interfaces: ["en0"]))
        watcher.observe(.init(satisfied: true, interfaces: ["en7"]))
        watcher.observe(.init(satisfied: false, interfaces: []))
        await fulfillment(of: [recovery], timeout: 0.15)
    }

    @MainActor
    func testRecoveryUsesOnlyTheLastUsableSignature() async {
        typealias S = NetworkChangeFilter.Signature
        let wired = S(satisfied: true, interfaces: ["en7"])
        let wifi = S(satisfied: true, interfaces: ["en0"])
        var invalidated: [S] = []
        var recovered: [S] = []
        let recovery = expectation(description: "last usable path is recovered once")
        recovery.assertForOverFulfill = true
        let watcher = HostNetworkWatcher(debounce: 0.02, pathActions: .init(
            invalidate: { invalidated.append($0) }, recover: {
                recovered.append($0)
                recovery.fulfill()
            }
        ))
        defer { watcher.stop() }
        watcher.observe(.init(satisfied: false, interfaces: []))
        watcher.observe(wired)
        XCTAssertTrue(invalidated.isEmpty)
        watcher.observe(wifi)
        watcher.observe(wifi)
        XCTAssertEqual(invalidated, [wifi])
        XCTAssertTrue(recovered.isEmpty)
        await fulfillment(of: [recovery], timeout: 1)
        XCTAssertEqual(recovered, [wifi])
    }
}

@MainActor
final class RuntimeNetworkEntryTests: XCTestCase {
    private let switched = NetworkChangeFilter.Signature(satisfied: true, interfaces: ["en7"])
    private let lost = NetworkChangeFilter.Signature(satisfied: false, interfaces: [])

    private func fixture() throws -> (AccountRuntime, NetGate, AccountStore, UUID) {
        let store = try isolatedStore()
        let config = AccountConfig(id: AccountID("runtime-net")!, displayName: "Runtime test",
                                   macAddress: "02:00:00:00:00:01", cpus: 2, memoryMiB: 2048,
                                   network: .fixedNode, proxy: nil, createdAt: Date(), machineIdB64: "AAAA")
        let gate = NetGate()
        let runtime = AccountRuntime(config: config, store: store, netGate: gate)
        let instance = runtime.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        return (runtime, gate, store, instance)
    }

    private func clean(_ runtime: AccountRuntime, _ store: AccountStore) {
        runtime.teardown(error: nil)
        try? FileManager.default.removeItem(at: store.paths.root)
    }

    func testShortConnectionPreservesBackoff() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { clean(runtime, store) }
        runtime.gatewayDidArm(4, generation: gate.current)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 4, instance: instance)
        XCTAssertEqual(runtime.retryCount, 1)

        runtime.gatewayDidArm(8, generation: gate.current)
        runtime.gatewayStateChanged(.connected, epoch: 8, instance: instance)
        XCTAssertTrue(runtime.netConnected)
        XCTAssertEqual(runtime.retryCount, 1)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 8, instance: instance)
        XCTAssertEqual(runtime.retryCount, 2)

        let start = ContinuousClock.now
        runtime.gatewayDidArm(12, generation: gate.current)
        runtime.gatewayStateChanged(.connected, epoch: 12, instance: instance)
        runtime.finishReconnectStabilityCheck(epoch: 8, generation: gate.current, now: start + .seconds(31))
        runtime.finishReconnectStabilityCheck(epoch: 12, generation: gate.current, now: start + .seconds(29))
        XCTAssertEqual(runtime.retryCount, 2)
        runtime.finishReconnectStabilityCheck(epoch: 12, generation: gate.current, now: .now + .seconds(30))
        XCTAssertEqual(runtime.retryCount, 0)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 12, instance: instance)
        XCTAssertEqual(runtime.retryCount, 1)
    }

    func testOldGatewayEpochCannotPublishConnectivity() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { clean(runtime, store) }
        runtime.gatewayStateChanged(.connected, epoch: 8, instance: instance)
        XCTAssertFalse(runtime.netConnected, "Early callback waits for arming to be acknowledged")
        runtime.gatewayDidArm(8, generation: gate.current)
        XCTAssertTrue(runtime.netConnected)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 4, instance: instance)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 8, instance: UUID())
        XCTAssertTrue(runtime.netConnected)
        runtime.gatewayDidArm(12, generation: gate.current)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 12, instance: instance)
        runtime.gatewayStateChanged(.connected, epoch: 8, instance: instance)
        XCTAssertFalse(runtime.netConnected)
    }

    func testHostRevocationPrecedesMissingCredentialsAndIsIdempotent() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { clean(runtime, store) }
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        let armed = gate.current
        runtime.gatewayDidArm(4, generation: armed)
        runtime.gatewayStateChanged(.connected, epoch: 4, instance: instance)
        XCTAssertTrue(runtime.netConnected)

        runtime.hostNetworkInvalidated(switched)
        XCTAssertFalse(runtime.netConnected)
        XCTAssertNil(runtime.lastError, "credential read happened in invalidation")
        XCTAssertNotEqual(gate.current, armed)
        XCTAssertThrowsError(try gate.admit(armed))
        let revoked = gate.current
        runtime.hostNetworkInvalidated(switched)
        XCTAssertEqual(gate.current, revoked)
        runtime.hostNetworkRecovered()
        XCTAssertTrue(runtime.lastError?.contains("没有找到该账号的节点信息") == true)
        XCTAssertFalse(runtime.netConnected)
    }

    func testSameInterfaceRouteUpdateRevokesRuntime() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { clean(runtime, store) }
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        let armed = gate.current
        runtime.gatewayDidArm(4, generation: armed)
        runtime.gatewayStateChanged(.connected, epoch: 4, instance: instance)
        let watcher = HostNetworkWatcher(pathActions: .init(
            invalidate: { runtime.hostNetworkInvalidated($0) },
            recover: { _ in runtime.hostNetworkRecovered() }
        ))
        defer { watcher.stop() }

        let first = NetworkChangeFilter.Signature(satisfied: true, interfaces: ["en0"],
                                                  gateways: [.hostPort(host: "192.0.2.1", port: .any)])
        let second = NetworkChangeFilter.Signature(satisfied: true, interfaces: ["en0"],
                                                   gateways: [.hostPort(host: "192.0.2.2", port: .any)])
        watcher.observe(first)
        XCTAssertTrue(runtime.netConnected, "The first observation only establishes the baseline")
        watcher.observe(first)
        XCTAssertTrue(runtime.netConnected, "An unrelated path update must keep the original gateway armed")
        watcher.observe(second)
        XCTAssertFalse(runtime.netConnected, "A same-interface route update must revoke immediately")
        XCTAssertNotEqual(gate.current, armed, "The old arming generation must be revoked")
    }

    func testHostRecoveryRespectsExitConfirmationAndShutdown() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { clean(runtime, store) }
        runtime.requireExitConfirmation(expected: "192.0.2.1", observed: "192.0.2.2")
        let held = try XCTUnwrap(runtime.lastError)
        runtime.hostNetworkInvalidated(switched)
        runtime.hostNetworkRecovered()
        XCTAssertEqual(runtime.lastError, held)
        XCTAssertFalse(runtime.netConnected)

        runtime.hostNetworkInvalidated(switched)
        let old = gate.current
        runtime.closeAdmission()
        let closed = gate.current
        runtime.hostNetworkRecovered()
        runtime.gatewayDidArm(4, generation: old)
        runtime.gatewayStateChanged(.connected, epoch: 4, instance: instance)
        XCTAssertEqual(gate.current, closed)
        XCTAssertFalse(gate.acceptsTraffic)
        XCTAssertFalse(runtime.netConnected)
    }

    func testWatcherLossCancelsRuntimeRecovery() async throws {
        let (runtime, gate, store, _) = try fixture()
        defer { clean(runtime, store) }
        let recovery = expectation(description: "offline watcher must not resume the account")
        recovery.isInverted = true
        let watcher = HostNetworkWatcher(debounce: 0.02, pathActions: .init(
            invalidate: { runtime.hostNetworkInvalidated($0) }, recover: { _ in
                runtime.hostNetworkRecovered()
                recovery.fulfill()
            }
        ))
        defer { watcher.stop() }
        watcher.observe(.init(satisfied: true, interfaces: ["en0"]))
        let armed = gate.current
        watcher.observe(.init(satisfied: true, interfaces: ["en7"]))
        // A VM still starting may already have scheduled an arm.
        XCTAssertNotEqual(gate.current, armed)
        let revoked = gate.current
        watcher.observe(.init(satisfied: false, interfaces: []))
        XCTAssertEqual(gate.current, revoked)
        await fulfillment(of: [recovery], timeout: 0.15)
        XCTAssertNil(runtime.lastError)
    }

    func testManualRetryDuringUsableHostDebounceReachesNodeSelection() throws {
        let (runtime, _, store, _) = try fixture()
        defer { clean(runtime, store) }
        try store.secrets.save(.init(exit: "socks5://192.0.2.1:1080"), for: runtime.id)
        runtime.hostNetworkInvalidated(switched)
        runtime.reconnectNow()
        XCTAssertEqual(runtime.retryCount, 1)
    }

    func testWatcherRestorationAllowsManualRetryBeforeAutomaticRecovery() throws {
        let (runtime, _, store, instance) = try fixture()
        defer { clean(runtime, store) }
        try persistOriginalNode(runtime, store: store)
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        var recovered = false
        let watcher = HostNetworkWatcher(pathActions: .init(
            invalidate: { runtime.hostNetworkInvalidated($0) },
            restored: { runtime.hostNetworkRestored($0) },
            recover: { _ in
                recovered = true
                runtime.hostNetworkRecovered()
            }
        ))
        defer { watcher.stop() }
        watcher.observe(.init(satisfied: true, interfaces: ["en0"]))
        watcher.observe(lost)
        runtime.reconnectNow()
        XCTAssertEqual(runtime.retryCount, 0)
        XCTAssertTrue(runtime.lastError?.contains("本机网络未恢复") == true)

        watcher.observe(switched)
        XCTAssertFalse(recovered)
        runtime.reconnectNow()
        XCTAssertEqual(runtime.retryCount, 1)
    }

    private func persistOriginalNode(_ runtime: AccountRuntime, store: AccountStore) throws {
        let original = ProxySecret(exit: "socks5://198.51.100.2:1080")
        var stored = runtime.config
        stored.proxy = AccountStore.proxyBlock(id: runtime.id, node: try NodeURI.parse(original.exit).get(), secret: original)
        try store.save(stored)
        try store.secrets.save(original, for: runtime.id)
    }

    func testNodeBindingDuringUsableHostDebounceAllowsRearming() throws {
        let (runtime, _, store, instance) = try fixture()
        defer { clean(runtime, store) }
        try persistOriginalNode(runtime, store: store)
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        runtime.hostNetworkInvalidated(switched)
        try runtime.applyNewNode(secret: secret, node: try NodeURI.parse(secret.exit).get(), probe: nil)
        XCTAssertEqual(try store.secrets.load(runtime.id), secret)
        XCTAssertEqual(runtime.networkRetrySecret(userInitiated: false), secret)
    }

    func testLossDuringDebounceBlocksRetryAndDefersCommittedNode() throws {
        let (runtime, gate, store, instance) = try fixture()
        defer { clean(runtime, store) }
        try persistOriginalNode(runtime, store: store)
        runtime.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        runtime.hostNetworkInvalidated(switched)
        let revoked = gate.current
        runtime.hostNetworkInvalidated(lost)
        runtime.reconnectNow()
        XCTAssertEqual(gate.current, revoked)
        XCTAssertEqual(runtime.retryCount, 0)
        XCTAssertTrue(runtime.lastError?.contains("本机网络未恢复") == true)

        let replacement = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try runtime.applyNewNode(secret: replacement, node: try NodeURI.parse(replacement.exit).get(), probe: nil)
        XCTAssertEqual(try store.secrets.load(runtime.id), replacement)
        XCTAssertTrue(runtime.lastError?.contains("节点已保存") == true)
        XCTAssertNil(runtime.networkRetrySecret(userInitiated: false))
        runtime.hostNetworkRecovered()
        XCTAssertEqual(runtime.networkRetrySecret(userInitiated: false), replacement)
    }
}

// MARK: - 升级环境（保留登录态）

final class UpgradePolicyTests: XCTestCase {
    private func account(caps: Set<GuestCapability>, baseVersion: String?, created: Date) -> AccountConfig {
        AccountConfig(id: AccountID("cc01")!, displayName: "x", macAddress: "02:00:00:00:00:01", cpus: 2, memoryMiB: 2048,
                      network: .offline, proxy: nil, createdAt: created, machineIdB64: "AAAA",
                      guestCapabilities: caps, baseVersion: baseVersion)
    }

    func testWhenUpgradeIsOffered() {
        let all: Set<GuestCapability> = [.shareBind, .netmodeDHCP, .displayScale]
        let built = ISO8601DateFormatter().date(from: "2026-11-30T08:00:00Z")!
        let base = BaseUpgradePolicy.Base(version: "13.20261130.0800", builtAt: built, capabilities: all)
        // Capabilities the disk lacks.
        XCTAssertTrue(BaseUpgradePolicy.isAvailable(account: account(caps: [], baseVersion: nil, created: Date()), base: base))
        // Known versions: numeric comparison.
        XCTAssertTrue(BaseUpgradePolicy.isAvailable(account: account(caps: all, baseVersion: "13.20261001.1200", created: Date()), base: base))
        XCTAssertFalse(BaseUpgradePolicy.isAvailable(account: account(caps: all, baseVersion: "13.20261130.0800", created: .distantPast), base: base))
        // Pre-v0.1.1 account (no base_version): base built after the account was created.
        XCTAssertTrue(BaseUpgradePolicy.isAvailable(account: account(caps: all, baseVersion: nil, created: built.addingTimeInterval(-86400)), base: base))
        XCTAssertFalse(BaseUpgradePolicy.isAvailable(account: account(caps: all, baseVersion: nil, created: built.addingTimeInterval(60)), base: base))
        // Unknown base version: no offer.
        XCTAssertFalse(BaseUpgradePolicy.isAvailable(account: account(caps: all, baseVersion: "1", created: .distantPast),
                                                     base: .init(version: nil, builtAt: nil, capabilities: all)))
    }

    func testBaseVersionRoundTripsAndIsOptional() throws {
        let c = account(caps: [.shareBind], baseVersion: "13.20261130.0800", created: Date(timeIntervalSince1970: 0))
        let back = try AccountConfig.decode(c.encoded())
        XCTAssertEqual(back.baseVersion, "13.20261130.0800")
        var old = c; old.baseVersion = nil
        let json = String(decoding: try old.encoded(), as: UTF8.self)
        XCTAssertFalse(json.contains("base_version"))
        XCTAssertNil(try AccountConfig.decode(old.encoded()).baseVersion)
    }
}

private func fixtureDigest(_ bytes: String) -> String {
    SHA256.hash(data: Data(bytes.utf8)).map { String(format: "%02x", $0) }.joined()
}

final class UpgradeStoreTests: XCTestCase {
    private let id = AccountID("cc01")!

    private func seeded() throws -> AccountStore {
        let store = try isolatedStore()
        try installBase(store, disk: "old-disk", version: "13.20261001.1200")
        _ = try store.create(id: id, displayName: "x", tier: .light, network: .offline, node: nil, secret: nil, probe: nil)
        try Data("old-disk+login".utf8).write(to: store.paths.disk(id)) // the account's own changes
        try installBase(store, disk: "new-disk", version: "13.20261130.0800")
        return store
    }

    func testBeginThenCommitKeepsNewDisk() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        XCTAssertEqual(try store.load(id).baseVersion, "13.20261001.1200")
        let c = try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        XCTAssertEqual(c.baseVersion, "13.20261130.0800")
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
        XCTAssertEqual(readString(store.upgradeOld(id).appendingPathComponent("disk.raw")), "old-disk+login")
        XCTAssertThrowsError(try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))) // one at a time
        try store.commitUpgrade(id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeOld(id).path))
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
        XCTAssertEqual(try store.load(id).baseVersion, "13.20261130.0800")
    }

    func testUpgradeRollbackKeepsBackupAcrossConfigFailure() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        let config = store.paths.configFile(id)
        // The current config remains readable, but even an atomic replacement must fail.
        XCTAssertEqual(chflags(config.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(config.path, 0) }
        XCTAssertThrowsError(try store.rollbackUpgrade(id))
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertEqual(readString(store.upgradeOld(id).appendingPathComponent("disk.raw")), "old-disk+login")
        XCTAssertEqual(chflags(config.path, 0), 0)
        XCTAssertEqual(AccountStore(paths: store.paths).recoverInterruptedUpgrades().rolledBack, [id])
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertEqual(try store.load(id).baseVersion, "13.20261001.1200")
    }

    func testResetConfigSaveFailureAndRelaunchKeepOriginal() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let config = store.paths.configFile(id)
        let before = try Data(contentsOf: config)
        let beforeEFI = try Data(contentsOf: store.paths.efi(id))
        let fm = FileManager.default
        XCTAssertThrowsError(try store.reset(id) { checkpoint in
            if checkpoint == .beforeConfig {
                try fm.removeItem(at: config)
                try fm.createDirectory(at: config, withIntermediateDirectories: false)
            }
        })
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertEqual(try Data(contentsOf: store.paths.efi(id)), beforeEFI)
        XCTAssertTrue(store.resetPending(id))
        try fm.removeItem(at: config)
        let relaunched = AccountStore(paths: store.paths)
        XCTAssertEqual(relaunched.recoverInterruptedUpgrades().resetRecovered, [id])
        var restored = try AccountConfig.decode(before)
        restored.generation += 2
        XCTAssertEqual(try AccountConfig.decode(Data(contentsOf: config)), restored)
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertFalse(relaunched.resetPending(id))
    }

    func testResetPreparedCrashRollsBackConfigWithoutInstallingDisks() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let configPath = store.paths.configFile(id)
        let before = try Data(contentsOf: configPath)
        let journal = store.resetJournal(id)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try before.write(to: journal.appendingPathComponent("config.json"))
        try Data("prepared".utf8).write(to: journal.appendingPathComponent("state"))
        var config = try AccountConfig.decode(before)
        config.baseVersion = "13.20261130.0800"
        try config.encoded().write(to: configPath)
        XCTAssertThrowsError(try store.load(id))
        XCTAssertEqual(AccountStore(paths: store.paths).recoverInterruptedUpgrades().resetRecovered, [id])
        XCTAssertEqual(try Data(contentsOf: configPath), before)
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
    }

    func testResetCrashBetweenDiskAndEFIRenamesRollsForwardAfterRelaunch() throws {
        enum Interrupted: Error { case synthetic }
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let oldEFI = try Data(contentsOf: store.paths.efi(id))
        XCTAssertThrowsError(try store.reset(id) { checkpoint in
            if checkpoint == .afterDisk { throw Interrupted.synthetic }
        })
        let journal = store.resetJournal(id)
        XCTAssertEqual(readString(journal.appendingPathComponent("old-disk.raw")), "old-disk+login")
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
        XCTAssertEqual(try Data(contentsOf: store.paths.efi(id)), oldEFI)
        XCTAssertThrowsError(try store.load(id))
        let relaunched = AccountStore(paths: store.paths)
        XCTAssertEqual(relaunched.recoverInterruptedUpgrades().resetRecovered, [id])
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
        XCTAssertEqual(readString(store.paths.efi(id)), "efi-13.20261130.0800")
        XCTAssertEqual(try relaunched.load(id).baseVersion, "13.20261130.0800")
        XCTAssertFalse(relaunched.resetPending(id))
        XCTAssertTrue(relaunched.recoverInterruptedUpgrades().resetRecovered.isEmpty)
    }

    func testUpgradeRollbackCanRetryAfterOnlyTheDiskWasRestored() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        let backup = store.upgradeOld(id)
        let efi = store.paths.efi(id)
        // The raw replacement succeeds, then the EFI rename fails while both backups still exist.
        try FileManager.default.removeItem(at: efi)
        try FileManager.default.createDirectory(at: efi, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.rollbackUpgrade(id))
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertEqual(readString(backup.appendingPathComponent("disk.raw")), "old-disk+login")
        XCTAssertEqual(readString(backup.appendingPathComponent("efi.nvram")), "efi-13.20261001.1200")
        XCTAssertThrowsError(try store.load(id))
        try FileManager.default.removeItem(at: efi)
        XCTAssertEqual(AccountStore(paths: store.paths).recoverInterruptedUpgrades().rolledBack, [id])
        XCTAssertEqual(try store.load(id).baseVersion, "13.20261001.1200")
        XCTAssertEqual(readString(efi), "efi-13.20261001.1200")
    }

    func testUpgradeRelaunchRestoresDiskMovedUnderSwappingMarker() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let old = store.upgradeOld(id)
        let fm = FileManager.default
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        try fm.copyItem(at: store.paths.configFile(id), to: old.appendingPathComponent("config.json"))
        try Data("swapping\n".utf8).write(to: old.appendingPathComponent("state"))
        try fm.moveItem(at: store.paths.disk(id), to: old.appendingPathComponent("disk.raw"))
        XCTAssertEqual(AccountStore(paths: store.paths).recoverInterruptedUpgrades().rolledBack, [id])
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertEqual(try store.load(id).baseVersion, "13.20261001.1200")
    }

    func testInterruptedLegacyResetRestoresOldDiskOnLaunch() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let stash = store.paths.accountDir(id).appendingPathComponent(".reset-old")
        try FileManager.default.createDirectory(at: stash, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: store.paths.disk(id), to: stash.appendingPathComponent("disk.raw"))
        try Data("interrupted reset".utf8).write(to: store.paths.disk(id))
        let paths = store.paths
        _ = store.recoverInterruptedUpgrades()
        XCTAssertEqual(readString(paths.disk(id)), "old-disk+login")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stash.path))
    }

    func testRollbackRestoresOldDiskAndConfig() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        let restored = try XCTUnwrap(try store.rollbackUpgrade(id))
        XCTAssertEqual(restored.baseVersion, "13.20261001.1200")
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertEqual(try store.load(id).baseVersion, "13.20261001.1200")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeOld(id).path))
    }

    func testInterruptedUpgradeIsRolledBackOnLaunch() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try store.prepareUpgradeStaging(id)
        try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        XCTAssertEqual(store.recoverInterruptedUpgrades().rolledBack, [id])
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeStaging(id).path))
        let again = store.recoverInterruptedUpgrades()
        XCTAssertTrue(again.rolledBack.isEmpty && again.completed.isEmpty && again.failed.isEmpty)
    }

    func testPendingUpgradeIsNotLoaded() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        XCTAssertEqual(store.upgradeState(id), .swapped)
        XCTAssertThrowsError(try store.load(id)) {
            guard case AccountStore.StoreError.upgradePending = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertTrue(store.loadAllReporting().configs.isEmpty)
    }

    func testCrashWhileCommittingFinishesTheCommit() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        // v0.1.7 had verified the restored login and written `committing` before stopping.
        let before = try store.load(id)
        let old = store.upgradeOld(id)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: store.paths.disk(id), to: old.appendingPathComponent("disk.raw"))
        try before.encoded().write(to: old.appendingPathComponent("config.json"))
        try Data("new-disk".utf8).write(to: store.paths.disk(id))
        var target = before
        target.baseVersion = "13.20261130.0800"
        try target.encoded().write(to: store.paths.configFile(id))
        try Data("committing\n".utf8).write(to: old.appendingPathComponent("state"))
        let r = store.recoverInterruptedUpgrades()
        XCTAssertEqual(r.completed, [id])
        XCTAssertTrue(r.rolledBack.isEmpty)
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
        XCTAssertEqual(try store.load(id).baseVersion, "13.20261130.0800")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeOld(id).path))
    }

    func testRollbackFailureIsReportedAndAccountStaysUnloaded() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        try FileManager.default.removeItem(at: store.upgradeOld(id).appendingPathComponent("disk.raw"))
        XCTAssertThrowsError(try store.rollbackUpgrade(id)) {
            guard case AccountStore.StoreError.rollbackFailed(_, _, _, .uncertain) = $0 else { return XCTFail("\($0)") }
        }
        let r = store.recoverInterruptedUpgrades()
        XCTAssertEqual(r.failed.map(\.0), [id])
        XCTAssertThrowsError(try store.load(id)) // never boot a disk we could not vouch for
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.upgradeOld(id).path))
    }

    func testLegacyRollbackReportsOnlyObservedDiskAndConfigFacts() throws {
        for (hasDisk, hasConfig) in [(false, true), (false, false), (true, false)] {
            let store = try seeded()
            defer { try? FileManager.default.removeItem(at: store.paths.root) }
            let fm = FileManager.default
            let old = store.upgradeOld(id)
            try fm.createDirectory(at: old, withIntermediateDirectories: false)
            try Data("swapping\n".utf8).write(to: old.appendingPathComponent("state"))
            if hasConfig { try fm.copyItem(at: store.paths.configFile(id), to: old.appendingPathComponent("config.json")) }
            if hasDisk {
                try fm.moveItem(at: store.paths.disk(id), to: old.appendingPathComponent("disk.raw"))
            } else {
                try fm.removeItem(at: store.paths.disk(id))
            }
            XCTAssertThrowsError(try store.rollbackUpgrade(id)) { error in
                let message = String(describing: error)
                XCTAssertTrue(message.contains("找不到升级前的\(hasDisk ? "配置" : "磁盘")"), message)
                XCTAssertEqual(message.contains("升级前的磁盘保留在"), hasDisk, message)
            }
            XCTAssertThrowsError(try store.load(id))
            XCTAssertTrue(fm.fileExists(atPath: old.path))
        }
    }

    func testRecoveryBackupIsPrivateAndRemovedBeforeJournalRetirement() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        let backup = store.upgradeOld(id)
        XCTAssertEqual(backup.deletingLastPathComponent().lastPathComponent, "recovery")
        var metadata = stat()
        XCTAssertEqual(lstat(backup.path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & 0o777, 0o700)
        XCTAssertEqual(lstat(backup.appendingPathComponent("disk.raw").path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & 0o777, 0o600)
        var retired = false
        store.diskCheckpoint = { point in
            if point == "journal.retired" {
                retired = true
                XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
            }
        }
        try store.rollbackUpgrade(id)
        XCTAssertTrue(retired)
    }

    func testRollbackRestoresMissingActiveConfigWithNextDurableGeneration() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let target = try store.beginUpgrade(id, confirmedTarget: try store.upgradeTarget(for: id))
        try FileManager.default.removeItem(at: store.paths.configFile(id))
        let restored = try XCTUnwrap(store.rollbackUpgrade(id))
        XCTAssertEqual(restored.generation, target.generation + 1)
        XCTAssertEqual(try store.load(id), restored)
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
    }

    func testIdleRecoveryCleansOnlyOwnedBackupsForHealthyAccounts() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let fm = FileManager.default
        let blocked = AccountID("blocked")!
        func residue(_ account: AccountID, owned: Bool) throws -> URL {
            let operation = UUID()
            let directory = store.paths.accountDir(account).appendingPathComponent("recovery/\(operation.uuidString)")
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileOps.writeAtomically(Data("fixture".utf8), to: directory.appendingPathComponent("disk.raw"), mode: 0o600)
            if owned {
                let owner = try JSONSerialization.data(withJSONObject: ["account_id": account.rawValue, "op_id": operation.uuidString])
                try FileOps.writeAtomically(owner, to: directory.appendingPathComponent("owner.json"), mode: 0o600)
            }
            return directory
        }
        let owned = try residue(id, owned: true)
        let unknown = try residue(id, owned: false)
        let protected = try residue(blocked, owned: true)
        try fm.createDirectory(at: store.upgradeStaging(blocked), withIntermediateDirectories: false)
        try Data("stale".utf8).write(to: store.upgradeStaging(blocked).appendingPathComponent("claude-home.tgz"))
        _ = store.recoverInterruptedUpgrades()
        XCTAssertFalse(fm.fileExists(atPath: owned.path))
        XCTAssertFalse(fm.fileExists(atPath: store.upgradeStaging(blocked).path))
        XCTAssertTrue(fm.fileExists(atPath: unknown.path))
        XCTAssertTrue(fm.fileExists(atPath: protected.path))
    }

    func testStagingIsPrivate() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let dir = try store.prepareUpgradeStaging(id)
        var st = stat()
        XCTAssertEqual(stat(dir.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
    }
}

/// The real backup / restore shell scripts, run by /bin/sh against a temp HOME (the guest runs the same text).
final class UpgradeScriptTests: XCTestCase {
    private func sh(_ cmd: [String], home: URL) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cmd[0])
        p.arguments = Array(cmd.dropFirst())
        // COPYFILE_DISABLE: macOS bsdtar would add AppleDouble `._*` entries (the guest's GNU tar never does).
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "COPYFILE_DISABLE": "1"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    func testBackupAndRestoreCarryLoginState() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("cch-upg-sh-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let oldHome = base.appendingPathComponent("old"), newHome = base.appendingPathComponent("new"), share = base.appendingPathComponent("share")
        for d in [oldHome.appendingPathComponent(".claude/projects"), newHome.appendingPathComponent(".claude"), share] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        try Data("{\"oauth\":\"synthetic\"}".utf8).write(to: oldHome.appendingPathComponent(".claude.json"))
        try Data("creds".utf8).write(to: oldHome.appendingPathComponent(".claude/.credentials.json"))
        try Data("hist".utf8).write(to: oldHome.appendingPathComponent(".claude/projects/a.jsonl"))
        try Data("junk".utf8).write(to: oldHome.appendingPathComponent("other.txt"))
        try Data("new-default".utf8).write(to: newHome.appendingPathComponent(".claude/settings.json"))

        XCTAssertEqual(try sh(UpgradeScripts.backup(dir: share.path), home: oldHome), 0)
        let archive = share.appendingPathComponent(UpgradeScripts.archiveName)
        XCTAssertTrue(UpgradeMigration.isUsableArchive(archive))
        XCTAssertFalse(fm.fileExists(atPath: archive.path + ".part"))

        XCTAssertEqual(try sh(UpgradeScripts.restore(dir: share.path), home: newHome), 0)
        XCTAssertEqual(readString(newHome.appendingPathComponent(".claude.json")), "{\"oauth\":\"synthetic\"}")
        XCTAssertEqual(readString(newHome.appendingPathComponent(".claude/.credentials.json")), "creds")
        XCTAssertEqual(readString(newHome.appendingPathComponent(".claude/projects/a.jsonl")), "hist")
        XCTAssertEqual(readString(newHome.appendingPathComponent(".claude/settings.json")), "new-default")
        XCTAssertFalse(fm.fileExists(atPath: newHome.appendingPathComponent("other.txt").path)) // only the login state moves
    }

    private func homes() throws -> (base: URL, old: URL, new: URL, share: URL) {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("cch-upg-sh-\(UUID().uuidString)")
        let r = (base, base.appendingPathComponent("old"), base.appendingPathComponent("new"), base.appendingPathComponent("share"))
        for d in [r.1.appendingPathComponent(".claude"), r.2, r.3] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        return r
    }

    func testBackupRefusesSymlinkedLoginEntries() throws {
        let fm = FileManager.default
        let h = try homes()
        defer { try? fm.removeItem(at: h.base) }
        let outside = h.base.appendingPathComponent("outside.json")
        try Data("{}".utf8).write(to: outside)
        // ~/.claude.json pointing outside the home (or dangling): refused, nothing packed.
        try fm.createSymbolicLink(at: h.old.appendingPathComponent(".claude.json"), withDestinationURL: outside)
        XCTAssertEqual(try sh(UpgradeScripts.backup(dir: h.share.path), home: h.old), Int32(UpgradeScripts.unsafeSource))
        try fm.removeItem(at: h.old.appendingPathComponent(".claude.json"))
        try fm.createSymbolicLink(at: h.old.appendingPathComponent(".claude/.credentials.json"), withDestinationURL: outside)
        XCTAssertEqual(try sh(UpgradeScripts.backup(dir: h.share.path), home: h.old), Int32(UpgradeScripts.unsafeSource))
        try fm.removeItem(at: h.old.appendingPathComponent(".claude"))
        try fm.createSymbolicLink(at: h.old.appendingPathComponent(".claude"), withDestinationURL: h.base)
        XCTAssertEqual(try sh(UpgradeScripts.backup(dir: h.share.path), home: h.old), Int32(UpgradeScripts.unsafeSource))
        XCTAssertFalse(fm.fileExists(atPath: h.share.appendingPathComponent(UpgradeScripts.archiveName).path))
    }

    func testLinksInsideClaudeDirAreNotPacked() throws {
        let fm = FileManager.default
        let h = try homes()
        defer { try? fm.removeItem(at: h.base) }
        try Data("creds".utf8).write(to: h.old.appendingPathComponent(".claude/.credentials.json"))
        try fm.createSymbolicLink(at: h.old.appendingPathComponent(".claude/escape"), withDestinationURL: h.base)
        XCTAssertEqual(try sh(UpgradeScripts.backup(dir: h.share.path), home: h.old), 0)
        XCTAssertEqual(try sh(UpgradeScripts.restore(dir: h.share.path), home: h.new), 0)
        XCTAssertEqual(readString(h.new.appendingPathComponent(".claude/.credentials.json")), "creds")
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: h.new.appendingPathComponent(".claude/escape").path))
    }

    func testRestoreVerifiesCredentialFiles() throws {
        let fm = FileManager.default
        let h = try homes()
        defer { try? fm.removeItem(at: h.base) }
        // An empty credential file is not a login: the restore reports it instead of "success".
        try Data().write(to: h.old.appendingPathComponent(".claude/.credentials.json"))
        XCTAssertEqual(try sh(UpgradeScripts.backup(dir: h.share.path), home: h.old), 0)
        XCTAssertEqual(try sh(UpgradeScripts.restore(dir: h.share.path), home: h.new), Int32(UpgradeScripts.verifyFailed))
    }

    func testRestoreRefusesUnsafeArchives() throws {
        let fm = FileManager.default
        let h = try homes()
        defer { try? fm.removeItem(at: h.base) }
        let archive = h.share.appendingPathComponent(UpgradeScripts.archiveName)
        func pack(_ args: [String], in dir: URL) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            p.arguments = ["-czf", archive.path, "-C", dir.path] + args
            p.environment = ["COPYFILE_DISABLE": "1"]
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
        }
        // A symbolic link inside the archive.
        try fm.createSymbolicLink(at: h.old.appendingPathComponent(".claude/link"), withDestinationURL: h.base)
        try pack([".claude"], in: h.old)
        XCTAssertEqual(try sh(UpgradeScripts.restore(dir: h.share.path), home: h.new), Int32(UpgradeScripts.unsafeArchive))
        // Anything outside .claude / .claude.json.
        try fm.removeItem(at: h.old.appendingPathComponent(".claude/link"))
        try Data("x".utf8).write(to: h.old.appendingPathComponent(".bashrc"))
        try pack([".claude", ".bashrc"], in: h.old)
        XCTAssertEqual(try sh(UpgradeScripts.restore(dir: h.share.path), home: h.new), Int32(UpgradeScripts.unsafeArchive))
        XCTAssertFalse(fm.fileExists(atPath: h.new.appendingPathComponent(".bashrc").path))
        // The archive itself replaced by a link.
        try fm.removeItem(at: archive)
        try fm.createSymbolicLink(at: archive, withDestinationURL: h.old.appendingPathComponent(".bashrc"))
        XCTAssertEqual(try sh(UpgradeScripts.restore(dir: h.share.path), home: h.new), Int32(UpgradeScripts.unsafeArchive))
        XCTAssertFalse(UpgradeMigration.isUsableArchive(archive))
    }

    func testNothingToKeepHasItsOwnExitCode() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("cch-upg-sh-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: base.appendingPathComponent("home"), withIntermediateDirectories: true)
        try fm.createDirectory(at: base.appendingPathComponent("share"), withIntermediateDirectories: true)
        XCTAssertEqual(try sh(UpgradeScripts.backup(dir: base.appendingPathComponent("share").path), home: base.appendingPathComponent("home")),
                       Int32(UpgradeScripts.nothingToKeep))
    }

    func testGuestPathIsTheVirtiofsRoot() {
        XCTAssertEqual(UpgradeScripts.guestDir, "/mnt/share/.cchouse-migrate")
        XCTAssertTrue(UpgradeScripts.backup().joined().contains(".claude.json"))
    }
}

/// Orchestrator with a scripted host (the VM is the mock boundary; the store and its disks are real files).
@MainActor
final class UpgradeMigrationTests: XCTestCase {
    private let id = AccountID("cc01")!

    final class FakeHost: UpgradeHost {
        var log: [String] = []
        var backupCode = 0
        var restoreCode = 0
        var writeArchive = true
        var attached: URL?
        var attachedReadOnly: [Bool] = []
        var adopted: AccountConfig?
        var blocked: String?
        var stops = 0
        var upgradeIsActive = true
        var upgradeCanChangeDisks = true
        var onStop: (Int) -> Void = { _ in }

        var failRun: Int?
        func upgradeEnsureRunning(_ done: @escaping (Error?) -> Void) {
            log.append("run")
            done(log.filter { $0 == "run" }.count == failRun ? RuntimeError("guestd not ready") : nil)
        }
        func upgradeAttach(_ dir: URL?, readOnly: Bool) {
            attached = dir
            if dir != nil { attachedReadOnly.append(readOnly) }
            log.append(dir == nil ? "detach" : "attach")
        }
        func upgradeExec(_ cmd: [String], timeout: TimeInterval, _ done: @escaping (Result<Int, Error>) -> Void) {
            let isBackup = cmd.joined().contains("tar -czf")
            log.append(isBackup ? "backup" : "restore")
            if isBackup, backupCode == 0, writeArchive, let dir = attached {
                try? Data([0x1F, 0x8B, 0x08, 0x00]).write(to: dir.appendingPathComponent(UpgradeScripts.archiveName))
            }
            done(.success(isBackup ? backupCode : restoreCode))
        }
        func upgradeStop(_ done: @escaping () -> Void) { log.append("stop"); stops += 1; onStop(stops); done() }
        func upgradeAdopt(_ config: AccountConfig) { adopted = config; log.append("adopt") }
        func upgradeBlock(_ reason: String) { blocked = reason; log.append("block") }
    }

    private func seeded() throws -> AccountStore {
        let store = try isolatedStore()
        try installBase(store, disk: "old-disk", version: "13.20261001.1200")
        _ = try store.create(id: id, displayName: "x", tier: .light, network: .offline, node: nil, secret: nil, probe: nil)
        try Data("old-disk+login".utf8).write(to: store.paths.disk(id))
        try installBase(store, disk: "new-disk", version: "13.20261130.0800")
        return store
    }

    private func run(_ store: AccountStore, _ host: FakeHost) -> (Result<AccountConfig, Error>, UpgradeMigration) {
        var result: Result<AccountConfig, Error>?
        let m = UpgradeMigration(store: store, host: host, id: id, confirmedTarget: try! store.upgradeTarget(for: id))
        m.run { result = $0 }
        return (result!, m) // the fake host completes synchronously
    }

    func testUpgradeWithoutLoginKeepsOldDiskIfNewGuestNeverBecomesReady() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        host.backupCode = UpgradeScripts.nothingToKeep
        host.failRun = 2
        let (result, _) = run(store, host)
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(host.log.filter { $0 == "run" }.count, 2)
        XCTAssertFalse(host.log.contains("restore"))
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
    }

    func testChangedTargetDuringBackupCannotReplaceAccountDisk() throws {
        for (replacement, version) in [("old-disk", "13.20261001.1200"),
                                       ("other-new-disk", "13.20261201.1200")] {
            let store = try seeded()
            defer { try? FileManager.default.removeItem(at: store.paths.root) }
            let before = try Data(contentsOf: store.paths.configFile(id))
            let host = FakeHost()
            host.onStop = { number in
                if number == 1 { try! installBase(store, disk: replacement, version: version) }
            }
            let (result, _) = run(store, host)
            XCTAssertThrowsError(try result.get()) {
                XCTAssertTrue(String(describing: $0).contains("运行环境在备份期间已更换"))
            }
            XCTAssertNil(host.adopted)
            XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
            XCTAssertEqual(try Data(contentsOf: store.paths.configFile(id)), before)
            XCTAssertNil(store.upgradeState(id))
        }
    }

    func testCancelledOwnerCannotUseALateStopCallback() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        var ownerIsCurrent = true
        host.onStop = { _ in ownerIsCurrent = false }
        let migration = UpgradeMigration(store: store, host: host, id: id,
                                         confirmedTarget: try store.upgradeTarget(for: id),
                                         stillOwnsAccount: { ownerIsCurrent })
        var result: Result<AccountConfig, Error>?
        migration.run { result = $0 }
        XCTAssertThrowsError(try XCTUnwrap(result).get())
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertNil(store.upgradeState(id))
        XCTAssertNil(host.adopted)
    }

    func testStopCallbackCannotSwapWhileAHostStillHasAVM() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        host.upgradeCanChangeDisks = false
        let (result, _) = run(store, host)
        XCTAssertThrowsError(try result.get()) {
            XCTAssertTrue(String(describing: $0).contains("磁盘未更改"))
        }
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertNil(store.upgradeState(id))
        XCTAssertNil(host.adopted)
    }

    func testRechecksEligibilityEvenWhenTheTargetHashDidNotChange() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        host.onStop = { number in
            if number == 1 {
                var config = try! store.load(self.id)
                config.baseDiskSHA256 = store.baseInfo.diskSHA256
                config.baseVersion = store.baseInfo.version
                try! store.save(config)
            }
        }
        let (result, _) = run(store, host)
        XCTAssertThrowsError(try result.get())
        XCTAssertNil(host.adopted)
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertNil(store.upgradeState(id))
    }

    func testSuccessKeepsNewDiskAndCleansUp() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        let (r, m) = run(store, host)
        XCTAssertEqual(try r.get().baseVersion, "13.20261130.0800")
        XCTAssertTrue(m.hadLoginState)
        XCTAssertEqual(host.log, ["run", "attach", "backup", "detach", "stop", "adopt", "run", "attach", "restore", "detach"])
        XCTAssertEqual(host.attachedReadOnly, [false, true]) // the guest only reads the backup during restore
        XCTAssertNil(store.upgradeState(id))
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeOld(id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeStaging(id).path)) // no login copy left on the host
    }

    func testNoLoginStateSkipsRestore() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        host.backupCode = UpgradeScripts.nothingToKeep
        let (r, m) = run(store, host)
        XCTAssertNoThrow(try r.get())
        XCTAssertFalse(m.hadLoginState)
        XCTAssertFalse(host.log.contains("restore"))
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
    }

    func testBackupFailureChangesNothing() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        for setup in [{ (h: FakeHost) in h.backupCode = 2 }, { (h: FakeHost) in h.writeArchive = false }] {
            let host = FakeHost()
            setup(host)
            let (r, _) = run(store, host)
            XCTAssertThrowsError(try r.get())
            XCTAssertFalse(host.log.contains("stop"))
            XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
            XCTAssertEqual(try store.load(id).baseVersion, "13.20261001.1200")
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeStaging(id).path))
            XCTAssertNil(host.attached)
        }
    }

    func testRestoreFailureRollsBackToOldDisk() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        host.restoreCode = 1
        let (r, _) = run(store, host)
        XCTAssertThrowsError(try r.get()) { XCTAssertTrue("\($0)".contains("已回滚")) }
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertEqual(host.adopted?.baseVersion, "13.20261001.1200")
        XCTAssertEqual(try store.load(id).baseVersion, "13.20261001.1200")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeOld(id).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.upgradeStaging(id).path))
    }
    func testFailedCredentialCheckNeverCommits() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        host.restoreCode = UpgradeScripts.verifyFailed
        let (r, _) = run(store, host)
        XCTAssertThrowsError(try r.get()) { XCTAssertTrue("\($0)".contains("校验失败") && "\($0)".contains("已回滚")) }
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login") // the old disk was never deleted
        XCTAssertNil(store.upgradeState(id))
        XCTAssertNil(host.blocked)
    }

    func testFailedRollbackBlocksTheAccount() throws {
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let host = FakeHost()
        host.restoreCode = 1
        // Second stop = the rollback's: the old disk has vanished by then.
        host.onStop = { n in
            if n == 2 { try? FileManager.default.removeItem(at: store.upgradeOld(self.id).appendingPathComponent("disk.raw")) }
        }
        let (r, _) = run(store, host)
        XCTAssertThrowsError(try r.get()) { XCTAssertTrue("\($0)".contains("回滚失败")) }
        XCTAssertNotNil(host.blocked)
        XCTAssertThrowsError(try store.load(id))
        XCTAssertNotNil(store.upgradeState(id)) // the next launch tries again
    }
}
