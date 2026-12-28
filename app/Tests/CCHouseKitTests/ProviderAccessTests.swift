import AppKit
import CCHCore
import XCTest
@testable import CCHouseKit

@MainActor
final class ProviderAccessTests: XCTestCase {
    /// The guest sync is simulated. The artifact, listener and generation gates are real.
    func testAcknowledgedInstallAndLiveRouteMustBothMatch() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/private/tmp/cch-source-\(UUID().uuidString.prefix(12))")
        defer { try? FileManager.default.removeItem(at: root) }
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
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.runtime(id))
        let alternate = try XCTUnwrap(model.runtime(other))
        model.selectedID = id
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

    private func install(_ paths: CCHPaths) async throws -> PluginLibrary.Entry {
        let data = #"{"schema":0,"id":"magpie","name":"Magpie","version":"0.1.0","arch":"linux-arm64","entry":"magpie","health":{"path":"/healthz"},"http":{"methods":["GET"],"path_prefixes":["/"],"response_types":["text/plain"]},"capabilities":["http"]}"#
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
