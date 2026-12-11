import Darwin
import Foundation
import XCTest
@testable import CCHCore

final class PluginHostActivationTests: XCTestCase {
    private let base = PluginHostActivation.Key.baseURL.rawValue
    private let auth = PluginHostActivation.Key.authToken.rawValue
    private let api = PluginHostActivation.Key.apiKey.rawValue
    private let first = PluginHostActivation.Reference(account: AccountID("first")!, accountInstanceUUID: UUID(),
                                                        pluginID: "hello-http", tokenVersion: 1)
    private let second = PluginHostActivation.Reference(account: AccountID("second")!, accountInstanceUUID: UUID(),
                                                         pluginID: "hello-http", tokenVersion: 1)
    private let firstEndpoint = PluginHostActivation.Endpoint(port: 41001, token: "cchp_" + String(repeating: "A", count: 43))
    private let secondEndpoint = PluginHostActivation.Endpoint(port: 41002, token: "cchp_" + String(repeating: "B", count: 43))

    func testMissingSettingsAndPrivateState() throws {
        try withFixture { fixture in
            let activation = fixture.activation
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.settings.path))
            try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let document = try fixture.readSettings()
            XCTAssertEqual(Set(document.keys), ["env"])
            XCTAssertEqual(document["env"] as? [String: String], [base: firstEndpoint.baseURL, auth: firstEndpoint.token])
            XCTAssertEqual(try mode(fixture.settings), 0o600)
            XCTAssertEqual(try mode(fixture.paths.secretsDir), 0o700)
            XCTAssertEqual(try mode(fixture.paths.pluginHostActivationDir), 0o700)
            XCTAssertEqual(try mode(fixture.paths.pluginHostActivationFile), 0o600)
            let bytes = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("cchp_"))
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(record["version"] as? Int, 1)
            XCTAssertEqual(record["account"] as? String, first.account.rawValue)
            XCTAssertEqual(record["account_instance_uuid"] as? String, first.accountInstanceUUID.uuidString)
            XCTAssertEqual(record["plugin_id"] as? String, first.pluginID)
            XCTAssertEqual(record["token_version"] as? Int, 1)
            XCTAssertEqual(record["settings_path"] as? String, fixture.settings.path)
            let applied = try XCTUnwrap(record["applied"] as? [String: String])
            XCTAssertEqual(Set(applied.keys), [base, auth, api])
            XCTAssertTrue(applied.values.allSatisfy { $0.count == 71 && $0.hasPrefix("sha256:") })
            XCTAssertEqual(try activation.active(lookup: endpoint(for:)), first)
            let offline = PluginHostActivation(paths: fixture.paths, home: fixture.home)
            XCTAssertEqual(try offline.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings()["env"] as? [String: String], [:])
            XCTAssertNil(try offline.unuse())
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
        }
    }

    func testSwitchPreservesOriginalSnapshotAndUnrelatedKeys() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token", api: "original-key", "KEEP": "1"],
                                           "other": ["number": 0.125, "enabled": true, "null": NSNull()]]
            try fixture.writeSettings(original)
            XCTAssertEqual(chmod(fixture.settings.path, 0o644), 0)
            let activation = fixture.activation
            try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            XCTAssertEqual(try mode(fixture.settings), 0o600)
            let activated = try String(contentsOf: fixture.settings, encoding: .utf8)
            XCTAssertTrue(activated.hasPrefix("{\n "))
            XCTAssertTrue(activated.hasSuffix("\n}\n"))
            XCTAssertNil(try fixture.readSettingsEnv()[api])
            let beforeSwitch = try fixture.readState()
            let previous = try XCTUnwrap(beforeSwitch["previous"] as? [String: [String: Any]])
            XCTAssertEqual(previous[auth]?["value"] as? String, "original-token")
            XCTAssertEqual(previous[api]?["value"] as? String, "original-key")
            try activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            let afterSwitch = try fixture.readState()
            XCTAssertEqual(beforeSwitch["previous"] as? NSDictionary, afterSwitch["previous"] as? NSDictionary)
            XCTAssertEqual(try fixture.readSettingsEnv()[base] as? String, secondEndpoint.baseURL)
            XCTAssertEqual(try fixture.readSettingsEnv()[auth] as? String, secondEndpoint.token)
            XCTAssertEqual(try activation.active(lookup: endpoint(for:)), second)
            XCTAssertNil(try activation.unuse { $0 == first })
            // An editor can change the mode again while the activation is in use.
            XCTAssertEqual(chmod(fixture.settings.path, 0o644), 0)
            XCTAssertEqual(try activation.unuse()?.keptKeys, [])
            let restored = try String(contentsOf: fixture.settings, encoding: .utf8)
            XCTAssertTrue(restored.hasPrefix("{\n "))
            XCTAssertTrue(restored.hasSuffix("\n}\n"))
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
            XCTAssertEqual(try mode(fixture.settings), 0o600)
        }
    }

    func testAnotherDataRootCannotReplaceAnActiveHostEndpoint() throws {
        try withFixture { fixture in
            let other = Fixture(paths: CCHPaths(root: fixture.paths.root.deletingLastPathComponent()
                .appendingPathComponent("other-data")), home: fixture.home)
            try DataLayout.prepare(other.paths.root)
            let original = ["env": [base: "original-host", auth: "original-token"]]
            try fixture.writeSettings(original)
            try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            let firstState = try Data(contentsOf: fixture.paths.pluginHostActivationFile)

            try assertRefused(other, reason: .foreignActivation)
            try assertRefused(other, reason: .foreignActivation, replacingLoopback: "*")
            try assertRefused(other, reason: .foreignActivation, replacingLoopback: secondEndpoint.baseURL)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), firstState)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
        }
    }

    func testLoopbackWithoutActivationRecordAsksBeforeReplacing() throws {
        try withFixture { fixture in
            let examples = [
                ("http://[::1]:41002", "http://[::1]:41002"),
                ("http://localhost:3425", "http://localhost:3425"),
                ("HTTPS://user:secret@LOCALHOST:3425/v1?token=secret#secret", "https://localhost:3425"),
                ("http://127.0.0.1/", "http://127.0.0.1"),
            ]
            for (configured, shown) in examples {
                try fixture.writeSettings(["env": [base: configured, auth: "existing-token"]])
                try assertRefused(fixture, reason: .loopbackInUse(shown, modelKeys: []))
                XCTAssertFalse(PluginHostActivation.Failure.loopbackInUse(shown, modelKeys: []).description.contains("secret"))
            }
            try fixture.writeSettings(["env": [base: "http://192.0.2.10:3425", auth: "existing-token"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
        }
    }

    func testConfirmedLoopbackIsBackedUpAndRestored() throws {
        try withFixture { fixture in
            let local = "http://127.0.0.1:3425"
            let models = ["ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_SMALL_FAST_MODEL"]
            let original: [String: Any] = [
                "env": [base: local, auth: "local-proxy-token", api: "local-key", "NO_PROXY": "127.0.0.1",
                        models[2]: "fast", models[1]: "sonnet", models[0]: "opus", "ANTHROPIC_MODEL_HINT": "kept"],
                "other": ["enabled": true],
            ]
            try fixture.writeSettings(original)
            let asked = PluginHostActivation.Failure.loopbackInUse(local, modelKeys: models)
            try assertRefused(fixture, reason: asked)
            // The settings changed while the confirmation was open.
            try assertRefused(fixture, reason: asked, replacingLoopback: "http://127.0.0.1:3426")

            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                      replacingLoopback: local), local)
            let env = try fixture.readSettingsEnv()
            XCTAssertEqual(env[base] as? String, firstEndpoint.baseURL)
            XCTAssertEqual(env[auth] as? String, firstEndpoint.token)
            XCTAssertNil(env[api])
            XCTAssertEqual(env["NO_PROXY"] as? String, "127.0.0.1")
            XCTAssertEqual(env[models[1]] as? String, "sonnet")
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            // Switching to another extension keeps the original snapshot and needs no confirmation.
            XCTAssertNil(try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:)))
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)

            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                      replacingLoopback: "*"), local)
            var edited = try fixture.readSettingsEnv()
            edited[base] = "http://127.0.0.1:4000"
            try fixture.writeSettings(["env": edited, "other": ["enabled": true]])
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [base])
            let restored = try fixture.readSettingsEnv()
            XCTAssertEqual(restored[base] as? String, "http://127.0.0.1:4000")
            XCTAssertEqual(restored[auth] as? String, "local-proxy-token")
            XCTAssertEqual(restored[api] as? String, "local-key")
            let state = fixture.paths.pluginHostActivationFile.path
            XCTAssertFalse(FileManager.default.fileExists(atPath: state))
        }
    }

    func testConfirmedLoopbackThatDisappearedIsNotOverwritten() throws {
        try withFixture { fixture in
            let local = "http://127.0.0.1:3425"
            for document in [["env": [auth: "local-proxy-token"]],
                             ["env": [base: "https://example.invalid/fixture", auth: "local-proxy-token"]]] {
                try fixture.writeSettings(document)
                try assertRefused(fixture, reason: .changed, replacingLoopback: local)
            }
            try FileManager.default.removeItem(at: fixture.settings)
            XCTAssertThrowsError(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                            replacingLoopback: local)) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.settings.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))

            // The confirmed address is gone when the settings already hold this root's activation.
            try fixture.writeSettings(["env": [base: local, auth: "local-proxy-token"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), replacingLoopback: local)
            try assertUnchanged(fixture, reason: .changed, replacingLoopback: local)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], [base: local, auth: "local-proxy-token"])
        }
    }

    func testActiveRootRefusesAnotherRootsTokenWrittenOverIt() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "original-host", auth: "original-token"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let other = "http://127.0.0.1:41003"
            try fixture.writeSettings(["env": [base: other, auth: "cchp_" + String(repeating: "D", count: 43)]])
            for expected in [nil, "*", other] {
                try assertUnchanged(fixture, reason: .foreignActivation, replacingLoopback: expected)
            }
        }
    }

    func testActiveRootAsksBeforeReplacingALoopbackTheUserRestored() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "original-host", auth: "original-token", api: "original-key"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let local = "http://127.0.0.1:3425"
            let restored: [String: Any] = ["env": [base: local, auth: "local-proxy-token", "KEEP": "1"]]
            try fixture.writeSettings(restored)
            try assertUnchanged(fixture, reason: .loopbackInUse(local, modelKeys: []))
            try assertUnchanged(fixture, reason: .loopbackInUse(local, modelKeys: []), replacingLoopback: "http://127.0.0.1:3426")
            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                      replacingLoopback: local), local)
            XCTAssertEqual(try fixture.readSettingsEnv()[base] as? String, firstEndpoint.baseURL)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            // The API key is still absent as this root left it, so its original comes back as well.
            XCTAssertEqual(try fixture.readSettings() as NSDictionary,
                           ["env": [base: local, auth: "local-proxy-token", api: "original-key", "KEEP": "1"]] as NSDictionary)
        }
    }

    func testStaleRecordIsCheckedBeforeAnythingIsRestored() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "original-host", auth: "original-token", api: "original-key"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let other = "http://127.0.0.1:41003"
            try fixture.writeSettings(["env": [base: other, auth: "cchp_" + String(repeating: "D", count: 43)]])
            for expected in [nil, "*", other] {
                try assertUnchanged(fixture, reason: .foreignActivation, replacingLoopback: expected, lookup: { _ in nil })
            }
            XCTAssertNil(try fixture.readSettingsEnv()[api])

            let local = "http://127.0.0.1:3425"
            try fixture.writeSettings(["env": [base: local, auth: "local-proxy-token"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), replacingLoopback: local)
            // Restoring the stale record first would put the confirmed address back and pass the check.
            try assertUnchanged(fixture, reason: .changed, replacingLoopback: local, lookup: { _ in nil })
        }
    }

    func testPartialEditsKeepTheOriginalApiKey() throws {
        try withFixture { fixture in
            let original = [base: "original-host", auth: "original-token", api: "original-key"]
            let edits: [(String, String, [String: String])] = [
                (base, "manual-host", [base: "manual-host", auth: "original-token", api: "original-key"]),
                (auth, "manual-token", [base: "original-host", auth: "manual-token", api: "original-key"]),
            ]
            for (key, value, expected) in edits {
                try fixture.writeSettings(["env": original])
                try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
                var env = try fixture.readSettingsEnv()
                env[key] = value
                try fixture.writeSettings(["env": env])
                // The address still holds this root's applied value, so there is no user address to confirm.
                try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
                XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [], key)
                XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], expected, key)
            }
        }
    }

    func testInterruptedConfirmedSwitchFallsBackToTheEarlierSnapshot() throws {
        try withFixture { fixture in
            let original = [base: "original-host", auth: "original-token", api: "original-key"]
            try fixture.writeSettings(["env": original])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let local = "http://127.0.0.1:3425"
            try fixture.writeSettings(["env": [base: local, auth: "local-proxy-token"]])
            let stateURL = fixture.paths.pluginHostActivationFile
            var pending: Data?
            let interrupted = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                pending = try Data(contentsOf: stateURL)
                throw PluginHostActivation.Failure.io
            }
            XCTAssertThrowsError(try interrupted.use(second, endpoint: secondEndpoint, lookup: endpoint(for:),
                                                     replacingLoopback: local))
            try FileOps.writeAtomically(XCTUnwrap(pending), to: stateURL, mode: 0o600)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            // An editor puts this root's values back; restoring must use the snapshot from before the switch.
            try fixture.writeSettings(["env": [base: firstEndpoint.baseURL, auth: firstEndpoint.token]])
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], original)
        }
    }

    func testInterruptedSwitchToAnAddressAlreadyInTheSettingsKeepsTheEarlierRecord() throws {
        try withFixture { fixture in
            let original = [base: "original-host", auth: "original-token", api: "original-key"]
            try fixture.writeSettings(["env": original])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            // The address the switch will apply is already there; only the rename would change the token.
            try fixture.writeSettings(["env": [base: secondEndpoint.baseURL, auth: firstEndpoint.token]])
            let pending = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: secondEndpoint.baseURL)
            try FileOps.writeAtomically(pending, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)

            try fixture.writeSettings(["env": [base: firstEndpoint.baseURL, auth: firstEndpoint.token]])
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], original)
        }
    }

    func testInterruptedFirstUseOfAnAddressAlreadyInTheSettingsIsDropped() throws {
        try withFixture { fixture in
            let local = [base: firstEndpoint.baseURL, auth: "local-proxy-token"]
            try fixture.writeSettings(["env": local])
            let pending = try interruptedPending(fixture, first, firstEndpoint, replacingLoopback: firstEndpoint.baseURL)
            try FileOps.writeAtomically(pending, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            XCTAssertNil(try fixture.activation.active(lookup: endpoint(for:)))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], local)
        }
    }

    func testCompletedSwitchIsKeptAfterAnEditorReplacesTheSettings() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: secondEndpoint.baseURL, auth: "original-token", api: "original-key"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), replacingLoopback: secondEndpoint.baseURL)
            // The saved original address equals the target, but the settings held this root's address before the switch.
            try fixture.writeSettings(["env": [base: firstEndpoint.baseURL, auth: "manual-token", api: "manual-key"]])
            var pending: Data?
            let switching = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                pending = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            }
            try switching.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            // Interrupted before the pending state was cleared; an editor then saves a new inode.
            try FileOps.writeAtomically(XCTUnwrap(pending), to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            let edited = try JSONSerialization.data(withJSONObject: ["env": [base: secondEndpoint.baseURL, auth: "editor-token"]])
            try FileOps.writeAtomically(edited, to: fixture.settings, mode: 0o600)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), second)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [auth])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String],
                           [base: secondEndpoint.baseURL, auth: "editor-token", api: "manual-key"])
        }
    }

    func testPendingPreWriteDigestsAreValidatedAndOptional() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "original-host", auth: "original-token"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let captured = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)
            let stateURL = fixture.paths.pluginHostActivationFile
            func replay(_ change: (inout [String: Any]) -> Void) throws {
                var state = try XCTUnwrap(JSONSerialization.jsonObject(with: captured) as? [String: Any])
                var pending = try XCTUnwrap(state["pending"] as? [String: Any])
                XCTAssertNotNil(pending["before"] as? [String: String])
                change(&pending)
                state["pending"] = pending
                try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: state), to: stateURL, mode: 0o600)
            }
            let digest = "sha256:" + String(repeating: "a", count: 64)
            let invalid: [Any] = ["sha256:x", [base: digest], [base: digest, auth: "plain"],
                                  [base: digest, auth: digest, api: digest], [base: 1, auth: digest]]
            for value in invalid {
                try replay { $0["before"] = value }
                XCTAssertThrowsError(try fixture.activation.active(lookup: endpoint(for:)), "\(value)") {
                    XCTAssertEqual($0 as? PluginHostActivation.Failure, .invalidState)
                }
            }
            // Pending states written before this field existed still reconcile.
            try replay { $0.removeValue(forKey: "before") }
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], [base: "original-host", auth: "original-token"])
        }
    }

    func testCchouseTokenIsNeverReplacedEvenWhenForced() throws {
        try withFixture { fixture in
            let token = "cchp_" + String(repeating: "C", count: 43)
            for url in ["http://127.0.0.1:41002", "http://localhost:41002", "http://192.0.2.10:41002"] {
                try fixture.writeSettings(["env": [base: url, auth: token]])
                for expected in [nil, "*", url] {
                    try assertRefused(fixture, reason: .foreignActivation, replacingLoopback: expected)
                }
            }
            XCTAssertFalse(PluginHostActivation.Failure.foreignActivation.description.contains(token))
            XCTAssertTrue(PluginHostActivation.Failure.foreignActivation.description.contains("cch plugin unuse"))
            XCTAssertEqual(PluginHostActivation.Failure.conflict("apiKeyHelper").description,
                           "~/.claude/settings.json 中的 apiKeyHelper 与扩展冲突，请先移除")
        }
    }

    func testDefaultHomeIsRefusedUnderXCTest() throws {
        try withFixture { fixture in
            // The unmarked data root also prevents the old implementation from reaching the real HOME.
            let paths = CCHPaths(root: fixture.paths.root.appendingPathComponent("unmarked"))
            let activation = PluginHostActivation(paths: paths)
            XCTAssertThrowsError(try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .unsafeSettings)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.root.path))
        }
    }

    func testUseAndRestoreHoldTheSharedSettingsDirectoryLock() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "original-host"]])
            let directory = fixture.settings.deletingLastPathComponent()
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            var comparisons = 0
            let activation = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                comparisons += 1
                let result = flock(fd, LOCK_EX | LOCK_NB)
                let error = errno
                if result == 0 { flock(fd, LOCK_UN) }
                XCTAssertEqual(result, -1)
                XCTAssertEqual(error, EWOULDBLOCK)
            }
            try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            XCTAssertEqual(try activation.unuse()?.keptKeys, [])
            XCTAssertEqual(comparisons, 2)
        }
    }

    func testThreeWayRestoreKeepsEditsAndDeletions() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "old-host", auth: "old-token", api: "old-key"]])
            let activation = fixture.activation
            try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            try fixture.writeSettings(["env": [base: "manual-host", "OTHER": "manual"]])
            XCTAssertEqual(try activation.unuse()?.keptKeys, [base])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], [base: "manual-host", api: "old-key", "OTHER": "manual"])

            try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            try fixture.writeSettings(["env": [base: firstEndpoint.baseURL, auth: firstEndpoint.token, api: "manual-key"]])
            XCTAssertEqual(try activation.unuse()?.keptKeys, [api])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], [base: "manual-host", api: "manual-key"])
        }
    }

    func testSettingsConflictsRefuseWithoutWriting() throws {
        try withFixture { fixture in
            let examples: [(String, [String: Any])] = [
                ("apiKeyHelper", ["apiKeyHelper": NSNull()]),
                ("CLAUDE_CODE_USE_BEDROCK", ["env": ["CLAUDE_CODE_USE_BEDROCK": "true"]]),
                ("CLAUDE_CODE_USE_VERTEX", ["env": ["CLAUDE_CODE_USE_VERTEX": "1"]]),
                ("CLAUDE_CODE_USE_VERTEX", ["env": ["CLAUDE_CODE_USE_VERTEX": true]]),
            ]
            for (key, document) in examples {
                try fixture.writeSettings(document)
                try assertRefused(fixture, reason: .conflict(key))
            }
            try fixture.writeSettings(["env": ["CLAUDE_CODE_USE_BEDROCK": "false", "CLAUDE_CODE_USE_VERTEX": "0"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
        }
    }

    func testMalformedAndOversizedSettingsRefuseWithoutWriting() throws {
        try withFixture { fixture in
            for raw in [#"{"env":{"BROKEN":}}"#, #"{"env":{"KEEP":"1",}}"#, #"{"env":{},}"#,
                        #"{"env":{} /* comment */}"#, #"{"env":null}"#, "[]"] {
                try fixture.writeSettingsBytes(Data(raw.utf8))
                try assertRefused(fixture, reason: .unsafeSettings)
            }
            try fixture.writeSettingsBytes(Data(repeating: 32, count: 1024 * 1024 + 1))
            try assertRefused(fixture, reason: .unsafeSettings)
        }
    }

    func testSymlinkAndNonregularFilesAreRefused() throws {
        try withFixture { fixture in
            let target = fixture.home.appendingPathComponent("fixture.json")
            let unchanged = Data(#"{"env":{}}"#.utf8)
            try unchanged.write(to: target)
            try FileManager.default.createDirectory(at: fixture.settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: fixture.settings, withDestinationURL: target)
            try assertRefused(fixture, reason: .unsafeSettings)
            XCTAssertEqual(try Data(contentsOf: target), unchanged)
            var link = stat()
            XCTAssertEqual(lstat(fixture.settings.path, &link), 0)
            XCTAssertEqual(link.st_mode & S_IFMT, S_IFLNK)
            try FileManager.default.removeItem(at: fixture.settings)
            XCTAssertEqual(mkfifo(fixture.settings.path, 0o600), 0)
            XCTAssertThrowsError(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .unsafeSettings)
            }
        }
    }

    func testUnuseRefusesUnsafeSettingsAndCanBeRetried() throws {
        try withFixture { fixture in
            let activation = fixture.activation
            try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let previous = try Data(contentsOf: fixture.settings)
            let invalid = Data("{malformed".utf8)
            try fixture.writeSettingsBytes(invalid)
            XCTAssertThrowsError(try activation.unuse()) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .unsafeSettings)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.settings), invalid)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
            try fixture.writeSettingsBytes(previous)
            XCTAssertEqual(try activation.unuse()?.keptKeys, [])
        }
    }

    func testPreRenameRetryDetectsSameSizeInPlaceEditsAndPreservesConcurrentChange() throws {
        try withFixture { fixture in
            try fixture.writeSettingsBytes(Data(#"{"env":{"KEEP":"a"}}"#.utf8))
            var comparisons = 0
            let activation = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                comparisons += 1
                if comparisons == 1 { try fixture.writeSettingsBytes(Data(#"{"env":{"KEEP":"b"}}"#.utf8)) }
            }
            try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            XCTAssertEqual(comparisons, 2)
            XCTAssertEqual(try fixture.readSettingsEnv()["KEEP"] as? String, "b")
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
        }
    }

    func testFailedSwitchKeepsEarlierActivationAfterTwoConcurrentChanges() throws {
        try withFixture { fixture in
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var comparisons = 0
            let activation = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                comparisons += 1
                var document = try fixture.readSettings()
                document["editor"] = comparisons
                try fixture.writeSettings(document)
            }
            XCTAssertThrowsError(try activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertEqual(comparisons, 2)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            XCTAssertEqual(try fixture.readSettings()["editor"] as? Int, 2)
            XCTAssertEqual(try fixture.readSettingsEnv()[auth] as? String, firstEndpoint.token)
        }
    }

    func testInterruptedSwitchReconcilesOnEitherSideOfTheSettingsRename() throws {
        try withFixture { fixture in
            let original: [String: String] = [auth: "original-token", api: "original-key"]
            try fixture.writeSettings(["env": original])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let stateURL = fixture.paths.pluginHostActivationFile
            var pending: Data?
            let interrupted = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                pending = try Data(contentsOf: stateURL)
                throw PluginHostActivation.Failure.io
            }
            XCTAssertThrowsError(try interrupted.use(second, endpoint: secondEndpoint, lookup: endpoint(for:)))
            try FileOps.writeAtomically(XCTUnwrap(pending), to: stateURL, mode: 0o600)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)

            let committed = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                pending = try Data(contentsOf: stateURL)
            }
            try committed.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            try FileOps.writeAtomically(XCTUnwrap(pending), to: stateURL, mode: 0o600)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), second)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], original)
        }
    }

    func testDeletedSettingsAreLeftMissing() throws {
        try withFixture { fixture in
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            try FileManager.default.removeItem(at: fixture.settings)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.settings.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
        }
    }

    func testHostActivationControlWireAndOlderRows() throws {
        let selection = PluginAccountSelection(accountFlag: first.account.rawValue, envAccount: second.account.rawValue)
        let use = ControlRequest.pluginUse(first.pluginID, selection)
        XCTAssertEqual(try ControlRequest.parse(use.line()).get(), use)
        XCTAssertFalse(String(decoding: use.line(), as: UTF8.self).contains("replace_loopback"))
        for expected in ["*", "http://127.0.0.1:3425"] {
            let forced = ControlRequest.pluginUse(first.pluginID, selection, replaceLoopback: expected)
            XCTAssertEqual(try ControlRequest.parse(forced.line()).get(), forced)
        }
        let olderUse = Data(#"{"cmd":"plugin_use","plugin":"hello-http","account_flag":null,"env_account":null}"#.utf8)
        XCTAssertEqual(try ControlRequest.parse(olderUse).get(), .pluginUse(first.pluginID, .init()))
        let explicitNull = Data(#"{"cmd":"plugin_use","plugin":"hello-http","replace_loopback":null}"#.utf8)
        XCTAssertEqual(try ControlRequest.parse(explicitNull).get(), .pluginUse(first.pluginID, .init()))
        for invalid in [#"{"cmd":"plugin_use","plugin":"hello-http","replace_loopback":""}"#,
                        #"{"cmd":"plugin_use","plugin":"hello-http","replace_loopback":1}"#,
                        #"{"cmd":"plugin_on","plugin":"hello-http","replace_loopback":"*"}"#] {
            XCTAssertThrowsError(try ControlRequest.parse(Data(invalid.utf8)).get(), invalid)
        }
        let replaced = ControlResponse.ok(["account": "first", "plugin": "hello-http", "waiting_for_vm": false,
                                           "replaced_loopback": "http://127.0.0.1:3425"])
        XCTAssertEqual(ControlResponse.parse(replaced)?.replacedLoopback, "http://127.0.0.1:3425")
        XCTAssertEqual(try ControlRequest.parse(ControlRequest.pluginUnuse.line()).get(), .pluginUnuse)
        XCTAssertThrowsError(try ControlRequest.parse(Data(#"{"cmd":"plugin_unuse","plugin":"hello-http"}"#.utf8)).get())
        let row = PluginAccountSummary(account: first.account, enabled: true, state: .waitingVM, active: true)
        let bytes = try JSONEncoder().encode(row)
        XCTAssertEqual(try JSONDecoder().decode(PluginAccountSummary.self, from: bytes), row)
        let oldBytes = Data(#"{"account":"first","enabled":true,"state":"waiting_vm"}"#.utf8)
        XCTAssertFalse(try JSONDecoder().decode(PluginAccountSummary.self, from: oldBytes).active)
        let response = ControlResponse.ok(["kept_keys": [auth]])
        XCTAssertEqual(ControlResponse.parse(response)?.keptHostKeys, [auth])
        XCTAssertNil(ControlResponse.parse(ControlResponse.ok(["kept_keys": ["unexpected"]])))
    }

    private func endpoint(for reference: PluginHostActivation.Reference) -> PluginHostActivation.Endpoint? {
        if reference == first { return firstEndpoint }
        return reference == second ? secondEndpoint : nil
    }

    private func assertRefused(_ fixture: Fixture, reason: PluginHostActivation.Failure, replacingLoopback expected: String? = nil,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let before = try Data(contentsOf: fixture.settings)
        XCTAssertThrowsError(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                        replacingLoopback: expected), file: file, line: line) {
            XCTAssertEqual($0 as? PluginHostActivation.Failure, reason, file: file, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.settings), before, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path), file: file, line: line)
    }

    /// The state written just before the settings rename, captured from a use that stops there.
    private func interruptedPending(_ fixture: Fixture, _ reference: PluginHostActivation.Reference,
                                    _ target: PluginHostActivation.Endpoint, replacingLoopback expected: String?) throws -> Data {
        var pending: Data?
        let interrupted = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
            pending = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            throw PluginHostActivation.Failure.io
        }
        XCTAssertThrowsError(try interrupted.use(reference, endpoint: target, lookup: endpoint(for:), replacingLoopback: expected))
        return try XCTUnwrap(pending)
    }

    /// Refused while this root's activation record exists: settings and record stay as they were.
    private func assertUnchanged(_ fixture: Fixture, reason: PluginHostActivation.Failure, replacingLoopback expected: String? = nil,
                                 lookup: ((PluginHostActivation.Reference) -> PluginHostActivation.Endpoint?)? = nil,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let settings = try Data(contentsOf: fixture.settings)
        let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
        XCTAssertThrowsError(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: lookup ?? endpoint(for:),
                                                        replacingLoopback: expected), file: file, line: line) {
            XCTAssertEqual($0 as? PluginHostActivation.Failure, reason, file: file, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.settings), settings, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state, file: file, line: line)
    }

    private func mode(_ url: URL) throws -> mode_t {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { throw POSIXError(.ENOENT) }
        return metadata.st_mode & 0o7777
    }

    private struct Fixture {
        let paths: CCHPaths
        let home: URL
        var settings: URL { home.appendingPathComponent(".claude/settings.json") }
        var activation: PluginHostActivation { PluginHostActivation(paths: paths, home: home) }

        func readSettings() throws -> [String: Any] { try read(settings) }
        func readState() throws -> [String: Any] { try read(paths.pluginHostActivationFile) }
        func readSettingsEnv() throws -> [String: Any] {
            try XCTUnwrap(readSettings()["env"] as? [String: Any])
        }

        private func read(_ url: URL) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        }

        func writeSettings(_ document: [String: Any]) throws {
            try writeSettingsBytes(JSONSerialization.data(withJSONObject: document))
        }

        func writeSettingsBytes(_ data: Data) throws {
            try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: settings)
        }
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root.appendingPathComponent("data"))
        try DataLayout.prepare(paths.root)
        try body(Fixture(paths: paths, home: home))
    }
}
