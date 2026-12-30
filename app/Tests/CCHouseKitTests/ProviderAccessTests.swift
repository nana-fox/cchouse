import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class ProviderAccessTests: XCTestCase {
    private func fixture(at root: URL) async throws -> (AppModel, AccountRuntime, PluginLibrary.Entry) {
        _ = NSApplication.shared
        let paths = CCHPaths(root: root)
        let host = PluginHostActivation(paths: paths, home: root.appendingPathComponent("home"))
        let store = AccountStore(paths: paths, secrets: MemorySecretStore(), hostActivation: host)
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("demo"))
        _ = try store.save(AccountConfig(id: id, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                                         cpus: 2, memoryMiB: 2048, network: .fixedNode,
                                         proxy: .init(mode: "single", proto: "socks5", endpointLabel: "demo",
                                                      keychainRef: AccountConfig.keychainRef(for: id)), machineIdB64: "AAAA"))
        let other = try XCTUnwrap(AccountID("other"))
        _ = try store.save(AccountConfig(id: other, displayName: "其他环境", macAddress: "02:11:22:33:44:56",
                                         cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "BBBB"))
        let entry = try await install(paths)
        let model = try AppModel(paths: paths, secrets: store.secrets, hostActivation: host)
        model.selectedID = id
        return (model, try XCTUnwrap(model.runtime(id)), entry)
    }

    private func removeFixture(_ root: URL) {
        // The store seals installed artifacts read-only, including our synthetic plugin.
        let files = FileManager.default
        let artifacts = CCHPaths(root: root).pluginSHA256Dir
        for item in (try? files.contentsOfDirectory(at: artifacts, includingPropertiesForKeys: nil)) ?? [] {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
        }
        try? files.removeItem(at: root)
        XCTAssertFalse(files.fileExists(atPath: root.path))
    }

    /// The guest sync is simulated. The artifact, listener and generation gates are real.
    func testReviewLegacyEnvironmentCanServeWithoutManagement() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/cch-legacy-\(UUID().uuidString.prefix(12))")
        defer { removeFixture(root) }
        let (model, rt, entry) = try await fixture(at: root)
        defer { model.shutdownControl() }
        let service = PluginTestService()
        defer { service.stop(rt) }
        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: "demo"))
        try await service.start(rt, entry: entry)
        let source = try XCTUnwrap(rt.plugins.providerAccess())
        XCTAssertFalse(source.key.supported)
        XCTAssertTrue(source.matches(rt))
        for skip in [AccountRuntime.SystemUpgradeSkip.modified, .failed] {
            rt.systemUpgradeSkip = skip
            XCTAssertFalse(rt.canAutoUpgradeSystem)
            let detail = ProviderDetailModel()
            defer { detail.stop() }
            detail.start { try await source.read($0, from: rt, current: { true }) }
            await detail.waitUntilIdle()
            let display = detail.display.presented(updateAvailable: true, canAutoUpgrade: rt.canAutoUpgradeSystem)
            XCTAssertEqual(display.title, "环境组件过旧，无法识别 Claude 订阅")
            XCTAssertEqual(display.actionTitle, "重启")
            XCTAssertEqual(detail.display.presented(updateAvailable: true, canAutoUpgrade: true).title, "请重启环境后再试")
            XCTAssertFalse(detail.display.canRefresh)
            XCTAssertTrue(rt.plugins.proxy.forwarding(entry.id))
        }
    }

    func testConsoleChecksCapabilitiesAndIgnoresLateNavigation() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/cch-console-\(UUID().uuidString.prefix(12))")
        defer { removeFixture(root) }
        let (model, rt, entry) = try await fixture(at: root)
        defer { model.shutdownControl() }
        let service = PluginTestService()
        defer { service.stop(rt) }
        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: "demo"))
        try await service.start(rt, entry: entry)
        model.hostHooks.isAppActive = { true }
        model.hostHooks.isMainWindowKey = { true }
        model.tab = .overview
        model.serviceID = "magpie"
        let console = rt.plugins.console
        let legacy = try XCTUnwrap(rt.plugins.providerAccess())
        XCTAssertTrue(console.canReload(legacy.key.vm))
        console.requestReload(legacy.key.vm)
        XCTAssertTrue(console.canReload(legacy.key.vm))
        XCTAssertFalse(console.canReload(UUID()))
        console.open(legacy, in: rt, model: model)
        XCTAssertFalse(rt.guest.hasPendingRequests)
        XCTAssertEqual(ConsoleAction(supported: false, canUpgrade: true, opening: false, failure: nil), .restart)
        XCTAssertEqual(ConsoleAction(supported: false, canUpgrade: false, opening: false, failure: nil), .upgradeSystem)
        rt.plugins.receivePing(["guestd_boot_id": .string(String(repeating: "a", count: 32)),
                                "plugin_sync_generation": .unsigned(1), "plugin_sweep_state": .string("clean"),
                                "capabilities": .array([.string("plugin_host"), .string("plugin_web_v1")])],
                               scheduleReconcile: false)
        let source = try XCTUnwrap(rt.plugins.providerAccess())
        for step in 0..<3 {
            console.open(source, in: rt, model: model)
            console.open(source, in: rt, model: model)
            XCTAssertEqual(console.opening, source.key)
            let frame = try await service.nextSync()
            XCTAssertEqual(frame["op"] as? String, "plugin_web_open")
            XCTAssertEqual(frame["instance_id"] as? String, source.key.instance)
            if step == 1 {
                model.serviceID = nil
                model.serviceID = "magpie"
            }
            var reply: [String: Any] = ["id": try XCTUnwrap(frame["id"]), "ok": step != 0]
            if step == 0 { reply["code"] = "unsupported" }
            rt.guest.handle(try JSONSerialization.data(withJSONObject: reply))
            for _ in 0..<100 where console.opening != nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertNil(console.opening)
            XCTAssertEqual(model.visibleTab, step == 2 ? .browser : .overview)
            if step == 0 {
                XCTAssertEqual(ConsoleAction(supported: true, canUpgrade: false, opening: false,
                                             failure: console.failure(for: source.key)), .update)
            }
        }
        XCTAssertTrue(model.clipboardPaused.contains(rt.id))
    }

    func testAcknowledgedInstallAndLiveRouteMustBothMatch() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/cch-source-\(UUID().uuidString.prefix(12))")
        defer { removeFixture(root) }
        let paths = CCHPaths(root: root)
        let (model, rt, entry) = try await fixture(at: root)
        defer { model.shutdownControl() }
        let id = rt.id
        let other = try XCTUnwrap(AccountID("other"))
        let alternate = try XCTUnwrap(model.runtime(other))
        let service = PluginTestService()
        defer { service.stop(rt) }
        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: "demo"))
        XCTAssertNil(rt.plugins.providerAccess())
        try await service.start(rt, entry: entry)
        XCTAssertEqual(rt.plugins.providerAccess()?.key.supported, false)
        let boot = String(repeating: "a", count: 32)
        rt.plugins.receivePing(["guestd_boot_id": .string(boot), "plugin_sync_generation": .unsigned(1),
                                "plugin_sweep_state": .string("clean"),
                                "capabilities": .array([.string("plugin_host"), .string("plugin_manage_v1")])],
                               scheduleReconcile: false)
        let first = try XCTUnwrap(rt.plugins.providerAccess())
        XCTAssertTrue(first.key.supported)
        XCTAssertTrue(first.matches(rt))
        XCTAssertFalse(first.matches(alternate))
        model.selectedID = other
        do {
            _ = try await first.read(.inspect, from: rt) { model.selected === rt }
            XCTFail("sent a read for the previous selection")
        } catch { XCTAssertEqual(error as? ProviderReadError, .unavailable) }
        XCTAssertFalse(rt.guest.hasPendingRequests)
        model.selectedID = id
        func running(_ plugin: String, instance: String) throws {
            let line = try JSONSerialization.data(withJSONObject: [
                "event": "plugin_state", "guestd_boot_id": boot, "id": plugin,
                "sync_generation": 10, "state": "running", "instance_id": instance
            ])
            guard case .event(let event) = GuestProtocol.decode(line: line) else { return XCTFail() }
            rt.plugins.receive(event)
        }
        try running("unrelated", instance: String(repeating: "d", count: 32))
        XCTAssertEqual(rt.plugins.providerAccess()?.key, first.key)
        let saved = rt.store.pluginLibrary
        let manifest = try PluginArtifactStore.manifest(for: entry, in: paths)
        rt.store.pluginLibrary?.plugins[0] = PluginLibrary.Entry(manifest: manifest, sha256: entry.sha256,
                                                               treeSHA256: String(repeating: "0", count: 64),
                                                               source: .local, now: Date())
        XCTAssertNil(rt.plugins.providerAccess())
        rt.store.pluginLibrary = saved
        XCTAssertEqual(rt.plugins.providerAccess()?.key, first.key)
        let pending = Task {
            try await first.read(.recheck, from: rt) { rt.plugins.providerAccess()?.key == first.key }
        }
        for _ in 0..<100 where !rt.guest.hasPendingRequests { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(rt.guest.hasPendingRequests)
        try running(entry.id, instance: String(repeating: "c", count: 32))
        rt.guest.handle(Data(#"{"id":"2","ok":true,"body":{"revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","models":"empty","complete":true,"total":0,"providers":[]}}"#.utf8))
        do { _ = try await pending.value; XCTFail("accepted replaced instance") }
        catch { XCTAssertEqual(error as? ProviderReadError, .unavailable) }
        let second = try XCTUnwrap(rt.plugins.providerAccess())
        XCTAssertNotEqual(first.key.instance, second.key.instance)
        XCTAssertFalse(first.matches(rt))
        rt.readyVM = UUID()
        XCTAssertFalse(second.matches(rt))
        rt.readyVM = second.key.vm
        rt.netGate.close()
        XCTAssertFalse(second.matches(rt))
        rt.plugins.networkChanged(generation: rt.netGate.open())
        let renewed = try XCTUnwrap(rt.plugins.providerAccess())
        XCTAssertNotEqual(second.key.network, renewed.key.network)
        XCTAssertFalse(second.matches(rt))
        XCTAssertTrue(renewed.matches(rt))
        rt.guest.close()
        XCTAssertFalse(renewed.matches(rt))
        XCTAssertNil(rt.plugins.providerAccess())
    }

    func testMountedDetailTracksLatest503StageAndSource() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/cch-incident-\(UUID().uuidString.prefix(12))")
        defer { removeFixture(root) }
        let (model, rt, entry) = try await fixture(at: root)
        defer { model.shutdownControl() }
        let service = PluginTestService()
        defer { service.stop(rt) }
        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: "demo"))
        try await service.start(rt, entry: entry)
        let proxy = rt.plugins.proxy
        let credential = try XCTUnwrap(PluginSecrets(paths: rt.paths).load(rt.id, plugin: entry.id))
        let probe = PluginConnectionTest(credential: credential, proxy: proxy, revision: try XCTUnwrap(proxy.revision(for: credential)))
        service.respond(.init(listCode: 503, code: 503))
        do {
            _ = try await probe.request(model: "claude-sonnet-4-6", deadline: .now + .seconds(3))
            XCTFail("expected upstream refusal")
        } catch PluginConnectionTest.Failure.http(503, .upstream) {}

        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApp.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let card = ExtensionsCard(rt: rt, serviceID: entry.id)
        let host = NSHostingView(rootView: card.environmentObject(model))
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 700, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func check(_ stage: PluginLoopbackProxy.Incident.Stage, _ reason: PluginHTTP.Unavailable) async throws {
            XCTAssertEqual(proxy.incident(entry.id)?.stage, stage)
            XCTAssertEqual(proxy.incident(entry.id)?.reason, reason)
            let suffix = " · \(stage.rawValue) · \(reason.message)"
            var lines = [String]()
            func visit(_ node: AnyObject, depth: Int) {
                guard depth < 40 else { return }
                if node.accessibilityRole?() == .staticText, let element = node as? NSObject,
                   element.responds(to: NSSelectorFromString("accessibilityValue")),
                   let value = element.perform(NSSelectorFromString("accessibilityValue"))?.takeUnretainedValue() as? String,
                   value.contains("最近一次 503") { lines.append(value) }
                for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject, depth: depth + 1) }
            }
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                lines.removeAll()
                visit(host, depth: 0)
                if lines.count == 1 && lines[0].hasSuffix(suffix) { break }
            }
            XCTAssertEqual(lines.count, 1)
            XCTAssertTrue(lines.first?.hasSuffix(suffix) == true, "expected \(suffix), saw \(lines)")
        }

        // A regular client can still reach the listener when a new activation test would refuse to start.
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        func query(_ reason: PluginHTTP.Unavailable) async throws {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(credential.hostPort)/v1/models"))
            var request = URLRequest(url: url, timeoutInterval: 3)
            request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
            let (_, response) = try await client.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
            try await check(.models, reason)
        }
        try await check(.messages, .upstream)
        try await query(.upstream)
        rt.setNetConnectedForTesting(false)
        rt.netGate.close()
        rt.plugins.networkChanged(generation: nil)
        try await query(.offline)
        rt.setNetConnectedForTesting(true)
        rt.plugins.networkChanged(generation: rt.netGate.open())
        try await query(.upstream)
    }

    func testSubscriptionReadsDoNotProbeOrChangeHostSettingsBeforeOrAfterConnection() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/cch-sub-\(UUID().uuidString.prefix(12))")
        defer { removeFixture(root) }
        let (model, rt, entry) = try await fixture(at: root)
        defer { model.shutdownControl() }
        let settings = root.appendingPathComponent("home/.claude/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data(#"{"model":"sonnet"}"#.utf8)
        try original.write(to: settings)
        let service = PluginTestService()
        defer { service.stop(rt) }
        _ = try await model.plugins.enable(entry.id, selection: .init(accountFlag: "demo"))
        try await service.start(rt, entry: entry)
        rt.plugins.receivePing(["guestd_boot_id": .string(String(repeating: "a", count: 32)),
                                "plugin_sync_generation": .unsigned(1), "plugin_sweep_state": .string("clean"),
                                "capabilities": .array([.string("plugin_host"), .string("plugin_manage_v1")])],
                               scheduleReconcile: false)
        let source = try XCTUnwrap(rt.plugins.providerAccess())
        let detail = ProviderDetailModel()
        defer { detail.stop() }
        detail.start { action in
            try await source.read(action, from: rt) { model.selected === rt }
        }

        func reply(complete: Bool) async throws {
            let request = try await service.nextSync()
            XCTAssertEqual(request["op"] as? String, "plugin_manage")
            XCTAssertEqual(request["action"] as? String, "recheck")
            XCTAssertEqual(request["instance_id"] as? String, source.key.instance)
            let row: [String: Any] = ["id": String(repeating: "e", count: 32), "name": "Claude Code",
                                      "kind": "subscription", "enabled": true, "source": "discovered", "model_count": 16]
            let body: [String: Any] = ["complete": complete, "total": 1, "models": "available",
                                       "revision": String(repeating: "d", count: 32), "providers": [row]]
            rt.guest.handle(try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(request["id"]), "ok": true, "body": body
            ]))
            await detail.waitUntilIdle()
        }

        try await reply(complete: true)
        XCTAssertEqual(detail.display.subscriptionTitle, "已识别 Claude 订阅")
        XCTAssertEqual(service.counts.0, 0)
        XCTAssertEqual(service.counts.1, 0)
        XCTAssertTrue(try Data(contentsOf: settings) == original)
        _ = try await model.plugins.use(entry.id, selection: .init(accountFlag: "demo"))
        let active = try Data(contentsOf: settings)
        XCTAssertFalse(active == original)
        detail.refresh()
        try await reply(complete: false)
        XCTAssertEqual(detail.display.subscriptionTitle, "上次已识别 Claude 订阅")
        XCTAssertEqual(detail.display.notice, "刷新失败")
        XCTAssertTrue(try Data(contentsOf: settings) == active)
        XCTAssertEqual(service.counts.0, 1)
        XCTAssertEqual(service.counts.1, 1)
        _ = try model.plugins.unuse()
        let restored = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]
        XCTAssertEqual(restored?["model"] as? String, "sonnet")
        XCTAssertTrue((restored?["env"] as? [String: Any] ?? [:]).isEmpty)
        XCTAssertEqual(HostPluginActivation.snapshot(model.store.hostActivation, in: rt.paths), .absent)
    }

    private func install(_ paths: CCHPaths) async throws -> PluginLibrary.Entry {
        let data = #"{"schema":0,"id":"magpie","name":"Magpie","version":"0.1.0","arch":"linux-arm64","entry":"magpie","health":{"path":"/healthz"},"http":{"methods":["GET","POST"],"path_prefixes":["/v1/"],"response_types":["application/json","text/event-stream"],"extra_request_headers":["anthropic-version"]},"capabilities":["http","sse"]}"#
        let root = paths.root
        let manifest = root.appendingPathComponent("plugin.json")
        try Data(data.utf8).write(to: manifest)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: manifest.path)
        let executable = root.appendingPathComponent("magpie")
        var elf = Data(repeating: 0, count: 64)
        elf.replaceSubrange(0..<7, with: [0x7f, 69, 76, 70, 2, 1, 1])
        elf[16] = 2
        elf[18] = 183
        elf[20] = 1
        elf[52] = 64
        try elf.write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.environment = ["COPYFILE_DISABLE": "1"]
        tar.arguments = ["-czf", "fixture.tar.gz", "--format", "ustar", "plugin.json", "magpie"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        return try await PluginArtifactStore(paths: paths).addLocal(root.appendingPathComponent("fixture.tar.gz"))
    }
}
