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

private func installBase(_ store: AccountStore, disk: String, version: String) throws {
    let efi = "efi-\(version)"
    try Data(disk.utf8).write(to: store.paths.baseDisk)
    try Data(efi.utf8).write(to: store.paths.baseEFI)
    try BaseManifest(version: version, diskID: fixtureDigest(version), diskSHA256: fixtureDigest(disk),
                     diskSize: UInt64(disk.utf8.count), efiSHA256: fixtureDigest(efi)).encoded()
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

    private let tagPage = URL(string: "https://github.com/nana-fox/cchouse/releases/tag/v0.2.0")!

    /// The checker reads the version from where `releases/latest` redirects, never from the REST API.
    private func redirected(to url: String, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
    }

    func testEvaluateNewerSameAndOlder() {
        XCTAssertEqual(UpdateChecker.evaluate(finalURL: tagPage, current: "0.1.1"),
                       .available(version: "0.2.0", page: tagPage))
        let same = URL(string: "https://github.com/nana-fox/cchouse/releases/tag/v0.1.1")!
        XCTAssertEqual(UpdateChecker.evaluate(finalURL: same, current: "0.1.1"), .upToDate("0.1.1"))
        let older = URL(string: "https://github.com/nana-fox/cchouse/releases/tag/v0.1.0-beta")!
        XCTAssertEqual(UpdateChecker.evaluate(finalURL: older, current: "0.1.1"), .upToDate("0.1.0-beta"))
        let garbage = URL(string: "https://github.com/nana-fox/cchouse/releases/tag/latest")!
        XCTAssertEqual(UpdateChecker.evaluate(finalURL: garbage, current: "0.1.1"), .failed("无法解析 GitHub 返回的版本信息"))
    }

    /// 302 → `/releases/tag/vX.Y.Z` with a 200 at the end: newer, same, or an unparsable current version.
    func testRedirectToTagPageIsTheLatestRelease() {
        XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: tagPage.absoluteString), error: nil, current: "0.1.1"),
                       .available(version: "0.2.0", page: tagPage))
        XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: tagPage.absoluteString), error: nil, current: "0.2.0"),
                       .upToDate("0.2.0"))
        XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: tagPage.absoluteString), error: nil, current: "0.3.0"),
                       .upToDate("0.2.0"))
        // Query or fragment on the final URL never reaches the page that 「下载」 opens.
        let decorated = "https://github.com/nana-fox/cchouse/releases/tag/v0.2.0?from=latest#assets"
        XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: decorated), error: nil, current: "0.1.1"),
                       .available(version: "0.2.0", page: tagPage))
    }

    /// No published release: 404, or `latest` lands on the releases list instead of a tag.
    func testNoPublishedRelease() {
        let none = UpdateChecker.State.failed("检查失败：还没有正式发布的版本")
        for url in ["https://github.com/nana-fox/cchouse/releases", "https://github.com/nana-fox/cchouse/releases/"] {
            XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: url), error: nil, current: "0.1.1"), none, url)
        }
        XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: UpdateChecker.releasesPageURL.absoluteString, status: 404),
                                                      error: nil, current: "0.1.1"), none)
        // Not redirected at all: `latest` itself is not a version.
        XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: UpdateChecker.releasesPageURL.absoluteString),
                                                      error: nil, current: "0.1.1"),
                       .failed("无法解析 GitHub 返回的版本信息"))
    }

    /// A final URL outside this repository's release pages is never trusted for a version or a link.
    func testForeignFinalURLIsRejected() {
        let foreign = UpdateChecker.State.failed("检查失败：GitHub 返回了非官方地址")
        for url in ["https://example.com/nana-fox/cchouse/releases/tag/v9.0.0",
                    "http://github.com/nana-fox/cchouse/releases/tag/v9.0.0",
                    "https://github.com.example.com/nana-fox/cchouse/releases/tag/v9.0.0",
                    "https://github.com:8443/nana-fox/cchouse/releases/tag/v9.0.0",
                    "https://github.com/other/cchouse/releases/tag/v9.0.0",
                    "https://github.com/nana-fox/cchouse-fork/releases/tag/v9.0.0",
                    "https://github.com/nana-fox/cchouse/releasesx/tag/v9.0.0",
                    "https://github.com/nana-fox/cchouse/releases/../../other/releases/tag/v9.0.0",
                    "https://github.com/nana-fox/cchouse/archive/v9.0.0"] {
            XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: url), error: nil, current: "0.1.1"), foreign, url)
            XCTAssertEqual(UpdateChecker.evaluate(finalURL: URL(string: url)!, current: "0.1.1"), foreign, url)
        }
        XCTAssertEqual(UpdateChecker.evaluate(finalURL: withUserInfo(tagPage), current: "0.1.1"), foreign)
        // A tag page below the tag (assets, extra segments) is not the release page itself.
        let deeper = URL(string: "https://github.com/nana-fox/cchouse/releases/tag/v9.0.0/extra")!
        XCTAssertEqual(UpdateChecker.evaluate(finalURL: deeper, current: "0.1.1"), .failed("无法解析 GitHub 返回的版本信息"))
        // A redirect the session refused to follow ends on the 3xx itself.
        XCTAssertEqual(UpdateChecker.evaluateResponse(redirected(to: UpdateChecker.releasesPageURL.absoluteString, status: 302),
                                                      error: nil, current: "0.1.1"), foreign)
    }

    func testOfficialPages() {
        for url in ["https://github.com/nana-fox/cchouse/releases", "https://github.com/nana-fox/cchouse/releases/latest",
                    "https://GitHub.com/nana-fox/cchouse/releases/tag/v0.2.0"] {
            XCTAssertTrue(UpdateChecker.isOfficialPage(URL(string: url)!), url)
        }
        for url in ["http://github.com/nana-fox/cchouse/releases", "https://github.com/other/cchouse/releases",
                    "https://github.com/nana-fox/cchouse/releasesx", "https://github.com:444/nana-fox/cchouse/releases",
                    "https://github.com/nana-fox/cchouse/releases/../../../other/x", "https://example.com/evil"] {
            XCTAssertFalse(UpdateChecker.isOfficialPage(URL(string: url)!), url)
        }
        XCTAssertFalse(UpdateChecker.isOfficialPage(withUserInfo(UpdateChecker.releasesPageURL)))
        XCTAssertFalse(UpdateChecker.isOfficialPage(withUserInfo(UpdateChecker.releasesPageURL, password: "x")))
    }

    private func withUserInfo(_ url: URL, password: String? = nil) -> URL {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        c.user = "u"
        c.password = password
        return c.url!
    }

    /// The session follows a redirect only to an official release page.
    func testRedirectsAreFollowedOnlyToOfficialPages() {
        XCTAssertTrue(UpdateChecker.followsRedirect(to: tagPage))
        XCTAssertTrue(UpdateChecker.followsRedirect(to: URL(string: "https://github.com/nana-fox/cchouse/releases")!))
        XCTAssertFalse(UpdateChecker.followsRedirect(to: URL(string: "https://example.com/nana-fox/cchouse/releases/tag/v9.0.0")!))
        XCTAssertFalse(UpdateChecker.followsRedirect(to: URL(string: "https://github.com/other/cchouse/releases/tag/v9.0.0")!))
        XCTAssertFalse(UpdateChecker.followsRedirect(to: nil))
    }

    /// One HEAD to the public releases page: no REST API (and its 60/hour anonymous quota), no body.
    func testRequestIsHeadToPublicReleasesPage() throws {
        XCTAssertEqual(UpdateChecker.releasesPageURL.absoluteString, "https://github.com/nana-fox/cchouse/releases/latest")
        let req = UpdateChecker.request()
        XCTAssertEqual(req.url, UpdateChecker.releasesPageURL)
        XCTAssertEqual(req.httpMethod, "HEAD")
        XCTAssertEqual(req.value(forHTTPHeaderField: "User-Agent"), "cchouse-update-check")
        XCTAssertEqual(req.timeoutInterval, 15)
        let config = UpdateChecker.sessionConfiguration()
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.timeoutIntervalForRequest, 15)
        let src = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/CCHouseKit/MaintenanceCenter.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertFalse(src.contains(["api", "github", "com"].joined(separator: ".")), "no REST API endpoint")
    }
}

