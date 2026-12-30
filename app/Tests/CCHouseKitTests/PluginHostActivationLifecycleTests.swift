import CCHCore
import CryptoKit
import Foundation
import Virtualization
import XCTest
@testable import CCHouseKit

final class PluginHostActivationLifecycleTests: XCTestCase {
    private let account = AccountID("fixture")!
    private let plugin = "hello-http"
    private let bearer = PluginHostActivation.Key.authToken.rawValue
    /// Host settings before activation: model settings are stashed while the extension is in use.
    private let hostSettings: [String: Any] = [
        "env": ["ANTHROPIC_AUTH_TOKEN": "original", "ANTHROPIC_DEFAULT_OPUS_MODEL": "gateway/claude-opus"],
        "model": "gateway/claude-sonnet",
        "modelPicker": ["options": [["model": "gateway/claude-opus", "label": "Gateway Opus"]]],
    ]

    @MainActor
    func testStoppedListNeverAdvertisesActiveToLegacyClients() async throws {
        struct LegacyRow: Decodable {
            let account: AccountID
            let state: PluginPhase
            let enabled: Bool
            let active: Bool
        }
        try withStore { store, settingsURL in
            let instance = try installFixture(in: store)
            _ = try activate(in: store, instance: instance, settingsURL: settingsURL)
            let model = try AppModel(paths: store.paths, secrets: MemorySecretStore(), hostActivation: store.hostActivation)
            defer { model.shutdownControl() }
            let row = try XCTUnwrap(model.plugins.list().first?.accounts.first)
            XCTAssertEqual(row.ownership, .verified)
            XCTAssertEqual(row.runtimeAvailability, .stopped)
            let old = try JSONDecoder().decode(LegacyRow.self, from: JSONEncoder().encode(row))
            XCTAssertEqual(old.account, account)
            XCTAssertFalse(old.active)
            try FileManager.default.removeItem(at: settingsURL)
            let detached = try XCTUnwrap(model.plugins.list().first?.accounts.first)
            XCTAssertEqual(detached.ownership, .missing)
            XCTAssertFalse(detached.active)
            XCTAssertFalse(FileManager.default.fileExists(atPath: settingsURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.pluginHostActivationFile.path))
        }
    }

    @MainActor
    func testEligibilityMatchesTheGatewayPolicy() async throws {
        XCTAssertTrue(HostPluginActivation.canUse(try manifest().http))
        XCTAssertTrue(HostPluginActivation.canUse(try manifest(prefix: "/").http))
        XCTAssertFalse(HostPluginActivation.canUse(try manifest(method: "GET").http))
        XCTAssertFalse(HostPluginActivation.canUse(try manifest(prefix: "/v1/messages/").http))
        XCTAssertFalse(HostPluginActivation.canUse(try manifest(response: "application/json").http))
        XCTAssertFalse(HostPluginActivation.canUse(try manifest(header: "x-fixture").http))
        XCTAssertEqual(PluginManager.errorMessage(PluginControlError.hostInterfaceUnavailable), "此扩展不提供 Claude Code 接口")
    }

