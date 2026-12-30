import CryptoKit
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

    // Construct v3 independently of the current writer so this still represents an upgrade
    // when new activations stop writing a model digest.
    private func installV3(_ fixture: Fixture, forced: String?, preference: String?) throws {
        var record = try legacyState(fixture, first, firstEndpoint, previous: [api: "example"])
        record["version"] = 3
        record["model_digest"] = try digest("claude-sonnet-5-6")
        record["stash"] = ["env": ["ANTHROPIC_MODEL": "old/route", "ANTHROPIC_DEFAULT_OPUS_MODEL": "old/opus"],
                           "settings": ["modelPicker": ["old/opus"]]] as [String: Any]
        var env = [base: firstEndpoint.baseURL, auth: firstEndpoint.token]
        env["ANTHROPIC_MODEL"] = forced
        var doc: [String: Any] = ["env": env, "theme": "dark"]
        doc["model"] = preference
        try fixture.writeSettings(doc)
        try writeState(fixture, record)
    }

    func testV3LaunchRecoveryReleasesOnlyUnchangedProbeModel() throws {
        let opus = "claude-opus-5-6"
        for value in ["claude-sonnet-5-6", "manual", nil] {
            try withFixture { fixture in
                try installV3(fixture, forced: value, preference: opus)
                let host = fixture.activation
                for _ in 0..<2 {
                    XCTAssertNil(try host.unuseInvalid(lookup: endpoint(for:)))
                    XCTAssertEqual(try host.active(lookup: endpoint(for:)), first)
                    let env = try fixture.readSettingsEnv()
                    XCTAssertEqual(env["ANTHROPIC_MODEL"] as? String, value == "manual" ? value : nil)
                    XCTAssertNil(env["ANTHROPIC_DEFAULT_OPUS_MODEL"])
                    XCTAssertNil(try fixture.readSettings()["modelPicker"])
                    XCTAssertEqual(try fixture.readSettings()["model"] as? String, opus)
                    XCTAssertNil(try fixture.readState()["model_digest"])
                }
                try host.unuse()
                let env = try fixture.readSettingsEnv()
                XCTAssertEqual(env[api] as? String, "example")
                XCTAssertNil(env[base])
                XCTAssertTrue(env[auth] == nil)
                XCTAssertEqual(env["ANTHROPIC_DEFAULT_OPUS_MODEL"] as? String, "old/opus")
                XCTAssertEqual(try fixture.readSettings()["modelPicker"] as? [String], ["old/opus"])
                XCTAssertEqual(try fixture.readSettings()["model"] as? String, opus)
                XCTAssertEqual(try fixture.readSettings()["theme"] as? String, "dark")
                let expected = value == "claude-sonnet-5-6" ? "old/route" : value
                XCTAssertEqual(env["ANTHROPIC_MODEL"] as? String, expected)
            }
        }
    }

    func testV3MigrationKeepsEffectiveModelOnlyWhileAppOwned() throws {
        let sonnet = "claude-sonnet-5-6"
        for value in [sonnet, "manual", nil] {
            try withFixture { fixture in
                try installV3(fixture, forced: value, preference: nil)
                let host = fixture.activation
                let before = try Data(contentsOf: fixture.settings)
                try host.unuseInvalid(lookup: endpoint(for:))
                let migrated = try Data(contentsOf: fixture.settings)
                try host.unuseInvalid(lookup: endpoint(for:))
                XCTAssertTrue(try Data(contentsOf: fixture.settings) == migrated)
                XCTAssertEqual(try fixture.readSettings()["model"] as? String, value == sonnet ? sonnet : nil)
                XCTAssertEqual(try fixture.readSettingsEnv()["ANTHROPIC_MODEL"] as? String, value == sonnet ? nil : value)
                if value == sonnet {
                    XCTAssertEqual(try fixture.readState()["version"] as? Int, 4)
                    XCTAssertEqual(try fixture.readState()["initial_model_digest"] as? String, try digest(sonnet))
                } else {
                    XCTAssertTrue(before == migrated)
                    XCTAssertNil(try fixture.readState()["initial_model_digest"])
                }
                try host.unuse()
                XCTAssertNil(try fixture.readSettings()["model"])
                XCTAssertEqual(try fixture.readSettingsEnv()["ANTHROPIC_MODEL"] as? String, value == sonnet ? "old/route" : value)
            }
        }
    }

    func testV3MigrationResumesEitherSideOfRenameAndHonorsAnEditor() throws {
        for renamed in [false, true] {
            try withFixture { fixture in
                try installV3(fixture, forced: "claude-sonnet-5-6", preference: nil)
                let host = fixture.activation
                let file = fixture.paths.pluginHostActivationFile
                let pending: Data
                if renamed {
                    var captured: Data?
                    let writer = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                        captured = try Data(contentsOf: file)
                    }
                    try writer.unuseInvalid(lookup: endpoint(for:))
                    pending = try XCTUnwrap(captured)
                } else {
                    pending = try stopBeforeRename(fixture) { writer in
                        try writer.unuseInvalid(lookup: endpoint(for:))
                    }
                }
                try FileOps.writeAtomically(pending, to: file, mode: 0o600)
                var doc = try fixture.readSettings()
                doc["model"] = "opus"
                try JSONSerialization.data(withJSONObject: doc).write(to: fixture.settings, options: .atomic)
                XCTAssertEqual(host.snapshot(lookup: endpoint(for:)).recovery, .pending)
                XCTAssertTrue(try Data(contentsOf: file) == pending)
                try host.unuseInvalid(lookup: endpoint(for:))
                XCTAssertEqual(host.snapshot(lookup: endpoint(for:)).ownership, .verified)
                XCTAssertNil(try fixture.readState()["pending"])
                XCTAssertNil(try fixture.readSettingsEnv()["ANTHROPIC_MODEL"])
                XCTAssertEqual(try stagedFiles(fixture), [])
                XCTAssertEqual(try fixture.readSettings()["model"] as? String, "opus")
                try host.unuse()
                XCTAssertEqual(try fixture.readSettings()["model"] as? String, "opus")
                XCTAssertEqual(try fixture.readSettingsEnv()["ANTHROPIC_MODEL"] as? String, "old/route")
            }
        }
    }

    func testV3MigrationSerializesOfflineUnuse() throws {
        try withFixture { fixture in
            try installV3(fixture, forced: "claude-sonnet-5-6", preference: "opus")
            let started = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            let writer = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                DispatchQueue.global().async {
                    started.signal()
                    defer { finished.signal() }
                    do { _ = try fixture.activation.unuse() }
                    catch { XCTFail("Offline unuse failed: \(error)") }
                }
                XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
                XCTAssertEqual(finished.wait(timeout: .now() + 0.05), .timedOut)
            }
            try writer.unuseInvalid(lookup: endpoint(for:))
            XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
            XCTAssertEqual(try fixture.readSettings()["model"] as? String, "opus")
            XCTAssertEqual(try fixture.readSettingsEnv()["ANTHROPIC_MODEL"] as? String, "old/route")
            XCTAssertTrue(try fixture.readSettingsEnv()[auth] == nil)
        }
    }

    func testV3MigrationRequiresOwnershipAndRejectsLateEdit() throws {
        try withFixture { fixture in
            try installV3(fixture, forced: "claude-sonnet-5-6", preference: nil)
            let file = fixture.paths.pluginHostActivationFile
            let state = try Data(contentsOf: file)
            let original = try Data(contentsOf: fixture.settings)
            XCTAssertThrowsError(try fixture.activation.unuseInvalid { _ in throw PluginHostActivation.Failure.io })
            XCTAssertTrue(try Data(contentsOf: file) == state)
            XCTAssertTrue(try Data(contentsOf: fixture.settings) == original)
            var changed = try fixture.readSettingsEnv()
            changed[base] = "http://127.0.0.1:41009"
            try fixture.writeSettings(["env": changed])
            let partial = try Data(contentsOf: fixture.settings)
            XCTAssertThrowsError(try fixture.activation.unuseInvalid(lookup: endpoint(for:)))
            XCTAssertTrue(try Data(contentsOf: fixture.settings) == partial)
            try original.write(to: fixture.settings)
            let writer = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                var doc = try fixture.readSettings()
                doc["model"] = "opus"
                try fixture.writeSettings(doc)
            }
            XCTAssertThrowsError(try writer.unuseInvalid(lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertTrue(try Data(contentsOf: file) == state)
            try fixture.activation.unuseInvalid(lookup: endpoint(for:))
            XCTAssertEqual(try fixture.readSettings()["model"] as? String, "opus")
            XCTAssertNil(try fixture.readSettingsEnv()["ANTHROPIC_MODEL"])
        }
    }

    func testInitialModelCannotBeMisreadAsV3OrResurrectedAfterDeletion() throws {
        try withFixture { fixture in
            let host = fixture.activation
            let proof = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
            try host.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), verified: (proof, "claude-sonnet-5-6"))
            let v4 = try fixture.readState()
            XCTAssertEqual(v4["version"] as? Int, 4)
            XCTAssertNil(v4["model_digest"])
            XCTAssertEqual(v4["initial_model_digest"] as? String, try digest("claude-sonnet-5-6"))
            for version in 1...3 {
                var invalid = v4
                invalid["version"] = version
                try writeState(fixture, invalid)
                XCTAssertThrowsError(try host.unuse())
            }
            try writeState(fixture, v4)
            var doc = try fixture.readSettings()
            doc["model"] = nil
            try fixture.writeSettings(doc)
            let retry = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
            XCTAssertFalse(retry.preference.canInitialize)
            XCTAssertFalse(retry.preference.accepts("claude-sonnet-5-6"))
            try host.use(second, endpoint: secondEndpoint, lookup: endpoint(for:), verified: (retry, "claude-opus-5-6"))
            XCTAssertNil(try fixture.readSettings()["model"])
            try host.unuse()
            XCTAssertNil(try fixture.readSettings()["model"])
        }
    }

    func testV3SwitchKeepsNewCompatiblePreferenceAndRestoresOldRoute() throws {
        try withFixture { fixture in
            let opus = "claude-opus-5-6"
            try installV3(fixture, forced: "claude-sonnet-5-6", preference: opus)
            let host = fixture.activation
            let proof = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
            try host.use(second, endpoint: secondEndpoint, lookup: endpoint(for:), verified: (proof, opus))
            XCTAssertEqual(try host.active(lookup: endpoint(for:)), second)
            XCTAssertEqual(try fixture.readSettings()["model"] as? String, opus)
            XCTAssertNil(try fixture.readSettingsEnv()["ANTHROPIC_MODEL"])
            XCTAssertNil(try fixture.readSettingsEnv()["ANTHROPIC_DEFAULT_OPUS_MODEL"])
            try host.unuse()
            XCTAssertEqual(try fixture.readSettings()["model"] as? String, opus)
            XCTAssertEqual(try fixture.readSettingsEnv()["ANTHROPIC_MODEL"] as? String, "old/route")
        }
    }

    func testDisconnectDoesNotResurrectDeletedCompatiblePreference() throws {
        try withFixture { fixture in
            let host = fixture.activation
            let opus = "claude-opus-5-6"
            try fixture.writeSettings(["model": opus])
            let proof = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
            try host.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), verified: (proof, opus))
            var doc = try fixture.readSettings()
            XCTAssertEqual(doc["model"] as? String, opus)
            doc["model"] = "claude-sonnet-5-6"
            try fixture.writeSettings(doc)
            doc.removeValue(forKey: "model")
            try fixture.writeSettings(doc)
            try host.unuse()
            XCTAssertNil(try fixture.readSettings()["model"])
        }
    }

    func testVerifiedSwitchRestoresOriginalModelAndPreservesEdits() throws {
        for edit in [false, true] {
            try withFixture { fixture in
                let host = fixture.activation
                let key = "ANTHROPIC_MODEL"
                try fixture.writeSettings(["env": [key: "original", api: "example"]])
                let a = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
                try host.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), verified: (a, "tested-a"))
                let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
                XCTAssertEqual((try JSONSerialization.jsonObject(with: state) as? [String: Any])?["version"] as? Int, 4)
                let b = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
                try host.use(second, endpoint: secondEndpoint, lookup: endpoint(for:), verified: (b, "tested-b"))
                var env = try XCTUnwrap(fixture.readSettings()["env"] as? [String: String])
                XCTAssertNil(env[key])
                XCTAssertEqual(try fixture.readSettings()["model"] as? String, "tested-b")
                if edit {
                    env[key] = "manual"
                    try fixture.writeSettings(["env": env, "model": "tested-b"])
                    let edited = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
                    XCTAssertFalse(edited.preference.accepts("tested-b"))
                    XCTAssertTrue(edited.preference.accepts("manual"))
                }
                let offline = PluginHostActivation(paths: fixture.paths, home: fixture.home)
                XCTAssertEqual(try offline.unuse()?.keptKeys, edit ? [key] : [])
                XCTAssertNil(try fixture.readSettings()["model"])
                XCTAssertEqual(try fixture.readSettings()["env"] as? [String: String],
                               [key: edit ? "manual" : "original", api: "example"])
            }
        }
    }

    func testVerifiedSwitchRechecksAfterStagingAndRecoversBothSidesOfRename() throws {
        for cancel in [true, false] {
            try withFixture { fixture in
                let host = fixture.activation
                let original = ["ANTHROPIC_MODEL": "original", api: "example"]
                try fixture.writeSettings(["env": original])
                let a = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
                try host.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), verified: (a, "tested-a"))
                let file = fixture.paths.pluginHostActivationFile
                let state = try Data(contentsOf: file)
                let settings = try Data(contentsOf: fixture.settings)
                var pending: Data?
                let writer = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                    pending = try Data(contentsOf: file)
                }
                let b = try writer.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
                do {
                    try writer.use(second, endpoint: secondEndpoint, lookup: endpoint(for:), verified: (b, "tested-b")) {
                        if cancel && pending != nil { throw CancellationError() }
                    }
                    XCTAssertFalse(cancel)
                } catch is CancellationError {
                    XCTAssertTrue(cancel)
                    XCTAssertTrue(try Data(contentsOf: file) == state)
                    XCTAssertTrue(try Data(contentsOf: fixture.settings) == settings)
                    let retry = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
                    pending = try stopBeforeRename(fixture) {
                        try $0.use(second, endpoint: secondEndpoint, lookup: endpoint(for:), verified: (retry, "tested-b"))
                    }
                }
                try FileOps.writeAtomically(XCTUnwrap(pending), to: file, mode: 0o600)
                XCTAssertEqual(try host.active(lookup: endpoint(for:)), cancel ? first : second)
                try host.unuse()
                XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], original)
            }
        }
    }

    func testUnuseWithNoRecordAndDetachedPreflightNeverAllowLateUse() throws {
        try withFixture { fixture in
            let host = fixture.activation
            let offline = PluginHostActivation(paths: fixture.paths, home: fixture.home)
            let proof = try host.prepareUse(lookup: endpoint(for:), replacingLoopback: nil)
            XCTAssertNil(try offline.unuse())
            XCTAssertThrowsError(try host.check(proof))
            XCTAssertThrowsError(try host.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), verified: (proof, "late")))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.settings.path))
            try host.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            try fixture.writeSettings(["env": [base: "manual", auth: "manual"]])
            let settings = try Data(contentsOf: fixture.settings)
            let record = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            XCTAssertThrowsError(try host.prepareUse(lookup: endpoint(for:), replacingLoopback: "*"))
            XCTAssertTrue(try Data(contentsOf: fixture.settings) == settings)
            XCTAssertTrue(try Data(contentsOf: fixture.paths.pluginHostActivationFile) == record)
        }
    }

    func testSnapshotNeverChangesEntriesOrMtimesEvenDuringRecovery() throws {
        try withFixture { fixture in
            let root = fixture.home.deletingLastPathComponent()
            func tree() throws -> [String: Date] {
                let files = FileManager.default
                return try Dictionary(uniqueKeysWithValues: ([""] + files.subpathsOfDirectory(atPath: root.path)).map {
                    let attributes = try files.attributesOfItem(atPath: root.appendingPathComponent($0).path)
                    return ($0, try XCTUnwrap(attributes[.modificationDate] as? Date))
                })
            }
            func check(_ expected: HostActivationSnapshot.Recovery) throws {
                let before = try tree()
                for _ in 0..<2 {
                    XCTAssertEqual(fixture.activation.snapshot(lookup: endpoint(for:)).recovery, expected)
                }
                XCTAssertTrue(try tree() == before)
            }
            try check(.absent)
            try interruptedSwitch(fixture, renamed: false)
            try check(.pending)
            let lock = fixture.paths.pluginHostActivationDir.appendingPathComponent(".host-activation.lock")
            let fd = open(lock.path, O_RDONLY)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            try check(.unknown)
            try FileManager.default.removeItem(at: lock)
            try check(.unknown)
            try FileManager.default.removeItem(at: fixture.paths.pluginHostActivationFile)
            try check(.absent)
        }
    }

    func testSnapshotSeparatesOwnershipFromCredentialAndRejectsConcurrentReplacement() throws {
        try withFixture { fixture in
            let activation = fixture.activation
            try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            func read() -> HostActivationSnapshot { activation.snapshot(lookup: endpoint(for:)) }
            XCTAssertEqual(read().reference, first)
            XCTAssertEqual(read().ownership, .verified)
            let invalid = activation.snapshot { _ in nil }
            XCTAssertEqual(invalid.settingsOwnership, .verified)
            XCTAssertEqual(invalid.endpointValidity, .invalid)
            XCTAssertEqual(invalid.ownership, .restorePending)
            for url in [fixture.settings, fixture.paths.pluginHostActivationFile] {
                let replacing = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                    try FileOps.writeAtomically(Data(contentsOf: url), to: url, mode: 0o600)
                }
                XCTAssertEqual(replacing.snapshot(lookup: endpoint(for:)).ownership, .unknown)
            }
            for key in [base, auth] {
                try fixture.writeSettings(["env": [key: key == base ? firstEndpoint.baseURL : firstEndpoint.token]])
                XCTAssertEqual(read().settingsOwnership, .partial)
                XCTAssertThrowsError(try activation.unuse())
            }
            try fixture.writeSettings(["env": [:]])
            XCTAssertEqual(read().settingsOwnership, .drifted)
            try fixture.writeSettingsBytes(Data("{".utf8))
            XCTAssertEqual(read().ownership, .unknown)
            XCTAssertEqual(read().reference, first)
            try FileManager.default.removeItem(at: fixture.settings)
            XCTAssertEqual(read().settingsOwnership, .missing)
            XCTAssertTrue(read().hasRestoreRecord)
            _ = try activation.unuse()
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.settings.path))
        }
    }

    func testPluginListWireRequiresBothVerifiedOwnershipAndLiveForwarding() throws {
        struct LegacyRow: Decodable { let active: Bool }
        for ownership in [HostOwnership.verified, .partial, .drifted, .missing, .unknown, .restorePending, .unconfigured] {
            for runtime in [PluginRuntimeAvailability.forwarding, .starting, .stopping, .stopped, .paused,
                            .portInUse, .failed, .unavailable] {
                let row = PluginAccountSummary(account: first.account, enabled: true, state: .running,
                                               ownership: ownership, runtimeAvailability: runtime)
                let data = try JSONEncoder().encode(row)
                let legacy = try JSONDecoder().decode(LegacyRow.self, from: data)
                XCTAssertEqual(legacy.active, ownership == .verified && runtime == .forwarding)
                XCTAssertEqual(try JSONDecoder().decode(PluginAccountSummary.self, from: data), row)
            }
        }
    }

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
                try assertRefused(fixture, reason: .loopbackInUse(shown, stashKeys: []))
                XCTAssertFalse(PluginHostActivation.Failure.loopbackInUse(shown, stashKeys: []).description.contains("secret"))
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
            let asked = PluginHostActivation.Failure.loopbackInUse(local, stashKeys: models)
            try assertRefused(fixture, reason: asked)
            // The settings changed while the confirmation was open.
            try assertRefused(fixture, reason: asked, replacingLoopback: "http://127.0.0.1:3426")

            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                      replacingLoopback: local),
                           .init(replacedLoopback: local, stashedKeys: models))
            let env = try fixture.readSettingsEnv()
            XCTAssertEqual(env[base] as? String, firstEndpoint.baseURL)
            XCTAssertEqual(env[auth] as? String, firstEndpoint.token)
            XCTAssertNil(env[api])
            XCTAssertEqual(env["NO_PROXY"] as? String, "127.0.0.1")
            XCTAssertEqual(env["ANTHROPIC_MODEL_HINT"] as? String, "kept")
            for model in models { XCTAssertNil(env[model], model) }
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            // Switching to another extension keeps the original snapshot and needs no confirmation.
            XCTAssertEqual(try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:)),
                           .init(replacedLoopback: nil, stashedKeys: []))
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)

            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                      replacingLoopback: "*").replacedLoopback, local)
            var edited = try fixture.readSettingsEnv()
            edited[base] = "http://127.0.0.1:4000"
            try fixture.writeSettings(["env": edited, "other": ["enabled": true]])
            try assertRestoreRefused(fixture)
            edited[base] = firstEndpoint.baseURL
            try fixture.writeSettings(["env": edited, "other": ["enabled": true]])
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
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

    func testStaleRecordClearsWithoutTakingOverAnotherDataRootsToken() throws {
        try withFixture { fixture in
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let other = "http://127.0.0.1:41003"
            try fixture.writeSettings(["env": [base: other, auth: secondEndpoint.token]])
            let edited = try Data(contentsOf: fixture.settings)
            XCTAssertThrowsError(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                            replacingLoopback: "*")) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .detached)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.settings), edited)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
            for expected in [nil, "*", other] {
                try assertRefused(fixture, reason: .foreignActivation, replacingLoopback: expected)
            }
        }
    }

    func testUseClearsStaleRecordBeforeAllowingASeparateLoopbackTakeover() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [api: "original-key"], "model": "original-model"])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let external = [base: local, auth: "local-proxy-token", "KEEP": "1"]
            try fixture.writeSettings(["env": external])
            XCTAssertThrowsError(try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:),
                                                            replacingLoopback: local)) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .detached)
            }
            var expected = external
            expected[api] = "original-key"
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], expected)
            XCTAssertEqual(try fixture.readSettings()["model"] as? String, "original-model")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))

            try assertRefused(fixture, reason: .loopbackInUse(local, stashKeys: ["model"]))
            let activation = try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:),
                                                        replacingLoopback: local)
            XCTAssertEqual(activation.replacedLoopback, local)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], expected)
            XCTAssertEqual(try fixture.readSettings()["model"] as? String, "original-model")
        }
    }

    func testRefusesToDetachWhenEditorReinstatesTheRecordedConnection() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["model": "original-model"])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let applied = try Data(contentsOf: fixture.settings)
            let record = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            try fixture.writeSettings(["env": [:]])
            let racing = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                try fixture.writeSettingsBytes(applied)
            }
            XCTAssertThrowsError(try racing.unuse()) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.settings), applied)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), record)
        }
    }

    func testEditedEndpointRefusesSwitchAndRestoreWithoutWriting() throws {
        for key in [base, auth] {
            try withFixture { fixture in
                try fixture.writeSettings(["env": [base: "original-host", auth: "original-token", api: "original-key"],
                                           "model": "original-model"])
                try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
                var env = try fixture.readSettingsEnv()
                env[key] = "https://example.invalid/fixture"
                try fixture.writeSettings(["env": env])
                let settings = try Data(contentsOf: fixture.settings)
                let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
                XCTAssertThrowsError(try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:),
                                                                replacingLoopback: "*")) {
                    XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
                }
                XCTAssertEqual(try Data(contentsOf: fixture.settings), settings)
                XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state)
                try assertRestoreRefused(fixture)
            }
        }
    }

    func testRecordEndpointMustMatchAccountCredentialBeforeSwitch() throws {
        try withFixture { fixture in
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var record = try fixture.readState()
            record["account"] = second.account.rawValue
            record["account_instance_uuid"] = second.accountInstanceUUID.uuidString
            try writeState(fixture, record)
            try assertUnchanged(fixture, reason: .invalidState)
        }
    }

    func testRestoreRefusesEditBetweenReadAndRename() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [api: "original-key"], "model": "original-model"])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            let applied = try Data(contentsOf: fixture.settings)
            let edited = Data(#"{"env":{},"editor":true}"#.utf8)
            let activation = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                try fixture.writeSettingsBytes(edited)
            }
            XCTAssertThrowsError(try activation.unuse()) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.settings), edited)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state)
            try fixture.writeSettingsBytes(applied)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv()[api] as? String, "original-key")
        }
    }

    func testLegacyInterruptedSwitchFallsBackToTheEarlierSnapshot() throws {
        try withFixture { fixture in
            let original = [base: "original-host", auth: "original-token", api: "original-key"]
            try fixture.writeSettings(["env": original])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            // An older release could take over an externally changed address and write a new snapshot.
            var record = try legacyState(fixture, second, secondEndpoint, previous: [base: local, auth: "local-token"])
            record["pending"] = ["device": 0, "inode": 0, "fallback": try targetFields(first, firstEndpoint),
                                 "fallback_previous": legacyPrevious(original)]
            try writeState(fixture, record)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], original)
        }
    }

    func testLegacyPendingAddressAlreadyInSettingsDoesNotProveSwitch() throws {
        try withFixture { fixture in
            let original = [base: "original-host", auth: "original-token", api: "original-key"]
            let fallback = try targetFields(first, firstEndpoint)
            var record = try legacyState(fixture, second, secondEndpoint, previous: original)
            let prior = [base: secondEndpoint.baseURL, auth: firstEndpoint.token]
            record["pending"] = ["device": 0, "inode": 0, "fallback": fallback,
                                 "before": [base: try digest(secondEndpoint.baseURL), auth: try digest(firstEndpoint.token)]]
            try fixture.writeSettings(["env": prior])
            try writeState(fixture, record)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            try assertRestoreRefused(fixture)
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
            try assertRestoreRefused(fixture)
            try fixture.writeSettings(["env": [base: secondEndpoint.baseURL, auth: secondEndpoint.token]])
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String],
                           [base: secondEndpoint.baseURL, auth: "original-token", api: "original-key"])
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

    func testRestorePreservesAddedAPIKeyAndUnrelatedSettings() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "old-host", auth: "old-token", api: "old-key"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            try fixture.writeSettings(["env": [base: firstEndpoint.baseURL, auth: firstEndpoint.token,
                                               api: "manual-key", "OTHER": "manual"]])
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [api])
            XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String],
                           [base: "old-host", auth: "old-token", api: "manual-key", "OTHER": "manual"])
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

    func testPreRenameCheckRefusesSameSizeInPlaceEdits() throws {
        try withFixture { fixture in
            try fixture.writeSettingsBytes(Data(#"{"env":{"KEEP":"a"}}"#.utf8))
            let edited = Data(#"{"env":{"KEEP":"b"}}"#.utf8)
            let activation = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                try fixture.writeSettingsBytes(edited)
            }
            XCTAssertThrowsError(try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.settings), edited)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            XCTAssertEqual(try fixture.readSettingsEnv()["KEEP"] as? String, "b")
        }
    }

    func testFailedSwitchKeepsEarlierActivationAfterConcurrentChange() throws {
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
            XCTAssertEqual(comparisons, 1)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            XCTAssertEqual(try fixture.readSettings()["editor"] as? Int, 1)
            XCTAssertEqual(try fixture.readSettingsEnv()[auth] as? String, firstEndpoint.token)
        }
    }

    func testInterruptedSwitchReconcilesOnEitherSideOfTheSettingsRename() throws {
        try withFixture { fixture in
            let original: [String: String] = [auth: "original-token", api: "original-key"]
            try fixture.writeSettings(["env": original])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let stateURL = fixture.paths.pluginHostActivationFile
            var pending: Data? = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)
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
        for removeDirectory in [false, true] {
            try withFixture { fixture in
                try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
                let removed = removeDirectory ? fixture.settings.deletingLastPathComponent() : fixture.settings
                try FileManager.default.removeItem(at: removed)
                XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [base, auth])
                XCTAssertFalse(FileManager.default.fileExists(atPath: removed.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
                try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            }
        }
    }

    func testUseDetachesBeforeRecreatingAMissingSettingsDirectory() throws {
        try withFixture { fixture in
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let directory = fixture.settings.deletingLastPathComponent()
            try FileManager.default.removeItem(at: directory)
            XCTAssertThrowsError(try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .detached)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
            try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            XCTAssertEqual(try fixture.readSettingsEnv()[auth] as? String, secondEndpoint.token)
        }
    }

    func testExternalTakeoverClearsOnUnuseAndLaunchEvenWithValidCredential() throws {
        for launch in [false, true] {
            try withFixture { fixture in
                try fixture.writeSettings(["env": [api: "original-key", opus: "original-opus"],
                                           "model": "original-model", "advisorModel": "original-advisor"])
                try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
                let external = [base: "https://example.invalid/edited", auth: "editor-token"]
                try fixture.writeSettings(["env": external, "advisorModel": "edited-advisor"])
                let result = try launch
                    ? fixture.activation.unuseInvalid(lookup: endpoint(for:))
                    : fixture.activation.unuse()
                XCTAssertEqual(result?.keptKeys, [base, auth, "advisorModel"])
                let expected = external.merging([api: "original-key", opus: "original-opus"]) { _, original in original }
                XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], expected)
                XCTAssertEqual(try fixture.readSettings()["model"] as? String, "original-model")
                XCTAssertEqual(try fixture.readSettings()["advisorModel"] as? String, "edited-advisor")
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
                try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
                XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
                XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], expected)
                XCTAssertEqual(try fixture.readSettings()["model"] as? String, "original-model")
            }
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
        XCTAssertNil(ControlResponse.parse(replaced)?.stashedHostKeys)
        // Later releases may manage more settings, so names are only checked for shape.
        let names = [auth, "model", "ANTHROPIC_DEFAULT_FABLE_MODEL_NAME", "unexpected", String(repeating: "A", count: 128)]
        let manyNames = (0..<513).map { "ANTHROPIC_DEFAULT_T\($0)_" + String(repeating: "X", count: 100) }
        for field in ["kept_keys", "stashed_keys"] {
            let parsed = ControlResponse.parse(ControlResponse.ok([field: names]))
            XCTAssertEqual(field == "kept_keys" ? parsed?.keptHostKeys : parsed?.stashedHostKeys, names, field)
            let empty = ControlResponse.parse(ControlResponse.ok([field: []]))
            XCTAssertEqual(field == "kept_keys" ? empty?.keptHostKeys : empty?.stashedHostKeys, [], field)
            let invalid: [Any] = ["model", [1], [auth, auth], ["model.name"], [""], ["_model"], ["1model"],
                                  [String(repeating: "A", count: 129)], ["CLAUDE_CODE_MAX_CONTEXT_TO\u{212A}ENS"], ["mod\u{0435}l"],
                                  manyNames]
            for value in invalid {
                XCTAssertNil(ControlResponse.parse(ControlResponse.ok([field: value])), "\(field) \(value)")
            }
            // Every name set an activation can report fits one response line.
            let most = ControlResponse.ok([field: Array(manyNames.prefix(512))])
            XCTAssertLessThan(most.count, 1 << 20, field)
            let mostParsed = ControlResponse.parse(most)
            XCTAssertEqual(field == "kept_keys" ? mostParsed?.keptHostKeys : mostParsed?.stashedHostKeys,
                           Array(manyNames.prefix(512)), field)
        }
    }

    // MARK: - Model settings stashed while the extension is in use

    func testLegacyVersionOneStateUnusesAndRestoresOnlyItsKeys() throws {
        try withFixture { fixture in
            let active: [String: Any] = ["env": [base: firstEndpoint.baseURL, auth: firstEndpoint.token, opus: "gateway/claude-opus"],
                                         "model": "gateway/claude-sonnet"]
            let restored: [String: Any] = ["env": [base: "original-host", auth: "original-token", api: "original-key",
                                                   opus: "gateway/claude-opus"],
                                           "model": "gateway/claude-sonnet"]
            // Written by an earlier release: three keys only, model settings left in place.
            let legacy = try legacyState(fixture, first, firstEndpoint,
                                         previous: [base: "original-host", auth: "original-token", api: "original-key"])
            try fixture.writeSettings(active)
            try writeState(fixture, legacy)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, restored as NSDictionary)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))

            // Switching that record stashes what the settings hold now.
            try fixture.writeSettings(active)
            try writeState(fixture, legacy)
            XCTAssertEqual(try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:)),
                           .init(replacedLoopback: nil, stashedKeys: [opus, "model"]))
            XCTAssertNil(try fixture.readSettings()["model"])
            XCTAssertEqual(try fixture.readState()["version"] as? Int, 2)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, restored as NSDictionary)
        }
    }

    func testLegacyPendingVariantsStillReconcile() throws {
        try withFixture { fixture in
            let original = [base: "original-host", auth: "original-token"]
            var record = try legacyState(fixture, second, secondEndpoint, previous: original)
            let fallback = try targetFields(first, firstEndpoint)
            let before = [base: try digest(firstEndpoint.baseURL), auth: try digest(firstEndpoint.token)]
            let variants: [(String, [String: Any])] = [
                ("fallback_previous and before", ["device": 0, "inode": 0, "before": before, "fallback": fallback,
                                                  "fallback_previous": legacyPrevious(original)]),
                ("no fallback_previous", ["device": 0, "inode": 0, "before": before, "fallback": fallback]),
                ("no before", ["device": 0, "inode": 0, "fallback": fallback, "fallback_previous": legacyPrevious(original)]),
            ]
            for (label, pending) in variants {
                for renamed in [false, true] {
                    let applied = renamed ? secondEndpoint : firstEndpoint
                    try fixture.writeSettings(["env": [base: applied.baseURL, auth: applied.token], "model": "gateway/claude-sonnet"])
                    record["pending"] = pending
                    try writeState(fixture, record)
                    XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), renamed ? second : first, label)
                    let state = try fixture.readState()
                    XCTAssertEqual(state["version"] as? Int, 1, label)
                    XCTAssertNil(state["stash"], label)
                    XCTAssertNil(state["pending"], label)
                    // The model setting the reconciled record left in place is stashed by the next switch.
                    let next = renamed ? first : second
                    let result = try fixture.activation.use(next, endpoint: XCTUnwrap(endpoint(for: next)), lookup: endpoint(for:))
                    XCTAssertEqual(result.stashedKeys, ["model"], label)
                    XCTAssertEqual(try fixture.readState()["version"] as? Int, 2, label)
                    XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [], label)
                    XCTAssertEqual(try fixture.readSettings() as NSDictionary,
                                   ["env": original, "model": "gateway/claude-sonnet"] as NSDictionary, label)
                }
            }
        }
    }

    func testFirstUseStashesEveryManagedKeyAndRestoresExactly() throws {
        try withFixture { fixture in
            let original = managedSettings()
            XCTAssertGreaterThan(try JSONSerialization.data(withJSONObject: picker()).count, 70_000)
            try fixture.writeSettings(original)
            let result = try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), replacingLoopback: "*")
            XCTAssertEqual(result, .init(replacedLoopback: local, stashedKeys: managedNames))

            let activated = try fixture.readSettings()
            let env = try fixture.readSettingsEnv()
            for name in managedEnv.keys { XCTAssertNil(env[name], name) }
            for name in managedSettingNames { XCTAssertNil(activated[name], name) }
            for (name, value) in unmanagedEnv { XCTAssertEqual(env[name] as? NSObject, value as? NSObject, name) }
            for name in ["modelSettings", "availableModels", "other"] {
                XCTAssertEqual(activated[name] as? NSObject, original[name] as? NSObject, name)
            }
            let state = try fixture.readState()
            XCTAssertEqual(state["version"] as? Int, 2)
            let stash = try XCTUnwrap(state["stash"] as? [String: [String: Any]])
            XCTAssertEqual(Set(stash.keys), ["env", "settings"])
            XCTAssertEqual(stash["env"] as NSDictionary?, managedEnv as NSDictionary)
            XCTAssertEqual(Set(try XCTUnwrap(stash["settings"]).keys), Set(managedSettingNames))
            XCTAssertTrue(try XCTUnwrap(stash["settings"])["advisorModel"] is NSNull)

            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
        }
    }

    func testNonLoopbackGatewayAlsoStashesWithoutConfirmation() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "https://example.invalid/gateway", auth: "gateway-token",
                                                   opus: "gateway/claude-opus"],
                                           "model": "gateway/claude-sonnet", "modelPicker": picker(rows: 3)]
            try fixture.writeSettings(original)
            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:)),
                           .init(replacedLoopback: nil, stashedKeys: [opus, "model", "modelPicker"]))
            XCTAssertEqual(try fixture.readSettings() as NSDictionary,
                           ["env": [base: firstEndpoint.baseURL, auth: firstEndpoint.token]] as NSDictionary)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
        }
    }

    func testLoopbackRefusalNamesStashKeysWithoutValues() throws {
        try withFixture { fixture in
            try fixture.writeSettings(managedSettings())
            let refusal = PluginHostActivation.Failure.loopbackInUse(local, stashKeys: managedNames)
            try assertRefused(fixture, reason: refusal)
            try assertRefused(fixture, reason: refusal, replacingLoopback: "http://127.0.0.1:3426")
            for value in ["gateway/", "local-proxy-token", "400000", "Fixture"] {
                XCTAssertFalse(refusal.description.contains(value), value)
            }
            // Only model settings that are present are named.
            try fixture.writeSettings(["env": [base: local, auth: "local-proxy-token", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "1"],
                                       "modelSettings": ["opus": ["maxEffortLevel": "high"]]])
            try assertRefused(fixture, reason: .loopbackInUse(local, stashKeys: []))
        }
    }

    func testEmptyStashKeepsWritingVersionOne() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "32000"],
                                           "modelSettings": ["opus": ["maxEffortLevel": "high"]], "availableModels": ["opus"]]
            try fixture.writeSettings(original)
            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:)),
                           .init(replacedLoopback: nil, stashedKeys: []))
            try assertLegacyReadable(fixture.readState())
            try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            try assertLegacyReadable(fixture.readState())
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
        }
    }

    func testEditsDuringActivationAreKeptAndReported() throws {
        try withFixture { fixture in
            let options = picker(rows: 3)
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token", opus: "gateway/claude-opus",
                                                   sonnet: "gateway/claude-sonnet"],
                                           "model": "gateway/claude-sonnet", "modelPicker": options,
                                           "fallbackModel": ["gateway/claude-haiku"]]
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var document = try fixture.readSettings()
            var env = try fixture.readSettingsEnv()
            document["model"] = "opus"
            env[opus] = "claude-opus-4-1"
            document["modelPicker"] = options
            env[haiku] = "claude-haiku"
            document["env"] = env
            try fixture.writeSettings(document)

            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [opus, "model"])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary,
                           ["env": [base: "original-host", auth: "original-token", opus: "claude-opus-4-1",
                                    sonnet: "gateway/claude-sonnet", haiku: "claude-haiku"],
                            "model": "opus", "modelPicker": options, "fallbackModel": ["gateway/claude-haiku"]] as NSDictionary)
        }
    }

    func testRefusedTakeoverKeepsStashedOriginalsForRestoreAfterRepair() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token",
                                                   opus: "gateway/claude-opus", sonnet: "gateway/claude-sonnet"],
                                           "model": "gateway/claude-sonnet"]
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            try fixture.writeSettings(["env": [base: local, auth: firstEndpoint.token, sonnet: "gateway/claude-sonnet-next"]])
            try assertUnchanged(fixture, reason: .changed, replacingLoopback: local)
            try assertRestoreRefused(fixture)

            try fixture.writeSettings(["env": [base: firstEndpoint.baseURL, auth: firstEndpoint.token,
                                               sonnet: "gateway/claude-sonnet-next"]])
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [sonnet])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary,
                           ["env": [base: "original-host", auth: "original-token", opus: "gateway/claude-opus",
                                    sonnet: "gateway/claude-sonnet-next"],
                            "model": "gateway/claude-sonnet"] as NSDictionary)
        }
    }

    func testSwitchKeepsStashAndStashesNewlyAppearedKeys() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "original-host", auth: "original-token", opus: "gateway/claude-opus"],
                                       "model": "gateway/claude-sonnet"])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var document = try fixture.readSettings()
            var env = try fixture.readSettingsEnv()
            env[haiku] = "gateway/claude-haiku"
            document["env"] = env
            document["model"] = "opus"
            try fixture.writeSettings(document)

            XCTAssertEqual(try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:)),
                           .init(replacedLoopback: nil, stashedKeys: [haiku]))
            XCTAssertNil(try fixture.readSettingsEnv()[haiku])
            XCTAssertEqual(try fixture.readSettings()["model"] as? String, "opus")
            let stash = try XCTUnwrap(fixture.readState()["stash"] as? [String: [String: Any]])
            XCTAssertEqual(stash["env"] as NSDictionary?, [opus: "gateway/claude-opus", haiku: "gateway/claude-haiku"] as NSDictionary)
            XCTAssertEqual(stash["settings"] as NSDictionary?, ["model": "gateway/claude-sonnet"] as NSDictionary)

            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, ["model"])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary,
                           ["env": [base: "original-host", auth: "original-token", opus: "gateway/claude-opus",
                                    haiku: "gateway/claude-haiku"],
                            "model": "opus"] as NSDictionary)
        }
    }

    func testInterruptedFirstStashRollsBackWithEmptyFallbackStash() throws {
        try withFixture { fixture in
            let original = [base: "original-host", auth: "original-token"]
            try fixture.writeSettings(["env": original])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var document = try fixture.readSettings()
            document["model"] = "gateway/claude-sonnet"
            try fixture.writeSettings(document)

            let pending = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)
            let state = try XCTUnwrap(JSONSerialization.jsonObject(with: pending) as? [String: Any])
            XCTAssertEqual(state["version"] as? Int, 2)
            XCTAssertEqual(state["stash"] as? NSDictionary, ["env": [:], "settings": ["model": "gateway/claude-sonnet"]] as NSDictionary)
            let fields = try XCTUnwrap(state["pending"] as? [String: Any])
            XCTAssertEqual(fields["fallback_stash"] as? NSDictionary, ["env": [:], "settings": [:]] as NSDictionary)

            try FileOps.writeAtomically(pending, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            XCTAssertEqual(try fixture.readSettings()["model"] as? String, "gateway/claude-sonnet")
            try assertLegacyReadable(fixture.readState())
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary,
                           ["env": original, "model": "gateway/claude-sonnet"] as NSDictionary)
        }
    }

    func testInterruptedSwitchRestoresFallbackStash() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token", opus: "gateway/claude-opus"],
                                           "modelPicker": picker(rows: 3)]
            for committed in [false, true] {
                try fixture.writeSettings(original)
                try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
                let stash = try XCTUnwrap(fixture.readState()["stash"] as? NSDictionary)
                var pending: Data?
                let switching = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                    pending = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
                }
                if committed { try switching.use(second, endpoint: secondEndpoint, lookup: endpoint(for:)) }
                else { pending = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil) }
                let captured = try XCTUnwrap(pending)
                let fields = try XCTUnwrap((JSONSerialization.jsonObject(with: captured) as? [String: Any])?["pending"] as? [String: Any])
                XCTAssertEqual(fields["fallback_stash"] as? NSDictionary, stash)

                try FileOps.writeAtomically(captured, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
                XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), committed ? second : first)
                XCTAssertEqual(try fixture.readState()["stash"] as? NSDictionary, stash)
                XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
                XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
            }
        }
    }

    func testVersionTwoValidation() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token", opus: "gateway/claude-opus"],
                                           "model": "gateway/claude-sonnet"]
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let valid = try fixture.readState()
            let withPending = try XCTUnwrap(JSONSerialization.jsonObject(
                with: interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)) as? [String: Any])
            let settings = try Data(contentsOf: fixture.settings)
            func rejects(_ state: [String: Any], _ label: String) throws {
                try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: state), to: fixture.paths.pluginHostActivationFile,
                                            mode: 0o600)
                XCTAssertThrowsError(try fixture.activation.active(lookup: endpoint(for:)), label) {
                    XCTAssertEqual($0 as? PluginHostActivation.Failure, .invalidState, label)
                }
                XCTAssertThrowsError(try fixture.activation.unuse(), label)
                XCTAssertEqual(try Data(contentsOf: fixture.settings), settings, label)
            }
            func changed(_ state: [String: Any], _ edit: (inout [String: Any]) -> Void) -> [String: Any] {
                var state = state
                edit(&state)
                return state
            }
            func changedPending(_ edit: @escaping (inout [String: Any]) -> Void) -> [String: Any] {
                changed(withPending) { state in
                    var pending = state["pending"] as? [String: Any] ?? [:]
                    edit(&pending)
                    state["pending"] = pending
                }
            }
            try rejects(changed(valid) { $0["version"] = 1 }, "version 1 with stash")
            try rejects(changed(valid) { $0["version"] = 3 }, "version 3")
            try rejects(changed(valid) { $0.removeValue(forKey: "stash") }, "version 2 without stash")
            try rejects(changed(valid) { $0["stash"] = ["env": [:], "settings": ["modelSettings": [:]]] }, "unmanaged setting")
            try rejects(changed(valid) { $0["stash"] = ["env": ["PATH": "/bin"], "settings": [:]] }, "unmanaged env")
            try rejects(changed(valid) { $0["stash"] = ["env": "x", "settings": [:]] }, "env not an object")
            try rejects(changed(valid) { $0["stash"] = ["env": [:]] }, "missing settings")
            try rejects(changed(valid) { $0["stash"] = ["env": [:], "settings": [:], "extra": [:]] }, "extra stash field")
            try rejects(changedPending { $0.removeValue(forKey: "fallback_stash") }, "fallback without fallback_stash")
            try rejects(changedPending { $0["fallback_stash"] = ["env": ["PATH": "/bin"], "settings": [:]] }, "invalid fallback_stash")
            try rejects(changedPending { pending in
                pending.removeValue(forKey: "fallback")
                pending.removeValue(forKey: "fallback_previous")
            }, "fallback_stash without fallback")
            try rejects(changed(changedPending { _ in }) { state in
                state["version"] = 1
                state.removeValue(forKey: "stash")
            }, "version 1 with fallback_stash")

            try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: valid), to: fixture.paths.pluginHostActivationFile,
                                        mode: 0o600)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
        }
    }

    func testForeignTokenStillRefusedWithModelKeys() throws {
        try withFixture { fixture in
            let other = Fixture(paths: CCHPaths(root: fixture.paths.root.deletingLastPathComponent()
                .appendingPathComponent("other-data")), home: fixture.home)
            try DataLayout.prepare(other.paths.root)
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token", opus: "gateway/claude-opus"],
                                           "model": "gateway/claude-sonnet"]
            try fixture.writeSettings(original)
            try fixture.activation.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            var document = try fixture.readSettings()
            document["model"] = "gateway/claude-sonnet-next"
            try fixture.writeSettings(document)
            let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            for expected in [nil, "*", secondEndpoint.baseURL] {
                try assertRefused(other, reason: .foreignActivation, replacingLoopback: expected)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, ["model"])
        }
    }

    func testRestoreThatWouldExceedSettingsLimitKeepsRecord() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token"], "modelPicker": picker(rows: 2000)]
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            XCTAssertNil(try fixture.readSettings()["modelPicker"])
            var document = try fixture.readSettings()
            document["padding"] = String(repeating: "x", count: 800_000)
            try fixture.writeSettings(document)
            let settings = try Data(contentsOf: fixture.settings)
            let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            XCTAssertThrowsError(try fixture.activation.unuse()) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .unsafeSettings)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.settings), settings)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state)

            document.removeValue(forKey: "padding")
            try fixture.writeSettings(document)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
        }
    }

    func testStateSizeWithLargePickerAndPendingFallback() throws {
        try withFixture { fixture in
            let options = picker()
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token"], "modelPicker": options,
                                           "model": "gateway/claude-sonnet"]
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var pending: Data?
            let switching = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                pending = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            }
            try switching.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))
            let captured = try XCTUnwrap(pending)
            XCTAssertGreaterThan(captured.count, 140_000)
            XCTAssertLessThan(captured.count, 8 * 1024 * 1024)
            let state = try XCTUnwrap(JSONSerialization.jsonObject(with: captured) as? [String: Any])
            let stash = try XCTUnwrap(state["stash"] as? [String: [String: Any]])
            XCTAssertEqual(stash["settings"]?["modelPicker"] as? NSDictionary, options as NSDictionary)
            let fallback = try XCTUnwrap((state["pending"] as? [String: Any])?["fallback_stash"] as? NSDictionary)
            XCTAssertEqual(fallback, stash as NSDictionary)

            try FileOps.writeAtomically(captured, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), second)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
        }
    }

    func testStashKeyNames() {
        for name in ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_MODEL", "ANTHROPIC_SMALL_FAST_MODEL", "CLAUDE_CODE_SUBAGENT_MODEL",
                     "CLAUDE_CODE_AUTO_MODE_MODEL", "CLAUDE_CODE_MAX_CONTEXT_TOKENS", "ANTHROPIC_DEFAULT_FABLE_MODEL",
                     "ANTHROPIC_DEFAULT_OPUS_MODEL_NAME", "ANTHROPIC_DEFAULT_X1_MODEL_DESCRIPTION",
                     "ANTHROPIC_DEFAULT_HAIKU_MODEL_SUPPORTED_CAPABILITIES", "ANTHROPIC_CUSTOM_MODEL_OPTION",
                     "ANTHROPIC_CUSTOM_MODEL_OPTION_SUPPORTED_CAPABILITIES"] {
            XCTAssertTrue(PluginHostActivation.StashKey.isEnvName(name), name)
        }
        for name in ["ANTHROPIC_DEFAULT_MODEL_NAME", "ANTHROPIC_DEFAULT__MODEL", "ANTHROPIC_DEFAULT_opus_MODEL",
                     "ANTHROPIC_DEFAULT_OPUS_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL_LABEL", "ANTHROPIC_MODEL_HINT",
                     "ANTHROPIC_SMALL_FAST_MODEL_AWS_REGION", "CLAUDE_CODE_MAX_OUTPUT_TOKENS", "CLAUDE_CODE_SUBAGENT_MODEL_FORCE",
                     "ANTHROPIC_CUSTOM_MODEL_OPTION_LABEL", base, auth, api, "model", "PATH", ""] {
            XCTAssertFalse(PluginHostActivation.StashKey.isEnvName(name), name)
        }
    }

    func testRepeatedUseOfTheActiveEndpointChangesNothing() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token"], "modelPicker": picker(rows: 3)]
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var document = try fixture.readSettings()
            document["model"] = "gateway/claude-sonnet"
            try fixture.writeSettings(document)
            let settings = try Data(contentsOf: fixture.settings)
            let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)

            var wrote = false
            let repeating = PluginHostActivation(paths: fixture.paths, home: fixture.home) { wrote = true }
            for expected in [nil, "*"] {
                XCTAssertEqual(try repeating.use(first, endpoint: firstEndpoint, lookup: endpoint(for:), replacingLoopback: expected),
                               .init(replacedLoopback: nil, stashedKeys: []))
            }
            XCTAssertFalse(wrote)
            XCTAssertEqual(try Data(contentsOf: fixture.settings), settings)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state)
            // A confirmed address is not this root's own activation.
            XCTAssertThrowsError(try repeating.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                                   replacingLoopback: firstEndpoint.baseURL)) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state)

            // Preserve an API key added during the activation.
            var env = try fixture.readSettingsEnv()
            env[api] = "user-key"
            document["env"] = env
            try fixture.writeSettings(document)
            try assertUnchanged(fixture, reason: .changed)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [api])
            var expected = original
            expected["env"] = [base: "original-host", auth: "original-token", api: "user-key"]
            expected["model"] = "gateway/claude-sonnet"
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, expected as NSDictionary)
        }
    }

    func testInterruptedSwitchStashingANewSettingIsKeptAfterTheAddressIsEdited() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token"], "modelPicker": picker(rows: 3)]
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var document = try fixture.readSettings()
            document["model"] = "gateway/claude-sonnet"
            try fixture.writeSettings(document)

            var pending: Data?
            let switching = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                pending = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            }
            XCTAssertEqual(try switching.use(second, endpoint: secondEndpoint, lookup: endpoint(for:)),
                           .init(replacedLoopback: nil, stashedKeys: ["model"]))
            // Stopped between the rename and the commit, then an editor changes the address and keeps the token.
            try FileOps.writeAtomically(XCTUnwrap(pending), to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            var edited = try fixture.readSettings()
            var env = try fixture.readSettingsEnv()
            env[base] = "http://127.0.0.1:41009"
            edited["env"] = env
            try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: edited), to: fixture.settings, mode: 0o600)

            XCTAssertTrue(try fixture.activation.hasRecordedUse(of: second.pluginID))
            try assertRestoreRefused(fixture)
            env[base] = secondEndpoint.baseURL
            edited["env"] = env
            try fixture.writeSettings(edited)
            XCTAssertEqual(try fixture.activation.unuse { $0 == second }?.keptKeys, [])
            var expected = original
            expected["model"] = "gateway/claude-sonnet"
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, expected as NSDictionary)
        }
    }

    func testConcurrentChangeLeavesPendingStateBytes() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "original-host", auth: "original-token"], "model": "gateway/claude-sonnet"])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let pending = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)
            try FileOps.writeAtomically(pending, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            var foreign = try fixture.readSettings()
            foreign["env"] = [base: "http://127.0.0.1:41003", auth: "cchp_" + String(repeating: "C", count: 43)]
            let foreignBytes = try JSONSerialization.data(withJSONObject: foreign)
            var edits = 0
            let racing = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                edits += 1
                try FileOps.writeAtomically(foreignBytes, to: fixture.settings, mode: 0o600)
            }
            XCTAssertThrowsError(try racing.use(second, endpoint: secondEndpoint, lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed)
            }
            XCTAssertEqual(edits, 1)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), pending)
            XCTAssertEqual(try Data(contentsOf: fixture.settings), foreignBytes)
        }
    }

    func testKeysThatDifferOnlyByCanonicalEquivalenceAreRefused() throws {
        try withFixture { fixture in
            let kelvin = "CLAUDE_CODE_MAX_CONTEXT_TO\u{212A}ENS"
            let colliding = "{\"env\":{\"\(base)\":\"original-host\",\"CLAUDE_CODE_MAX_CONTEXT_TOKENS\":1,\"\(kelvin)\":2}}"
            try fixture.writeSettingsBytes(Data(colliding.utf8))
            try assertRefused(fixture, reason: .unsafeSettings)
            let nested = "{\"env\":{\"\(base)\":\"original-host\"},\"other\":[{\"\(kelvin)\":1,\"CLAUDE_CODE_MAX_CONTEXT_TOKENS\":2}]}"
            try fixture.writeSettingsBytes(Data(nested.utf8))
            try assertRefused(fixture, reason: .unsafeSettings)

            try fixture.writeSettings(["env": [base: "original-host", auth: "original-token"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let edited = "{\"env\":{\"\(base)\":\"\(firstEndpoint.baseURL)\",\"\(auth)\":\"\(firstEndpoint.token)\","
                + "\"CLAUDE_CODE_MAX_CONTEXT_TOKENS\":1,\"\(kelvin)\":2}}"
            try fixture.writeSettingsBytes(Data(edited.utf8))
            let settings = try Data(contentsOf: fixture.settings)
            let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            XCTAssertThrowsError(try fixture.activation.unuse()) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .unsafeSettings)
            }
            XCTAssertEqual(try Data(contentsOf: fixture.settings), settings)
            XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state)
        }
    }

    func testStagedSettingsFileShowsWhetherFirstUseRenamedIt() throws {
        for renamed in [false, true] {
            try withFixture { fixture in
                let original = [base: firstEndpoint.baseURL, auth: "proxy-token", api: "original-key"]
                try fixture.writeSettings(["env": original])
                let stateURL = fixture.paths.pluginHostActivationFile
                let pending: Data
                if renamed {
                    var captured: Data?
                    let activation = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                        captured = try Data(contentsOf: stateURL)
                    }
                    try activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:),
                                       replacingLoopback: firstEndpoint.baseURL)
                    pending = try XCTUnwrap(captured)
                } else {
                    pending = try interruptedPending(fixture, first, firstEndpoint, replacingLoopback: firstEndpoint.baseURL)
                }
                try FileOps.writeAtomically(pending, to: stateURL, mode: 0o600)
                let editorBytes = try Data(contentsOf: fixture.settings)
                try FileOps.writeAtomically(editorBytes, to: fixture.settings, mode: 0o600)
                XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), renamed ? first : nil)
                XCTAssertEqual(try stagedFiles(fixture), [])
                XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, renamed ? [] : nil)
                XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], original)
            }
        }
    }

    func testStagedFileDecidesAnInterruptedSwitchAfterAnEditorReplacesTheConnection() throws {
        for renamed in [true, false] {
            try withFixture { fixture in
                try interruptedSwitch(fixture, renamed: renamed)
                XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), renamed ? second : first, "renamed \(renamed)")
                XCTAssertNil(try fixture.readState()["pending"], "renamed \(renamed)")
                XCTAssertEqual(try stagedFiles(fixture), [], "renamed \(renamed)")
                guard case .detached? = try fixture.activation.unuse() else {
                    return XCTFail("Stale recovered record was not detached")
                }
                XCTAssertEqual(try fixture.readSettingsEnv() as? [String: String], editedConnection)
                XCTAssertEqual(try fixture.readSettings()["model"] as? String, renamed ? "gateway/claude-sonnet" : nil)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.pluginHostActivationFile.path))
            }
        }
    }

    func testStagedFileLookupErrorKeepsThePendingSwitch() throws {
        try withFixture { fixture in
            let pending = try interruptedSwitch(fixture, renamed: false)
            let name = try stagedName(of: pending)
            let settings = try Data(contentsOf: fixture.settings)
            let failing = PluginHostActivation(paths: fixture.paths, home: fixture.home, beforeCompare: {}) { _, _, _ in
                errno = EIO
                return -1
            }
            for (label, call) in [("active", { _ = try failing.active(lookup: self.endpoint(for:)) }),
                                  ("recorded", { _ = try failing.hasRecordedUse(of: self.second.pluginID) }),
                                  ("unuse", { _ = try failing.unuse() }),
                                  ("use", { _ = try failing.use(self.first, endpoint: self.firstEndpoint, lookup: self.endpoint(for:)) })]
                as [(String, () throws -> Void)] {
                XCTAssertThrowsError(try call(), label) { XCTAssertEqual($0 as? PluginHostActivation.Failure, .io, label) }
                XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), pending, label)
                XCTAssertEqual(try Data(contentsOf: fixture.settings), settings, label)
                XCTAssertEqual(try stagedFiles(fixture), [name], label)
            }
            // Once the staged file can be looked up, the switch rolls back and the file is removed.
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            XCTAssertNil(try fixture.readState()["pending"])
            XCTAssertEqual(try stagedFiles(fixture), [])
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [base, auth])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, ["env": editedConnection] as NSDictionary)
        }
    }

    func testStagedNameHeldByAnotherFileKeepsThePendingSwitch() throws {
        for symlink in [false, true] {
            try withFixture { fixture in
                let pending = try interruptedSwitch(fixture, renamed: false)
                let name = try stagedName(of: pending)
                let staged = fixture.settings.deletingLastPathComponent().appendingPathComponent(name)
                try FileManager.default.removeItem(at: staged)
                if symlink { try FileManager.default.createSymbolicLink(at: staged, withDestinationURL: fixture.settings) }
                else { try Data("foreign".utf8).write(to: staged) }
                let settings = try Data(contentsOf: fixture.settings)
                for (label, call) in [("active", { _ = try fixture.activation.active(lookup: self.endpoint(for:)) }),
                                      ("unuse", { _ = try fixture.activation.unuse() }),
                                      ("use", { _ = try fixture.activation.use(self.first, endpoint: self.firstEndpoint,
                                                                               lookup: self.endpoint(for:)) })]
                    as [(String, () throws -> Void)] {
                    let context = "symlink \(symlink) \(label)"
                    XCTAssertThrowsError(try call(), context) {
                        XCTAssertEqual($0 as? PluginHostActivation.Failure, .invalidState, context)
                    }
                    XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), pending, context)
                    XCTAssertEqual(try Data(contentsOf: fixture.settings), settings, context)
                    let kind = try FileManager.default.attributesOfItem(atPath: staged.path)[.type] as? FileAttributeType
                    XCTAssertEqual(kind, symlink ? .typeSymbolicLink : .typeRegular, context)
                    if !symlink { XCTAssertEqual(try Data(contentsOf: staged), Data("foreign".utf8), context) }
                }
            }
        }
    }

    func testStagedNameMustNameAStagedFile() throws {
        try withFixture { fixture in
            try fixture.writeSettings(["env": [base: "original-host", auth: "original-token"]])
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let captured = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)
            let valid = try XCTUnwrap(JSONSerialization.jsonObject(with: captured) as? [String: Any])
            let name = try XCTUnwrap((valid["pending"] as? [String: Any])?["staged_name"] as? String)
            let uuid = String(name.dropFirst(".host-activation-".count).dropLast(".tmp".count))
            let settings = try Data(contentsOf: fixture.settings)
            for bad in ["../" + name, "sub/" + name, "/tmp/" + name, ".host-activation-not-a-uuid.tmp", "x" + name, name + ".x",
                        name.replacingOccurrences(of: ".tmp", with: ""), ".host-activation-\(uuid).tmp/..", "",
                        ".host-activation-" + uuid.replacingOccurrences(of: "-", with: "_") + ".tmp",
                        ".host-activation-\u{0661}" + uuid.dropFirst() + ".tmp", "settings.json"] as [Any] + [1, NSNull()] {
                var state = valid
                var pending = try XCTUnwrap(state["pending"] as? [String: Any])
                pending["staged_name"] = bad
                state["pending"] = pending
                let bytes = try JSONSerialization.data(withJSONObject: state)
                try FileOps.writeAtomically(bytes, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
                XCTAssertThrowsError(try fixture.activation.active(lookup: endpoint(for:)), "\(bad)") {
                    XCTAssertEqual($0 as? PluginHostActivation.Failure, .invalidState, "\(bad)")
                }
                XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), bytes, "\(bad)")
                XCTAssertEqual(try Data(contentsOf: fixture.settings), settings, "\(bad)")
                XCTAssertEqual(try stagedFiles(fixture), [name], "\(bad)")
            }
            // Older pending records without the name still reconcile by the settings themselves.
            var state = valid
            var pending = try XCTUnwrap(state["pending"] as? [String: Any])
            pending.removeValue(forKey: "staged_name")
            state["pending"] = pending
            try writeState(fixture, state)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            try FileOps.writeAtomically(captured, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            XCTAssertEqual(try fixture.activation.active(lookup: endpoint(for:)), first)
            XCTAssertEqual(try stagedFiles(fixture), [])
        }
    }

    func testManagedKeyNamesAndCountFitTheControlResponse() throws {
        func tier(_ length: Int) -> String {
            "ANTHROPIC_DEFAULT_" + String(repeating: "X", count: length - 47) + "_MODEL_SUPPORTED_CAPABILITIES"
        }
        XCTAssertTrue(PluginHostActivation.StashKey.isEnvName(tier(72)))
        XCTAssertTrue(PluginHostActivation.StashKey.isEnvName(tier(128)))
        XCTAssertFalse(PluginHostActivation.StashKey.isEnvName(tier(129)))
        try withFixture { fixture in
            var env: [String: Any] = [base: "original-host", auth: "original-token", tier(72): "effort", tier(128): "effort",
                                      tier(129): "kept"]
            for index in 0..<65 { env["ANTHROPIC_DEFAULT_T\(index)_MODEL"] = "gateway/claude-\(index)" }
            let original: [String: Any] = ["env": env, "model": "gateway/claude-sonnet"]
            try fixture.writeSettings(original)
            let stashed = try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:)).stashedKeys
            XCTAssertEqual(stashed.count, 68)
            XCTAssertEqual(try fixture.readSettingsEnv()[tier(129)] as? String, "kept")
            let used = ControlResponse.parse(ControlResponse.ok(["account": "first", "plugin": "hello-http",
                                                                 "waiting_for_vm": false, "stashed_keys": stashed]))
            XCTAssertEqual(used?.stashedHostKeys, stashed)

            var document = try fixture.readSettings()
            var current = try fixture.readSettingsEnv()
            for name in stashed where name != "model" { current[name] = "edited" }
            document["env"] = current
            document["model"] = "edited"
            try fixture.writeSettings(document)
            let kept = try XCTUnwrap(fixture.activation.unuse()?.keptKeys)
            XCTAssertEqual(Set(kept), Set(stashed))
            XCTAssertEqual(ControlResponse.parse(ControlResponse.ok(["kept_keys": kept]))?.keptHostKeys, kept)

            // More managed settings than a response reports are refused before anything is written.
            var crowded = env
            for index in 65..<253 { crowded["ANTHROPIC_DEFAULT_T\(index)_MODEL"] = "gateway/claude-\(index)" }
            try fixture.writeSettings(["env": crowded, "model": "gateway/claude-sonnet"])
            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:)).stashedKeys.count, 256)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            crowded["ANTHROPIC_DEFAULT_T253_MODEL"] = "gateway/claude-253"
            try fixture.writeSettings(["env": crowded, "model": "gateway/claude-sonnet"])
            try assertRefused(fixture, reason: .unsafeSettings)

            // A record can't hold more either.
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            var state = try fixture.readState()
            state["stash"] = ["env": Dictionary(uniqueKeysWithValues: (0..<257).map { ("ANTHROPIC_DEFAULT_T\($0)_MODEL", "x") }),
                              "settings": [:]]
            try writeState(fixture, state)
            XCTAssertThrowsError(try fixture.activation.active(lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .invalidState)
            }
        }
    }

    func testPendingFallbackMustBeAnObject() throws {
        try withFixture { fixture in
            for stashing in [false, true] {
                var original: [String: Any] = ["env": [base: "original-host", auth: "original-token"]]
                if stashing { original["model"] = "gateway/claude-sonnet" }
                try fixture.writeSettings(original)
                try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
                let captured = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)
                let valid = try XCTUnwrap(JSONSerialization.jsonObject(with: captured) as? [String: Any])
                XCTAssertEqual(valid["version"] as? Int, stashing ? 2 : 1)
                let settings = try Data(contentsOf: fixture.settings)
                func rejects(_ edit: (inout [String: Any], inout [String: Any]) -> Void, _ label: String) throws {
                    var state = valid
                    var pending = try XCTUnwrap(state["pending"] as? [String: Any])
                    edit(&state, &pending)
                    state["pending"] = pending
                    let bytes = try JSONSerialization.data(withJSONObject: state)
                    try FileOps.writeAtomically(bytes, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
                    XCTAssertThrowsError(try fixture.activation.active(lookup: endpoint(for:)), label) {
                        XCTAssertEqual($0 as? PluginHostActivation.Failure, .invalidState, label)
                    }
                    XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), bytes, label)
                    XCTAssertEqual(try Data(contentsOf: fixture.settings), settings, label)
                }
                let emptyStash: [String: Any] = ["env": [:], "settings": [:]]
                for bad in [NSNull(), false, [Any]()] as [Any] {
                    let label = "stashing \(stashing) fallback \(bad)"
                    try rejects({ _, pending in pending["fallback"] = bad }, label)
                    if stashing {
                        try rejects({ _, pending in
                            pending["fallback"] = bad
                            pending.removeValue(forKey: "fallback_stash")
                        }, label + " without fallback_stash")
                        try rejects({ state, pending in
                            state["version"] = 1
                            state.removeValue(forKey: "stash")
                            pending["fallback"] = bad
                        }, label + " version 1 with fallback_stash")
                    } else {
                        try rejects({ _, pending in
                            pending["fallback"] = bad
                            pending["fallback_stash"] = emptyStash
                        }, label + " version 1 with fallback_stash")
                    }
                }
                if !stashing {
                    try rejects({ _, pending in pending["fallback_stash"] = emptyStash }, "version 1 with fallback_stash")
                }

                try FileOps.writeAtomically(captured, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
                XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
                XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
            }
        }
    }

    func testRefusedUseLeavesAPendingRecordUntouched() throws {
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token"], "model": "gateway/claude-sonnet"]
            try fixture.writeSettings(original)
            try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
            let applied = try fixture.readSettings()
            let pending = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)
            let foreign = "cchp_" + String(repeating: "C", count: 43)
            let cases: [(String, [String: Any], [String: Any], PluginHostActivation.Failure)] = [
                ("foreign token", [auth: foreign], [:], .foreignActivation),
                ("loopback", [base: local], [:], .changed),
                ("conflict", [:], ["apiKeyHelper": "/bin/echo"], .conflict("apiKeyHelper")),
            ]
            for (label, envEdit, documentEdit, reason) in cases {
                var document = applied.merging(documentEdit) { $1 }
                document["env"] = (applied["env"] as? [String: Any] ?? [:]).merging(envEdit) { $1 }
                try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: document), to: fixture.settings, mode: 0o600)
                try FileOps.writeAtomically(pending, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
                XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), pending, label)
                try assertUnchanged(fixture, reason: reason)
            }

            try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: applied), to: fixture.settings, mode: 0o600)
            try FileOps.writeAtomically(pending, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
            XCTAssertEqual(try fixture.activation.unuse()?.keptKeys, [])
            XCTAssertEqual(try fixture.readSettings() as NSDictionary, original as NSDictionary)
        }
    }

    func testManagedNamesAreASCIIOnly() throws {
        let kelvin = "CLAUDE_CODE_MAX_CONTEXT_TO\u{212A}ENS"
        for name in [kelvin, "ANTHROPIC_DEFAULT_\u{212A}_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL\u{0301}"] {
            XCTAssertFalse(PluginHostActivation.StashKey.isEnvName(name), name)
        }
        try withFixture { fixture in
            let original: [String: Any] = ["env": [base: "original-host", auth: "original-token", kelvin: 400000]]
            try fixture.writeSettings(original)
            XCTAssertEqual(try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:)).stashedKeys, [])
            XCTAssertEqual(try fixture.readSettingsEnv()[kelvin] as? Int, 400000)
            XCTAssertEqual(try fixture.readState()["version"] as? Int, 1)

            var state = try fixture.readState()
            state["version"] = 2
            state["stash"] = ["env": [kelvin: 400000], "settings": [:]]
            try writeState(fixture, state)
            XCTAssertThrowsError(try fixture.activation.active(lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .invalidState)
            }
            state["stash"] = ["env": [:], "settings": ["mod\u{0435}l": "x"]]
            try writeState(fixture, state)
            XCTAssertThrowsError(try fixture.activation.active(lookup: endpoint(for:))) {
                XCTAssertEqual($0 as? PluginHostActivation.Failure, .invalidState)
            }
        }
    }

    private let local = "http://127.0.0.1:3425"
    private let opus = "ANTHROPIC_DEFAULT_OPUS_MODEL"
    private let sonnet = "ANTHROPIC_DEFAULT_SONNET_MODEL"
    private let haiku = "ANTHROPIC_DEFAULT_HAIKU_MODEL"
    private let managedSettingNames = ["model", "modelPicker", "modelOverrides", "fallbackModel", "advisorModel"]

    private var managedEnv: [String: Any] {
        var env: [String: Any] = [
            "ANTHROPIC_MODEL": "gateway/claude-sonnet", "ANTHROPIC_DEFAULT_MODEL": "gateway/claude-sonnet",
            "ANTHROPIC_SMALL_FAST_MODEL": "gateway/claude-haiku", "CLAUDE_CODE_SUBAGENT_MODEL": "gateway/claude-sonnet",
            "CLAUDE_CODE_AUTO_MODE_MODEL": "gateway/claude-haiku", "CLAUDE_CODE_MAX_CONTEXT_TOKENS": 400000,
            "ANTHROPIC_CUSTOM_MODEL_OPTION": "gateway/claude-custom", "ANTHROPIC_CUSTOM_MODEL_OPTION_NAME": "Fixture custom",
            "ANTHROPIC_CUSTOM_MODEL_OPTION_DESCRIPTION": "Fixture description",
            "ANTHROPIC_CUSTOM_MODEL_OPTION_SUPPORTED_CAPABILITIES": "effort,thinking",
        ]
        for tier in ["OPUS", "SONNET", "HAIKU", "FABLE"] {
            let name = "ANTHROPIC_DEFAULT_\(tier)_MODEL"
            env[name] = "gateway/claude-\(tier.lowercased())"
            env[name + "_NAME"] = "Fixture \(tier.lowercased())"
            env[name + "_DESCRIPTION"] = "Fixture tier"
            env[name + "_SUPPORTED_CAPABILITIES"] = "effort"
        }
        return env
    }

    private let unmanagedEnv: [String: Any] = [
        "KEEP": "1", "CLAUDE_CODE_MAX_OUTPUT_TOKENS": "32000", "CLAUDE_CODE_SUBAGENT_MODEL_FORCE": "1",
        "ANTHROPIC_MODEL_HINT": "kept", "ANTHROPIC_SMALL_FAST_MODEL_AWS_REGION": "us-east-1",
    ]

    /// Env names sort first, then top-level settings in their fixed order.
    private var managedNames: [String] { managedEnv.keys.sorted() + managedSettingNames }

    /// Every managed key with a loopback address, plus settings that must be left alone.
    private func managedSettings() -> [String: Any] {
        var env = managedEnv.merging(unmanagedEnv) { $1 }
        env[base] = local
        env[auth] = "local-proxy-token"
        return ["env": env, "model": "gateway/claude-sonnet", "modelPicker": picker(),
                "modelOverrides": ["claude-opus-4-1": "gateway/claude-opus"], "fallbackModel": ["gateway/claude-haiku", "default"],
                "advisorModel": NSNull(),
                "modelSettings": ["gateway/claude-opus": ["maxEffortLevel": "high"]], "availableModels": ["opus", "sonnet"],
                "other": ["number": 0.125, "enabled": true]]
    }

    /// A `/model` picker generated here; the default is larger than 70 KB.
    private func picker(rows: Int = 600) -> [String: Any] {
        ["replaceBuiltInOptions": true, "options": (0..<rows).map { index in
            ["model": "gateway/claude-model-\(index)", "label": "Gateway model \(index)",
             "description": "Generated picker row \(index) for the fixture", "behavesAs": "sonnet"]
        }]
    }

    private func digest(_ value: Any?) throws -> String {
        let data = try value.map { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) } ?? Data()
        return "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func targetFields(_ reference: PluginHostActivation.Reference, _ target: PluginHostActivation.Endpoint) throws -> [String: Any] {
        ["account": reference.account.rawValue, "account_instance_uuid": reference.accountInstanceUUID.uuidString,
         "plugin_id": reference.pluginID, "token_version": reference.tokenVersion,
         "applied": [base: try digest(target.baseURL), auth: try digest(target.token), api: try digest(nil)]]
    }

    private func legacyPrevious(_ previous: [String: String]) -> [String: [String: Any]] {
        Dictionary(uniqueKeysWithValues: [base, auth, api].map { name in
            (name, previous[name].map { ["present": true, "value": $0] } ?? ["present": false])
        })
    }

    /// A record as an earlier release wrote it, before model settings were stashed.
    private func legacyState(_ fixture: Fixture, _ reference: PluginHostActivation.Reference, _ target: PluginHostActivation.Endpoint,
                             previous: [String: String]) throws -> [String: Any] {
        var fields = try targetFields(reference, target)
        fields["version"] = 1
        fields["settings_path"] = fixture.settings.path
        fields["previous"] = legacyPrevious(previous)
        return fields
    }

    private func writeState(_ fixture: Fixture, _ state: [String: Any]) throws {
        for directory in [fixture.paths.secretsDir, fixture.paths.pluginHostActivationDir] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            XCTAssertEqual(chmod(directory.path, 0o700), 0)
        }
        try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: state), to: fixture.paths.pluginHostActivationFile,
                                    mode: 0o600)
    }

    /// The fields and checks an earlier release applies when it reads the record.
    private func assertLegacyReadable(_ state: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(Set(state.keys), ["version", "settings_path", "account", "account_instance_uuid", "plugin_id",
                                         "token_version", "applied", "previous"], file: file, line: line)
        XCTAssertEqual(state["version"] as? Int, 1, file: file, line: line)
        let applied = try XCTUnwrap(state["applied"] as? [String: String], file: file, line: line)
        XCTAssertEqual(Set(applied.keys), [base, auth, api], file: file, line: line)
        let previous = try XCTUnwrap(state["previous"] as? [String: [String: Any]], file: file, line: line)
        XCTAssertEqual(Set(previous.keys), [base, auth, api], file: file, line: line)
        for entry in previous.values {
            XCTAssertEqual(entry["present"] as? Bool, entry["value"] != nil, file: file, line: line)
        }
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
        try stopBeforeRename(fixture) {
            try $0.use(reference, endpoint: target, lookup: endpoint(for:), replacingLoopback: expected)
        }
    }

    /// Stops a use just before the settings rename, as a crash would: the staged settings file stays
    /// behind with its inode, and the pending state written before it is returned.
    private func stopBeforeRename(_ fixture: Fixture, _ use: (PluginHostActivation) throws -> Void,
                                  file: StaticString = #filePath, line: UInt = #line) throws -> Data {
        let directory = fixture.settings.deletingLastPathComponent()
        var pending: Data?
        var staged: String?
        let interrupted = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
            let data = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            let fields = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["pending"] as? [String: Any]
            let name = try XCTUnwrap(fields?["staged_name"] as? String, file: file, line: line)
            XCTAssertEqual(link(directory.appendingPathComponent(name).path, directory.appendingPathComponent(name + ".kept").path), 0,
                           file: file, line: line)
            pending = data
            staged = name
            throw PluginHostActivation.Failure.io
        }
        XCTAssertThrowsError(try use(interrupted), file: file, line: line)
        let name = try XCTUnwrap(staged, file: file, line: line)
        XCTAssertEqual(rename(directory.appendingPathComponent(name + ".kept").path, directory.appendingPathComponent(name).path), 0,
                       file: file, line: line)
        return try XCTUnwrap(pending, file: file, line: line)
    }

    private let editedConnection = [PluginHostActivation.Key.baseURL.rawValue: "http://127.0.0.1:41009",
                                    PluginHostActivation.Key.authToken.rawValue: "manual-token"]

    /// Switches from `first` to `second`, stashing a model setting added during the first activation, and
    /// stops before or after the settings rename with the pending state left behind. An editor then
    /// replaces both connection keys and deletes the model setting.
    @discardableResult
    private func interruptedSwitch(_ fixture: Fixture, renamed: Bool) throws -> Data {
        try fixture.writeSettings(["env": [base: "original-host", auth: "original-token"]])
        try fixture.activation.use(first, endpoint: firstEndpoint, lookup: endpoint(for:))
        var document = try fixture.readSettings()
        document["model"] = "gateway/claude-sonnet"
        try fixture.writeSettings(document)
        let pending: Data
        if renamed {
            var captured: Data?
            let switching = PluginHostActivation(paths: fixture.paths, home: fixture.home) {
                captured = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
            }
            XCTAssertEqual(try switching.use(second, endpoint: secondEndpoint, lookup: endpoint(for:)).stashedKeys, ["model"])
            pending = try XCTUnwrap(captured)
            XCTAssertEqual(try stagedFiles(fixture), [])
        } else {
            pending = try interruptedPending(fixture, second, secondEndpoint, replacingLoopback: nil)
            XCTAssertEqual(try stagedFiles(fixture), [try stagedName(of: pending)])
        }
        try FileOps.writeAtomically(pending, to: fixture.paths.pluginHostActivationFile, mode: 0o600)
        var edited = try fixture.readSettings()
        edited["env"] = editedConnection
        edited.removeValue(forKey: "model")
        try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: edited), to: fixture.settings, mode: 0o600)
        return pending
    }

    private func stagedName(of pending: Data) throws -> String {
        let fields = (try JSONSerialization.jsonObject(with: pending) as? [String: Any])?["pending"] as? [String: Any]
        return try XCTUnwrap(fields?["staged_name"] as? String)
    }

    private func stagedFiles(_ fixture: Fixture) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: fixture.settings.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".host-activation-") }
    }

    private func assertRestoreRefused(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) throws {
        let settings = try Data(contentsOf: fixture.settings)
        let state = try Data(contentsOf: fixture.paths.pluginHostActivationFile)
        XCTAssertThrowsError(try fixture.activation.unuse(), file: file, line: line) {
            XCTAssertEqual($0 as? PluginHostActivation.Failure, .changed, file: file, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.settings), settings, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.pluginHostActivationFile), state, file: file, line: line)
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