// MARK: - 续传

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
            machineIdB64: "AAAA", baseVersion: "13.20261130.0800")
        try store.save(config)
        let settings = AccountPluginSettings()
        try settings.write(id, in: store.paths)
        let pluginCredential = try PluginSecrets(paths: store.paths).create(id, plugin: "hello-http",
                                                                           instance: settings.accountInstanceUUID)
        try Data("2026-12-01T00:00:00Z xray: 连接上游失败\n2026-12-01T00:00:01Z xray: 已退出 (status 23)\n2026-12-01T00:00:02Z xray: \(password)\nleaked \(link) \(password)\n".utf8)
            .write(to: store.paths.logsDir(id).appendingPathComponent("xray.log"))
        try Data("console \(link) \(password) \(email) \(pluginCredential.token)\n".utf8)
            .write(to: store.paths.logsDir(id).appendingPathComponent("console.log"))

        var exporter = DiagnosticsExporter(
            paths: store.paths,
            accounts: [.init(config: config, vmState: "running", netConnected: false,
                             lastError: "出口 IP 已变化（\(exitIP) → 192.0.2.9）\(ssLink) /Users/example/secret-project 网关 192.168.77.1 pw=Zq9x",
                             claudeLoggedIn: true, claudePlan: "Claude Max · example-user's Workspace")],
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
        XCTAssertFalse(text.contains(pluginCredential.token), "diagnostics leaked a plugin credential")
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
        XCTAssertTrue(text.contains(fixtureDigest("13.20261130.0800")))
        XCTAssertFalse(text.contains("requires_reset"))
        XCTAssertFalse(text.contains("display_scale"))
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
        XCTAssertTrue(runtime.lastError?.contains("没有找到该账号的代理信息") == true)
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
        XCTAssertTrue(runtime.lastError?.contains("这台 Mac 尚未联网") == true)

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
        XCTAssertTrue(runtime.lastError?.contains("这台 Mac 尚未联网") == true)

        let replacement = ProxySecret(exit: "socks5://192.0.2.1:1080")
        try runtime.applyNewNode(secret: replacement, node: try NodeURI.parse(replacement.exit).get(), probe: nil)
        XCTAssertEqual(try store.secrets.load(runtime.id), replacement)
        XCTAssertTrue(runtime.lastError?.contains("网络设置已保存") == true)
        XCTAssertNil(runtime.networkRetrySecret(userInitiated: false))
        runtime.hostNetworkRecovered()
        XCTAssertEqual(runtime.networkRetrySecret(userInitiated: false), replacement)
    }
}