    @MainActor
    func testLaunchRevalidatesTheEnabledCredentialAndRestoresOnReplacement() async throws {
        try withStore { store, settingsURL in
            let instance = try installFixture(in: store)
            let credential = try activate(in: store, instance: instance, settingsURL: settingsURL)
            let activation = store.hostActivation
            let activated = try settingsDocument(settingsURL)
            XCTAssertNil(activated["model"])
            XCTAssertNil(activated["modelPicker"])
            XCTAssertNil((activated["env"] as? [String: Any])?["ANTHROPIC_DEFAULT_OPUS_MODEL"])
            let settingsBefore = try Data(contentsOf: settingsURL)
            var failures: [Error] = []
            PluginManager.recoverAtLaunch(store: store, failures: &failures)
            XCTAssertTrue(failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: settingsURL), settingsBefore)
            XCTAssertNotNil(try activation.active { HostPluginActivation.endpoint(for: $0, in: store.paths) })

            let secrets = PluginSecrets(paths: store.paths)
            XCTAssertEqual(try secrets.accountIDs(), [account])
            try secrets.uninstall(account, plugin: plugin)
            let replacement = try secrets.create(account, plugin: plugin, instance: instance)
            XCTAssertEqual(replacement.tokenVersion, credential.tokenVersion)
            XCTAssertNil(try activation.active { HostPluginActivation.endpoint(for: $0, in: store.paths) })
            PluginManager.recoverAtLaunch(store: store, failures: &failures)
            XCTAssertTrue(failures.isEmpty)
            XCTAssertEqual(try settingsDocument(settingsURL) as NSDictionary, hostSettings as NSDictionary)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.pluginHostActivationFile.path))
        }
    }

    @MainActor
    func testLaunchMigratesV3WithoutBootingOrReconnecting() async throws {
        for (selected, clear) in [(true, true), (false, true), (false, false)] {
            try withStore { store, settingsURL in
                let instance = try installFixture(in: store)
                let credential = try activate(in: store, instance: instance, settingsURL: settingsURL)
                let file = store.paths.pluginHostActivationFile
                var old = try settingsDocument(file)
                let probe = "claude-sonnet-5-6"
                old["version"] = 3
                old["model_digest"] = "sha256:" + PluginTreeDigest.hex(SHA256.hash(data: try JSONEncoder().encode(probe)))
                try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: old), to: file, mode: 0o600)
                var doc = try settingsDocument(settingsURL)
                var env = try XCTUnwrap(doc["env"] as? [String: String])
                env["ANTHROPIC_MODEL"] = probe
                doc["env"] = env
                if selected { doc["model"] = "opus" }
                try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: doc), to: settingsURL, mode: 0o600)

                var failures: [Error] = []
                for _ in 0..<2 { PluginManager.recoverAtLaunch(store: store, failures: &failures) }
                XCTAssertTrue(failures.isEmpty)
                var migrated = try settingsDocument(settingsURL)
                XCTAssertEqual(migrated["model"] as? String, selected ? "opus" : probe)
                XCTAssertNil(migrated["modelPicker"])
                XCTAssertNil((migrated["env"] as? [String: String])?["ANTHROPIC_MODEL"])
                XCTAssertTrue(try restoredToken(settingsURL) == credential.token)
                XCTAssertNil(try settingsDocument(file)["model_digest"])
                if clear {
                    migrated["model"] = nil
                    try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: migrated), to: settingsURL, mode: 0o600)
                }
                try store.hostActivation.unuse()
                var expected = hostSettings
                if clear { expected["model"] = nil }
                XCTAssertTrue(try settingsDocument(settingsURL) as NSDictionary == expected as NSDictionary)
            }
        }
    }

    @MainActor
    func testLaunchClearsActivationWhenEnableIntentWasDisabled() async throws {
        try withStore { store, settingsURL in
            let instance = try installFixture(in: store)
            _ = try activate(in: store, instance: instance, settingsURL: settingsURL)
            guard case .available(var settings) = AccountPluginSettings.read(account, in: store.paths) else {
                return XCTFail("Missing fixture settings")
            }
            settings.plugins[plugin] = .init(enabled: false)
            try settings.write(account, in: store.paths)
            var failures: [Error] = []
            PluginManager.recoverAtLaunch(store: store, failures: &failures)
            XCTAssertTrue(failures.isEmpty)
            XCTAssertEqual(try settingsDocument(settingsURL) as NSDictionary, hostSettings as NSDictionary)
            XCTAssertNotNil(try PluginSecrets(paths: store.paths).load(account, plugin: plugin))
        }
    }

    func testCommittedAccountDeleteRestoresHostSettings() throws {
        try withStore { store, settingsURL in
            let instance = try installFixture(in: store)
            _ = try activate(in: store, instance: instance, settingsURL: settingsURL)
            try store.delete(account)
            XCTAssertEqual(try settingsDocument(settingsURL) as NSDictionary, hostSettings as NSDictionary)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.pluginHostActivationFile.path))
            XCTAssertNil(try PluginSecrets(paths: store.paths).load(account, plugin: plugin))
        }
    }

    func testUseFailureMessagesNameTheSettingsFileWithoutTokens() throws {
        let local = "http://127.0.0.1:3425"
        let refusal = "~/.claude/settings.json 已设置 ANTHROPIC_BASE_URL=\(local)。如要备份并切换，请运行 cch plugin use \(plugin) -a \(account.rawValue) --force；停止使用时会自动还原。"
        let loopback = HostPluginActivation.UseFailure(
            reason: .loopbackInUse(local, stashKeys: ["ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_SMALL_FAST_MODEL"]),
            port: 41001, plugin: plugin, account: account)
        XCTAssertEqual(loopback.message, refusal + """

        同时暂存，停止使用时还原：ANTHROPIC_DEFAULT_SONNET_MODEL、ANTHROPIC_SMALL_FAST_MODEL
        """)
        // The CLI names every stashed setting.
        let many = ["ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
                    "ANTHROPIC_MODEL", "model", "modelOverrides", "modelPicker"]
        let all = HostPluginActivation.UseFailure(reason: .loopbackInUse(local, stashKeys: many), port: 41001, plugin: plugin,
                                                  account: account)
        XCTAssertEqual(all.message, refusal + "\n同时暂存，停止使用时还原：" + many.joined(separator: "、"))
        XCTAssertEqual(HostPluginActivation.UseFailure(reason: .loopbackInUse(local, stashKeys: []), port: 41001, plugin: plugin,
                                                       account: account).message, refusal)
        XCTAssertEqual(HostPluginActivation.UseFailure.stashNotice(many, limit: 5),
                       "同时暂存，停止使用时还原：ANTHROPIC_DEFAULT_HAIKU_MODEL、ANTHROPIC_DEFAULT_OPUS_MODEL、ANTHROPIC_DEFAULT_SONNET_MODEL、ANTHROPIC_MODEL、model 等 7 项")
        XCTAssertEqual(HostPluginActivation.UseFailure.stashNotice(Array(many.prefix(5)), limit: 5),
                       "同时暂存，停止使用时还原：" + many.prefix(5).joined(separator: "、"))
        let foreign = HostPluginActivation.UseFailure(reason: .foreignActivation, port: 41001, plugin: plugin, account: account)
        XCTAssertEqual(foreign.message, PluginHostActivation.Failure.foreignActivation.description)
        XCTAssertFalse(foreign.message.contains("ANTHROPIC_BASE_URL"))
        for reason in [PluginHostActivation.Failure.conflict("apiKeyHelper"), .unsafeSettings] {
            let message = HostPluginActivation.UseFailure(reason: reason, port: 41001, plugin: plugin, account: account).message
            XCTAssertTrue(message.hasPrefix(reason.description + "\n\n"), message)
            XCTAssertTrue(message.contains("ANTHROPIC_BASE_URL=http://127.0.0.1:41001\n"), message)
            XCTAssertFalse(message.contains("cchp_"), message)
        }
        for reason in [PluginHostActivation.Failure.changed, .io, .invalidState] {
            XCTAssertEqual(HostPluginActivation.UseFailure(reason: reason, port: 41001, plugin: plugin, account: account).message,
                           reason.description)
        }
    }

    @MainActor
    func testInvalidatedActivationRestoresTheReplacedLoopback() async throws {
        try withStore { store, settingsURL in
            let instance = try installFixture(in: store)
            let original: [String: Any] = ["env": ["ANTHROPIC_BASE_URL": "http://localhost:3425", bearer: "local-proxy-token",
                                                   "ANTHROPIC_DEFAULT_OPUS_MODEL": "gateway/claude-opus"],
                                           "model": "gateway/claude-sonnet"]
            try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: original), to: settingsURL, mode: 0o600)
            let credential = try PluginSecrets(paths: store.paths).create(account, plugin: plugin, instance: instance)
            let reference = PluginHostActivation.Reference(account: account, accountInstanceUUID: instance,
                                                           pluginID: plugin, tokenVersion: credential.tokenVersion)
            let endpoint = PluginHostActivation.Endpoint(port: credential.hostPort, token: credential.token)
            let lookup = { HostPluginActivation.endpoint(for: $0, in: store.paths) }
            XCTAssertThrowsError(try store.hostActivation.use(reference, endpoint: endpoint, lookup: lookup)) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .loopbackInUse("http://localhost:3425",
                                                                                         stashKeys: ["ANTHROPIC_DEFAULT_OPUS_MODEL", "model"]))
            }
            XCTAssertEqual(try store.hostActivation.use(reference, endpoint: endpoint, lookup: lookup,
                                                        replacingLoopback: "http://localhost:3425").stashedKeys,
                           ["ANTHROPIC_DEFAULT_OPUS_MODEL", "model"])
            XCTAssertEqual(try restoredToken(settingsURL), credential.token)

            try PluginSecrets(paths: store.paths).uninstall(account, plugin: plugin)
            var failures: [Error] = []
            PluginManager.recoverAtLaunch(store: store, failures: &failures)
            XCTAssertTrue(failures.isEmpty)
            let restored = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? NSDictionary
            XCTAssertEqual(restored, original as NSDictionary)
        }
    }

    private func manifest(method: String = "POST", prefix: String = "/v1/", response: String = "text/event-stream",
                          header: String = "anthropic-version") throws -> PluginManifest {
        let fields: [String: Any] = [
            "schema": 0, "id": plugin, "name": "Hello HTTP", "version": "0.1.0", "arch": "linux-arm64",
            "entry": "bin/hello-http", "health": ["path": "/healthz"], "capabilities": ["http", "sse"],
            "http": ["methods": [method], "path_prefixes": [prefix],
                     "response_types": [response], "extra_request_headers": [header]],
        ]
        return try PluginManifest.decode(JSONSerialization.data(withJSONObject: fields))
    }

    private func withStore(_ body: (AccountStore, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("home")
        let paths = CCHPaths(root: root.appendingPathComponent("data"))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let activation = PluginHostActivation(paths: paths, home: home)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore(), hostActivation: activation)
        try store.prepareDirectories()
        try body(store, home.appendingPathComponent(".claude/settings.json"))
    }

    private func installFixture(in store: AccountStore) throws -> UUID {
        let paths = store.paths
        let artifacts = PluginArtifactStore(paths: paths)
        let lease = try artifacts.tryLibraryLock()
        defer { withExtendedLifetime(lease) {} }
        var library = PluginLibrary()
        let digest = String(repeating: "1", count: 64)
        library.plugins = [try .init(manifest: manifest(), sha256: digest, treeSHA256: digest, source: .local, now: Date())]
        try artifacts.writeLibrary(library, in: lease.directory)
        try FileManager.default.createDirectory(at: paths.accountDir(account), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let config = AccountConfig(id: account, displayName: "Fixture", macAddress: "02:00:00:00:00:02",
                                   cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                   machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString())
        try FileOps.writeAtomically(config.encoded(), to: paths.configFile(account), mode: 0o600)
        var settings = AccountPluginSettings()
        settings.plugins[plugin] = .init(enabled: true)
        try settings.write(account, in: paths)
        return settings.accountInstanceUUID
    }

    private func activate(in store: AccountStore, instance: UUID, settingsURL: URL) throws -> PluginCredential {
        let previous = try JSONSerialization.data(withJSONObject: hostSettings)
        try FileOps.writeAtomically(previous, to: settingsURL, mode: 0o600)
        let credential = try PluginSecrets(paths: store.paths).create(account, plugin: plugin, instance: instance)
        let reference = PluginHostActivation.Reference(account: account, accountInstanceUUID: instance,
                                                       pluginID: plugin, tokenVersion: credential.tokenVersion)
        try store.hostActivation.use(reference, endpoint: .init(port: credential.hostPort, token: credential.token)) {
            HostPluginActivation.endpoint(for: $0, in: store.paths)
        }
        return credential
    }

    private func restoredToken(_ url: URL) throws -> String? {
        try (settingsDocument(url)["env"] as? [String: Any])?[bearer] as? String
    }

    private func settingsDocument(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }
}
