@testable import CCHCore
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class NodeSheetSwapRelayTests: XCTestCase {
    private func makeFixture(
        secret: ProxySecret,
        lastProbeIP: String? = "203.0.113.42",
        location: String = "Los Angeles, US",
        secretStoreKind: SecretStoreKind = .memory
    ) throws -> (model: AppModel, runtime: AccountRuntime, root: URL) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-swap-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let secrets: SecretStore = secretStoreKind == .file ? FileSecretStore(root: root) : MemorySecretStore()
        let store = AccountStore(paths: paths, secrets: secrets)
        try store.prepareDirectories()

        let id = AccountID("work")!
        let exitSpec = try NodeURI.parse(secret.exit).get()
        let probe: AccountConfig.Probe? = lastProbeIP.map {
            AccountConfig.Probe(ip: $0, location: location, isp: "Residential ISP", latencyMs: 120, checkedAt: Date())
        }
        let config = AccountConfig(
            id: id,
            displayName: "工作环境",
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 3072,
            network: .fixedNode,
            proxy: AccountStore.proxyBlock(id: id, node: exitSpec, secret: secret),
            lastProbe: probe,
            machineIdB64: "AAAA"
        )
        try store.save(config)
        try secrets.save(secret, for: id)

        let model = try AppModel(paths: paths, secrets: secrets)
        let rt = try XCTUnwrap(model.runtime(id))
        return (model, rt, root)
    }

    private func dispose(_ model: AppModel, _ root: URL) {
        model.shutdownControl()
        try? FileManager.default.removeItem(at: root)
    }

    private func waitForWizardPhase(_ wizard: NodeWizard, timeout: TimeInterval = 3.0, matching: @escaping (NodeWizard.Phase) -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if matching(wizard.phase) { return }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    func testSwapRelayPreservesExitVerbatimAndSuppressesRegionWarningWhenIPMatches() async throws {
        let originalExit = "socks5://exit_user:Sup3rS3cr3tExit!@198.51.100.77:6159"
        let originalFront = "trojan://old_front_pass@198.51.100.10:443"
        let newFront = "vless://9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d@relay.example.com:443?security=reality&pbk=PubKey"
        let (model, rt, root) = try makeFixture(secret: ProxySecret(exit: originalExit, front: originalFront), lastProbeIP: "203.0.113.42")
        defer { dispose(model, root) }

        let wizard = NodeWizard(model: model, kind: .replace(rt), prefill: nil)
        XCTAssertEqual(wizard.flavor, .replace)
        XCTAssertTrue(wizard.canSwapRelayOnly)
        XCTAssertTrue(wizard.hadExistingFront)
        // Default mode is full replace with region-change warning.
        XCTAssertEqual(wizard.replacePath, .replaceExit)
        XCTAssertEqual(wizard.spec.showReplacePathPicker, true)
        XCTAssertNotNil(wizard.spec.warning)

        // Switch to swap-relay-only: existing exit credentials must NEVER be populated into wizard.exit.
        wizard.replacePath = .swapRelay
        XCTAssertTrue(wizard.isSwapRelayOnly)
        XCTAssertEqual(wizard.exit, "")
        XCTAssertFalse(wizard.preservedExitSummary.contains("Sup3rS3cr3tExit!"))
        XCTAssertTrue(wizard.preservedExitSummary.contains("203.0.113.42"))
        XCTAssertNil(wizard.spec.warning)
        XCTAssertFalse(wizard.canRunCheck)

        wizard.resolveDialIP = { host in
            XCTAssertEqual(host, "relay.example.com")
            return DialIP.Resolved(ip: "198.51.100.88", source: "test")
        }

        let probedSecrets = LockBox<[ProxySecret]>([])
        wizard.runProbe = { secret, _, onStep in
            probedSecrets.append(secret)
            await onStep(.connectivity, .ok("95ms"))
            await onStep(.stableIP, .ok("Los Angeles, US"))
            await onStep(.dns, .ok("正常"))
            return ProxyProbe.Result(ip: "203.0.113.42", location: "Los Angeles, US", isp: "Residential ISP", latencyMs: 95)
        }

        wizard.front = newFront
        wizard.saveRelayAsPreset = true
        wizard.newRelayPresetName = "东京中转"
        XCTAssertTrue(wizard.canRunCheck)

        wizard.runCheck()
        await waitForWizardPhase(wizard) { $0 == .passed }
        XCTAssertEqual(wizard.phase, .passed)

        // Probed secret keeps original exit verbatim and pins dial_ip on the new front.
        let probed = try XCTUnwrap(probedSecrets.value.first)
        XCTAssertEqual(probed.exit, originalExit)
        XCTAssertEqual(probed.front, NodeURI.withDialIP(newFront, ip: "198.51.100.88"))

        // Matching exit IP suppresses region-change warning and shows green confirmation.
        XCTAssertNil(wizard.spec.warning)
        XCTAssertEqual(wizard.spec.exitIPVerification?.tone, .unchanged)
        XCTAssertTrue(wizard.spec.exitIPVerification?.message.contains("203.0.113.42") == true)

        // Apply persists verbatim exit + new front, and saves the opted-in preset.
        wizard.apply()
        let stored = try XCTUnwrap(try model.store.secrets.load(rt.id))
        XCTAssertEqual(stored.exit, originalExit)
        XCTAssertEqual(stored.front, NodeURI.withDialIP(newFront, ip: "198.51.100.88"))
        XCTAssertEqual(rt.config.proxy?.mode, "two_hop")
        XCTAssertEqual(model.relayPresetSummaries.count, 1)
        XCTAssertEqual(model.relayPresetSummaries.first?.name, "东京中转")
        XCTAssertEqual(try model.relayPresetURI(for: try XCTUnwrap(model.relayPresetSummaries.first?.id)), newFront)
    }

    func testSwapRelayDriftedExitIPSurfacesExplicitWarning() async throws {
        let originalExit = "socks5://user:pass@198.51.100.77:6159"
        let (model, rt, root) = try makeFixture(secret: ProxySecret(exit: originalExit, front: nil), lastProbeIP: "203.0.113.42")
        defer { dispose(model, root) }

        let wizard = NodeWizard(model: model, kind: .replace(rt), prefill: nil)
        wizard.replacePath = .swapRelay
        wizard.front = "socks5://relay_u:relay_p@198.51.100.50:1080"
        wizard.runProbe = { _, _, onStep in
            await onStep(.connectivity, .ok("110ms"))
            await onStep(.stableIP, .ok("Tokyo, JP"))
            await onStep(.dns, .ok("正常"))
            return ProxyProbe.Result(ip: "198.51.100.250", location: "Tokyo, JP", isp: "Other ISP", latencyMs: 110)
        }

        wizard.runCheck()
        await waitForWizardPhase(wizard) { $0 == .passed }
        XCTAssertEqual(wizard.phase, .passed)
        XCTAssertNil(wizard.spec.warning)
        let verification = try XCTUnwrap(wizard.spec.exitIPVerification)
        XCTAssertEqual(verification.tone, .drifted)
        XCTAssertTrue(verification.message.contains("198.51.100.250"))
        XCTAssertTrue(verification.message.contains("203.0.113.42"))
    }

    func testSwapRelayClearingFrontTransitionsTwoHopToSinglePreservingExit() async throws {
        let originalExit = "socks5://exit_user:pass_keep_me@198.51.100.77:6159"
        let originalFront = "trojan://front_pass@198.51.100.10:443"
        let (model, rt, root) = try makeFixture(secret: ProxySecret(exit: originalExit, front: originalFront), lastProbeIP: "203.0.113.42")
        defer { dispose(model, root) }
        XCTAssertEqual(rt.config.proxy?.mode, "two_hop")

        let wizard = NodeWizard(model: model, kind: .replace(rt), prefill: nil)
        wizard.replacePath = .swapRelay
        XCTAssertTrue(wizard.hadExistingFront)
        wizard.clearFrontRelay = true
        XCTAssertTrue(wizard.canRunCheck)

        let probedSecrets = LockBox<[ProxySecret]>([])
        wizard.runProbe = { secret, _, onStep in
            probedSecrets.append(secret)
            await onStep(.connectivity, .ok("80ms"))
            await onStep(.stableIP, .ok("Los Angeles, US"))
            await onStep(.dns, .ok("正常"))
            return ProxyProbe.Result(ip: "203.0.113.42", location: "Los Angeles, US", isp: "Residential ISP", latencyMs: 80)
        }

        wizard.runCheck()
        await waitForWizardPhase(wizard) { $0 == .passed }
        XCTAssertEqual(wizard.phase, .passed)
        XCTAssertEqual(probedSecrets.value.first, ProxySecret(exit: originalExit, front: nil))
        XCTAssertEqual(wizard.spec.exitIPVerification?.tone, .unchanged)

        wizard.apply()
        let stored = try XCTUnwrap(try model.store.secrets.load(rt.id))
        XCTAssertEqual(stored, ProxySecret(exit: originalExit, front: nil))
        XCTAssertEqual(rt.config.proxy?.mode, "single")
    }

    func testSelectingSavedRelayPresetPopulatesFrontCleanly() throws {
        let (model, rt, root) = try makeFixture(secret: ProxySecret(exit: "socks5://198.51.100.77:6159"))
        defer { dispose(model, root) }

        let relayURI = "trojan://secret-token-xyz@198.51.100.33:443"
        let preset = try model.saveRelayPreset(name: "新加坡中转", uri: relayURI)
        XCTAssertFalse(preset.pickerLabel.contains("secret-token-xyz"))

        let wizard = NodeWizard(model: model, kind: .replace(rt), prefill: nil)
        wizard.replacePath = .swapRelay
        wizard.selectRelayPreset(preset.id)
        XCTAssertEqual(wizard.selectedRelayPresetID, preset.id)
        XCTAssertEqual(wizard.front, relayURI)
        XCTAssertFalse(wizard.saveRelayAsPreset)
        XCTAssertTrue(wizard.canRunCheck)

        // Editing front manually detaches from the saved preset so saving as a new preset is offered again.
        wizard.front = "trojan://another-token@198.51.100.34:443"
        XCTAssertNil(wizard.selectedRelayPresetID)
    }

    func testHostDirectDescriptionExplicitlyNotesNoKillSwitch() {
        let desc = NodeSheetSpec.modeDescription(for: .hostDirect)
        XCTAssertTrue(desc.contains("无断网保护"))
        XCTAssertTrue(desc.contains("Mac 出口 IP"))
    }

    func testDiagnosticsExporterNeverLeaksRelayPresetSecrets() throws {
        let secretToken = "ultra-secret-relay-uuid-778899"
        let relayHost = "private-relay-secret.invalid"
        let relayURI = "vless://\(secretToken)@\(relayHost):443?security=reality&pbk=PrivateKeyXYZ"

        let (model, rt, root) = try makeFixture(
            secret: ProxySecret(exit: "socks5://198.51.100.77:6159", front: relayURI),
            secretStoreKind: .file
        )
        defer { dispose(model, root) }

        _ = try model.saveRelayPreset(name: "私密东京中转", uri: relayURI)
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.store.paths.relayPresetsFile.path))

        var exporter = DiagnosticsExporter(
            paths: model.store.paths,
            accounts: [.init(config: rt.config, vmState: "stopped", netConnected: false,
                             lastError: nil, claudeLoggedIn: nil, claudePlan: nil)],
            secretStore: .file,
            appVersion: "0.1.38",
            appBuild: "1"
        )
        exporter.routingTable = { "" }

        let out = root.appendingPathComponent("diag-out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try exporter.collect(into: out)

        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: out, includingPropertiesForKeys: [.isRegularFileKey]))
        var fileCount = 0
        for case let fileURL as URL in enumerator {
            guard (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            fileCount += 1
            let content = String(decoding: try Data(contentsOf: fileURL), as: UTF8.self)
            XCTAssertFalse(content.contains(secretToken), "leaked token in \(fileURL.lastPathComponent)")
            XCTAssertFalse(content.contains(relayHost), "leaked relay host in \(fileURL.lastPathComponent)")
            XCTAssertFalse(content.contains("PrivateKeyXYZ"), "leaked pbk in \(fileURL.lastPathComponent)")
            XCTAssertFalse(content.contains("私密东京中转"), "leaked preset name in \(fileURL.lastPathComponent)")
        }
        XCTAssertGreaterThan(fileCount, 0)
    }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { self.storage = value }

    var value: Value { lock.withLock { storage } }

    func append<Element>(_ element: Element) where Value == [Element] {
        lock.withLock { storage.append(element) }
    }
}