// MARK: - 升级环境（保留登录态）

private func fixtureDigest(_ bytes: String) -> String {
    SHA256.hash(data: Data(bytes.utf8)).map { String(format: "%02x", $0) }.joined()
}

final class ResetStoreTests: XCTestCase {
    private let id = AccountID("cc01")!

    private func seeded() throws -> AccountStore {
        let store = try isolatedStore()
        try installBase(store, disk: "old-disk", version: "13.20261001.1200")
        _ = try store.create(id: id, displayName: "x", network: .offline, node: nil, secret: nil, probe: nil)
        try Data("old-disk+login".utf8).write(to: store.paths.disk(id)) // the account's own changes
        try installBase(store, disk: "new-disk", version: "13.20261130.0800")
        return store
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
        XCTAssertEqual(store.state(of: id), .blocked(.reset))
        try fm.removeItem(at: config)
        let relaunched = AccountStore(paths: store.paths)
        XCTAssertEqual(relaunched.recoverInterruptedTransactions().resetRecovered, [id])
        var restored = try AccountConfig.decode(before)
        restored.generation += 2
        XCTAssertEqual(try AccountConfig.decode(Data(contentsOf: config)), restored)
        XCTAssertEqual(readString(store.paths.disk(id)), "old-disk+login")
        XCTAssertEqual(relaunched.state(of: id), .idle)
    }

    func testResetCrashBetweenDiskAndEFIRenamesRollsForwardAfterRelaunch() throws {
        enum Interrupted: Error { case synthetic }
        let store = try seeded()
        defer { try? FileManager.default.removeItem(at: store.paths.root) }
        let oldEFI = try Data(contentsOf: store.paths.efi(id))
        XCTAssertThrowsError(try store.reset(id) { checkpoint in
            if checkpoint == .afterDisk { throw Interrupted.synthetic }
        })
        let journal = store.recoveryLocation(for: id)
        XCTAssertEqual(readString(journal.appendingPathComponent("old-disk.raw")), "old-disk+login")
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
        XCTAssertEqual(try Data(contentsOf: store.paths.efi(id)), oldEFI)
        XCTAssertThrowsError(try store.load(id))
        let relaunched = AccountStore(paths: store.paths)
        XCTAssertEqual(relaunched.recoverInterruptedTransactions().resetRecovered, [id])
        XCTAssertEqual(readString(store.paths.disk(id)), "new-disk")
        XCTAssertEqual(readString(store.paths.efi(id)), "efi-13.20261130.0800")
        XCTAssertEqual(try relaunched.load(id).baseVersion, "13.20261130.0800")
        XCTAssertEqual(relaunched.state(of: id), .idle)
        XCTAssertTrue(relaunched.recoverInterruptedTransactions().resetRecovered.isEmpty)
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
        _ = store.recoverInterruptedTransactions()
        XCTAssertFalse(fm.fileExists(atPath: owned.path))
        XCTAssertTrue(fm.fileExists(atPath: unknown.path))
        XCTAssertTrue(fm.fileExists(atPath: protected.path))
    }

}

/// The real backup / restore shell scripts, run by /bin/sh against a temp HOME (the guest runs the same text).
