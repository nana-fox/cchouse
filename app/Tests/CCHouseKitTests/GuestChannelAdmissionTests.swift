import AppKit
import CCHCore
import Darwin
import XCTest
@testable import CCHouseKit

@MainActor
final class GuestChannelAdmissionTests: XCTestCase {

    func testPluginPermitKeepsTerminalLiveAndRetainsAccountWriteExclusion() throws {
        let rt = try pluginRuntime()
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        let terminalFD = fds[0]
        let peer = try PluginSocket(fds[1])
        let terminal = rt.terminal
        terminal.adopt(fd: terminalFD, owner: nil, release: { close(terminalFD) }, cwd: nil)
        defer { terminal.close() }
        var externalRevocations = 0
        rt.onExternalSessionsRevoked = { externalRevocations += 1 }
        let permit = try XCTUnwrap(rt.beginPluginEdit("hello-http"))
        XCTAssertNil(rt.lifecycleRefusal)
        XCTAssertNil(rt.operation)
        XCTAssertNil(rt.beginOperation(.exportBackup))
        XCTAssertNil(rt.beginPluginEdit("hello-http"))
        XCTAssertTrue(terminal.isLive)
        terminal.send(source: terminal.view, data: ArraySlice("pwd\r".utf8))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var decoder = PTYFrameDecoder()
        var frames: [PTYFrame] = []
        while frames.count < 2 { frames += try decoder.feed(peer.receive(upTo: 4096, by: deadline)) }
        XCTAssertEqual(frames.map(\.kind), [.open, .data])
        XCTAssertEqual(frames.last?.payload, Data("pwd\r".utf8))
        rt.finishPluginEdit(permit)
        XCTAssertTrue(terminal.isLive)
        XCTAssertEqual(externalRevocations, 0)
    }

    func testRetryFailedPluginStopsBeforeRestarting() async throws {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { peer.close(); guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest)
        defer { rt.teardown(error: nil); try? FileManager.default.removeItem(at: rt.paths.root) }
        let entry = try installHelloHTTP(in: rt)
        let artifact = try ExtensionsUXFixture.installHostManifest(for: entry, in: rt.paths)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        var settings = AccountPluginSettings()
        settings.plugins[entry.id] = .init(enabled: true)
        try settings.write(rt.id, in: rt.paths)
        _ = try PluginSecrets(paths: rt.paths).create(rt.id, plugin: entry.id, instance: settings.accountInstanceUUID)
        let share = try PluginArtifactStore.prepareShare(in: rt.paths)
        let vm = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, pluginShare: share, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        let boot = String(repeating: "a", count: 32)
        reportPluginPing(rt, vm: vm, boot: boot, supported: true, sweep: "clean")
        rt.applyUIPreviewState(mode: .fixedNode, claude: nil)
        rt.plugins.proxy.setNetwork(1)
        rt.plugins.configurationChanged()
        func reply(_ request: [String: Any], _ fields: [String: String]) throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(request["id"]), "ok": true, "guestd_boot_id": boot,
                "sync_generation": try XCTUnwrap(request["sync_generation"]), "forward_ready": true,
                "plugin_sweep_state": "clean", "results": [fields.merging(["id": entry.id]) { _, id in id }]
            ])
            guest.handle(data)
        }
        let initial = try await pluginRequest(from: peer)
        XCTAssertEqual((initial["plugins"] as? [[String: Any]])?.first?["id"] as? String, entry.id)
        try reply(initial, ["state": "failed", "code": "spawn_failed"])
        await Task.yield()
        XCTAssertEqual(rt.plugins.projection(entry).phase, .failed)
        let retry = Task { try await rt.plugins.retry(entry.id) }
        defer { retry.cancel() }
        let stop = try await pluginRequest(from: peer)
        XCTAssertEqual(stop["stop_ids"] as? [String], [entry.id])
        XCTAssertEqual((stop["plugins"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(rt.pluginBeingEdited, entry.id)
        XCTAssertEqual(AccountPluginSettings.read(rt.id, in: rt.paths), .available(settings))
        try reply(stop, ["state": "stopped"])
        try await retry.value
        let start = try await pluginRequest(from: peer)
        XCTAssertEqual((start["plugins"] as? [[String: Any]])?.first?["id"] as? String, entry.id)
        XCTAssertGreaterThan(try XCTUnwrap(start["sync_generation"] as? Int), try XCTUnwrap(stop["sync_generation"] as? Int))
        try reply(start, ["state": "running", "instance_id": String(repeating: "b", count: 32)])
        await Task.yield()
        XCTAssertEqual(rt.plugins.projection(entry).phase, .running)
        XCTAssertNil(rt.pluginBeingEdited)
        XCTAssertEqual(AccountPluginSettings.read(rt.id, in: rt.paths), .available(settings))
    }

    func testOffRequiresExplicitProofAndReportsStopTimeoutAsBusy() async throws {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest)
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        let vm = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        let boot = String(repeating: "a", count: 32)
        reportPluginPing(rt, vm: vm, boot: boot, supported: false, sweep: "clean")
        let permit = try XCTUnwrap(rt.beginPluginEdit("hello-http"))
        defer { rt.finishPluginEdit(permit) }
        let service = Task.detached {
            let reader = PluginSocketReader(peer)
            let line = try reader.line(limit: 4096, by: .now.advanced(by: .seconds(2)))
            let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            XCTAssertEqual(request["stop_ids"] as? [String], ["hello-http"])
            let bytes = try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(request["id"]), "ok": true, "guestd_boot_id": boot,
                "sync_generation": try XCTUnwrap(request["sync_generation"]), "forward_ready": false,
                "plugin_sweep_state": "clean", "results": [["id": "hello-http", "state": "failed", "code": "stop_timeout"]]
            ])
            await guest.handle(bytes)
        }
        do {
            try await rt.plugins.proveStopped("hello-http", owner: permit, timeout: .seconds(2))
            XCTFail("stop_timeout is not a stop proof")
        } catch { XCTAssertEqual(error as? PluginControlError, .busy) }
        try await service.value
    }

    func testOffTimesOutDuringStartAndAcceptsConfirmedStop() async throws {
        let rt = try pluginRuntime()
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        _ = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, completion: nil)
        let permit = try XCTUnwrap(rt.beginPluginEdit("hello-http"))
        defer { rt.finishPluginEdit(permit) }
        do {
            try await rt.plugins.proveStopped("hello-http", owner: permit, timeout: .milliseconds(10))
            XCTFail("A starting VM cannot supply a stop proof")
        } catch { XCTAssertEqual(error as? PluginControlError, .timeout) }
        XCTAssertEqual(rt.vmState, .starting)
        rt.teardown(error: nil)
        try await rt.plugins.proveStopped("hello-http", owner: permit, timeout: .seconds(1))
        XCTAssertEqual(rt.vmState, .stopped)
    }

    func testTemporaryExportWaitsForBrowserBeforePause() async throws {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { peer.close(); guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest)
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        defer { rt.finishOperation(permit) }
        let vm = rt.beginStartAttempt(mode: .offline, bootLabel: nil, networkOverride: .offline, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: vm, desktopReady: false)

        let pause = Task { try await rt.chromiumPause(ttlSecs: 180) }
        defer { pause.cancel() }
        try await Task.sleep(for: .milliseconds(150))
        let quiet = try peer.withFD { fd in
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&ready, 1, 0) == 0
        }
        XCTAssertTrue(quiet, "guestd can answer before the browser has restored its session")
        rt.confirmGuestStartup(for: vm, desktopReady: true)
        let request = try await pluginRequest(from: peer)
        XCTAssertEqual(request["op"] as? String, "chromium_pause")
        XCTAssertEqual(request["for_export"] as? Bool, true)
        guest.handle(try JSONSerialization.data(withJSONObject: [
            "id": try XCTUnwrap(request["id"]), "ok": true, "lease_token": "test-lease"
        ]))
        _ = try await pause.value
    }

    func testTemporaryPauseRejectsExpiredOwnerBeforeSending() async throws {
        let (guest, peer, fd) = try pluginGuest()
        defer { peer.close(); guest.close(); close(fd) }
        let rt = try pluginRuntime(guest: guest)
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        let vm = rt.beginStartAttempt(mode: .offline, bootLabel: nil, networkOverride: .offline, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: vm, desktopReady: false)
        let pause = Task { try await rt.chromiumPause(ttlSecs: 180) }
        try await Task.sleep(for: .milliseconds(150))
        rt.finishOperation(permit)
        do {
            _ = try await pause.value
            XCTFail("A stale owner must not pause Chromium")
        } catch is CancellationError {}
        XCTAssertFalse(guest.hasPendingRequests)
    }

    func testPauseDistinguishesDisconnectFromMissingLease() async throws {
        for disconnect in [false, true] {
            let (guest, peer, fd) = try pluginGuest()
            defer { peer.close(); guest.close(); close(fd) }
            let rt = try pluginRuntime(guest: guest)
            defer { try? FileManager.default.removeItem(at: rt.paths.root) }
            let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
            defer { rt.finishOperation(permit) }
            let pause = Task { try await rt.chromiumPause(ttlSecs: 180) }
            let request = try await pluginRequest(from: peer)
            XCTAssertEqual(request["op"] as? String, "chromium_pause")
            if disconnect {
                guest.dropConnection()
            } else {
                guest.handle(try JSONSerialization.data(withJSONObject: [
                    "id": try XCTUnwrap(request["id"]), "ok": true
                ]))
            }
            do {
                _ = try await pause.value
                XCTFail("An unproven pause cannot yield a lease")
            } catch {
                if disconnect {
                    XCTAssertEqual((error as? GuestChannelError)?.kind, .disconnected)
                } else {
                    XCTAssertEqual(error as? AccountBackupCoordinator.BackupError, .guestFailed("未能确认浏览器已暂停。"))
                }
            }
        }
    }

    func testOnlyExportRequestsControlledChromiumQuit() async throws {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { peer.close(); guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest)
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        for kind in [AccountTxn.Kind.exportBackup, .restore] {
            let permit = try XCTUnwrap(rt.beginOperation(kind))
            defer { rt.finishOperation(permit) }
            let pause = Task { try await rt.chromiumPause(ttlSecs: 180) }
            defer { pause.cancel() }
            let request = try await pluginRequest(from: peer)
            XCTAssertEqual(request["op"] as? String, "chromium_pause")
            XCTAssertEqual(request["for_export"] as? Bool, kind == .exportBackup ? true : nil)
            guest.handle(try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(request["id"]), "ok": true, "lease_token": "test-lease"
            ]))
            let lease = try await pause.value
            XCTAssertEqual(lease.token, "test-lease")
        }
    }

    func testLegacyOnlineExportCanProceedWhenBootNeverAdmittedAnExtension() async throws {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { peer.close(); guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest)
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        for share in [nil, try PluginArtifactStore.prepareShare(in: rt.paths)] {
            let vm = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, pluginShare: share, completion: nil)
            rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
            let boot = String(repeating: "a", count: 32)
            reportPluginPing(rt, vm: vm, boot: boot, supported: false, sweep: "unknown")
            let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
            try await rt.provePluginsQuiescentForExport(owner: permit)
            rt.finishOperation(permit)
        }
        let noSync = try peer.withFD { fd in
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&ready, 1, 0) == 0
        }
        XCTAssertTrue(noSync)
    }

    func testTrialProbeDeadlineSurvivesReconnectAndResetsOnlyForNewBoot() async throws {
        let window = Duration.milliseconds(200)
        let rt = try pluginRuntime(probeWindow: window)
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        rt.pluginShareRoot = try PluginArtifactStore.prepareShare(in: rt.paths)
        rt.bootedMode = .fixedNode
        rt.vmState = .running
        defer { rt.vmState = .stopped }
        func ping(_ boot: String, sweep: String = "clean", capabilities: [String] = []) {
            rt.plugins.receivePing(["guestd_boot_id": .string(String(repeating: boot, count: 32)),
                                    "plugin_sweep_state": .string(sweep),
                                    "capabilities": .array(capabilities.map { .string($0) })],
                                   scheduleReconcile: false)
        }
        ping("a", sweep: "sweeping")
        rt.plugins.disconnected()
        ping("a")
        XCTAssertNil(rt.plugins.supportsGuest)
        guard case .unconfirmed = rt.plugins.trialReadiness else { return XCTFail("Probe still pending") }
        try await Task.sleep(for: window)
        rt.plugins.disconnected()
        ping("a")
        XCTAssertEqual(rt.plugins.supportsGuest, false)
        guard case .unsupported = rt.plugins.trialReadiness else { return XCTFail("Probe window restarted") }
        ping("b")
        XCTAssertNil(rt.plugins.supportsGuest)
        ping("b", capabilities: ["plugin_host"])
        guard case .unsupported = rt.plugins.trialReadiness else { return XCTFail("Legacy host lacks trial") }
        ping("b", capabilities: ["plugin_host", "plugin_trial_v1"])
        guard case .ready(let boot) = rt.plugins.trialReadiness else { return XCTFail("Trial should be ready") }
        XCTAssertEqual(boot, String(repeating: "b", count: 32))
    }

    func testHotEnableAfterProbeExpiresRefreshesCapabilityBeforeSync() async throws {
        _ = try await hotEnableAfterProbeExpires(supported: true)
    }

    func testHotEnableAfterProbeExpiresProjectsUnsupported() async throws {
        let phase = try await hotEnableAfterProbeExpires(supported: false)
        XCTAssertEqual(phase, .unsupported)
    }

    func testHotEnableProbeWithNewBootRequeuesSync() async throws {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { peer.close(); guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest, probeWindow: .milliseconds(1))
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        _ = try await hotEnableHelloHTTP(in: rt, boot: String(repeating: "a", count: 32))
        let newBoot = String(repeating: "b", count: 32)
        let ping = try await pluginRequest(from: peer)
        XCTAssertEqual(ping["op"] as? String, "ping")
        try replyToPluginPing(ping, on: guest, boot: newBoot, supported: true)
        let sync = try await pluginRequest(from: peer)
        XCTAssertEqual(sync["op"] as? String, "plugin_sync")
        XCTAssertEqual(sync["guestd_boot_id"] as? String, newBoot)
        XCTAssertEqual(sync["sync_generation"] as? Int, 1)
        XCTAssertEqual((sync["plugins"] as? [[String: Any]])?.map { $0["id"] as? String }, ["hello-http"])
        do {
            let request = try await pluginRequest(from: peer, timeout: .milliseconds(300))
            XCTFail("Invalidated reconcile sent \(request["op"] ?? "an unknown request")")
        } catch PluginSocket.Failure.timeout {}
    }

    func testHotEnableRetriesWhenCapabilityPingTimesOut() async throws {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { peer.close(); guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest, probeWindow: .milliseconds(1))
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        let boot = String(repeating: "a", count: 32)
        _ = try await hotEnableHelloHTTP(in: rt, boot: boot)
        let ping = try await pluginRequest(from: peer)
        XCTAssertEqual(ping["op"] as? String, "ping")
        // Leave the first request unanswered so the guest channel times it out.
        let retry = try await pluginRequest(from: peer, timeout: .seconds(4))
        guard retry["op"] as? String == "ping" else {
            return XCTFail("Expected another ping after timeout, got \(retry["op"] ?? "no op")")
        }
        XCTAssertNotEqual(retry["id"] as? String, ping["id"] as? String)
        try replyToPluginPing(retry, on: guest, boot: boot, supported: true)
        let sync = try await pluginRequest(from: peer)
        XCTAssertEqual(sync["op"] as? String, "plugin_sync")
        XCTAssertEqual((sync["plugins"] as? [[String: Any]])?.map { $0["id"] as? String }, ["hello-http"])
    }

    private func hotEnableAfterProbeExpires(supported: Bool) async throws -> PluginPhase {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { peer.close(); guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest, probeWindow: .milliseconds(1))
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        let boot = String(repeating: "a", count: 32)
        let entry = try await hotEnableHelloHTTP(in: rt, boot: boot)
        let first = try await pluginRequest(from: peer)
        XCTAssertEqual(first["op"] as? String, "ping")
        let sync: [String: Any]
        if first["op"] as? String == "ping" {
            try replyToPluginPing(first, on: guest, boot: boot, supported: supported)
            sync = try await pluginRequest(from: peer)
        } else {
            sync = first
        }
        XCTAssertEqual(sync["op"] as? String, "plugin_sync")
        XCTAssertEqual((sync["plugins"] as? [[String: Any]])?.map { $0["id"] as? String },
                       supported ? ["hello-http"] : [])
        return rt.plugins.projection(entry).phase
    }

    private func hotEnableHelloHTTP(in rt: AccountRuntime, boot: String) async throws -> PluginLibrary.Entry {
        let entry = try installHelloHTTP(in: rt)
        let share = try PluginArtifactStore.prepareShare(in: rt.paths)
        let vm = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, pluginShare: share, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        reportPluginPing(rt, vm: vm, boot: boot, supported: false, sweep: "sweeping")
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertFalse(rt.plugins.projection(entry).enabled)
        XCTAssertNil(rt.plugins.supportsGuest)
        try await Task.sleep(for: .milliseconds(1))
        var settings = AccountPluginSettings()
        settings.plugins[entry.id] = .init(enabled: true)
        try settings.write(rt.id, in: rt.paths)
        rt.plugins.configurationChanged()
        return entry
    }

    private func pluginRequest(from peer: PluginSocket, timeout: Duration = .seconds(2)) async throws -> [String: Any] {
        let line = try await Task.detached {
            try PluginSocketReader(peer).line(limit: 4096, by: .now.advanced(by: timeout), exact: true)
        }.value
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
    }

    private func replyToPluginPing(_ request: [String: Any], on guest: GuestChannel, boot: String, supported: Bool) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": try XCTUnwrap(request["id"]), "ok": true, "guestd_boot_id": boot,
            "plugin_sync_generation": 0, "plugin_sweep_state": supported ? "clean" : "sweeping",
            "capabilities": supported ? ["plugin_host"] : []
        ])
        guest.handle(data)
    }

    private func installHelloHTTP(in rt: AccountRuntime) throws -> PluginLibrary.Entry {
        let digest = String(repeating: "a", count: 64)
        let manifest = try PluginManifest.decode(Data(#"""
        {"schema":0,"id":"hello-http","name":"Hello HTTP","version":"0.1.0","arch":"linux-arm64",
         "entry":"bin/hello-http","health":{"path":"/healthz"},"capabilities":["http"],
         "http":{"methods":["GET"],"path_prefixes":["/v1/"],"response_types":["text/plain"]}}
        """#.utf8))
        let entry = PluginLibrary.Entry(manifest: manifest, sha256: digest, treeSHA256: digest, source: .local, now: Date())
        var library = PluginLibrary()
        library.plugins.append(entry)
        rt.store.pluginLibrary = library
        return entry
    }

    func testGuestRestartCannotErasePreviousLaunchRiskForExport() async throws {
        let (guest, peer, guestFD) = try pluginGuest()
        defer { guest.close(); close(guestFD) }
        let rt = try pluginRuntime(guest: guest)
        defer { try? FileManager.default.removeItem(at: rt.paths.root) }
        let plugin = try installHelloHTTP(in: rt).id
        var settings = AccountPluginSettings()
        settings.plugins[plugin] = .init(enabled: true)
        try settings.write(rt.id, in: rt.paths)
        let share = try PluginArtifactStore.prepareShare(in: rt.paths)
        let vm = rt.beginStartAttempt(mode: .fixedNode, bootLabel: nil, pluginShare: share, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        let oldBoot = String(repeating: "a", count: 32)
        let newBoot = String(repeating: "b", count: 32)
        reportPluginPing(rt, vm: vm, boot: oldBoot, supported: true, sweep: "clean")
        let enabledLine = try await Task.detached {
            try PluginSocketReader(peer).line(limit: 4096, by: .now.advanced(by: .seconds(2)), exact: true)
        }.value
        let enabled = try XCTUnwrap(try JSONSerialization.jsonObject(with: enabledLine) as? [String: Any])
        XCTAssertEqual((enabled["plugins"] as? [[String: Any]])?.first?["id"] as? String, plugin)
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        defer { rt.finishOperation(permit) }
        reportPluginPing(rt, vm: vm, boot: newBoot, supported: false, sweep: "unknown")
        let service = Task.detached {
            let line = try PluginSocketReader(peer).line(limit: 4096, by: .now.advanced(by: .seconds(2)))
            let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            XCTAssertEqual(request["guestd_boot_id"] as? String, newBoot)
            XCTAssertEqual(request["plugins"] as? [String], [])
            XCTAssertNil(request["stop_ids"])
            let data = try JSONSerialization.data(withJSONObject: [
                "id": try XCTUnwrap(request["id"]), "ok": true, "guestd_boot_id": newBoot,
                "sync_generation": try XCTUnwrap(request["sync_generation"]), "forward_ready": false,
                "plugin_sweep_state": "unknown", "results": []
            ])
            await guest.handle(data)
        }
        do {
            try await rt.provePluginsQuiescentForExport(owner: permit)
            XCTFail("Previously admitted instances require a clean sweep after guestd restarts")
        } catch let error as AccountBackupCoordinator.BackupError {
            guard case .guestFailed = error else { return XCTFail("Expected guest proof failure") }
        }
        try await service.value
    }

    private func pluginGuest() throws -> (GuestChannel, PluginSocket, Int32) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw PluginSocket.Failure.io }
        return (GuestChannel(writer: SerialFDWriter(fd: fds[0], generation: 1)), try PluginSocket(fds[1]), fds[0])
    }

    private func pluginRuntime(guest: GuestChannel? = nil, probeWindow: Duration? = nil) throws -> AccountRuntime {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-plugin-control-\(UUID())")
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("hello-http"))
        let config = AccountConfig(id: id, displayName: "Hello HTTP", macAddress: "02:11:22:33:44:55", cpus: 2,
                                   memoryMiB: 2048, network: .fixedNode,
                                   proxy: .init(mode: "single", proto: "socks5", endpointLabel: "hello-http",
                                                keychainRef: AccountConfig.keychainRef(for: id)), machineIdB64: "AAAA")
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: false)
        let gate = NetGate()
        let runtime = AccountRuntime(config: try store.save(config), store: store, netGate: gate, guest: guest)
        if let probeWindow { runtime.plugins = AccountPlugins(runtime: runtime, gate: gate, probeWindow: probeWindow) }
        return runtime
    }

    private func reportPluginPing(_ runtime: AccountRuntime, vm: UUID, boot: String, supported: Bool, sweep: String) {
        runtime.confirmGuestPing(for: vm, body: [
            "guestd_boot_id": .string(boot), "plugin_sync_generation": .unsigned(0), "plugin_sweep_state": .string(sweep),
            "capabilities": .array(supported ? [.string("plugin_host")] : [])
        ])
    }

    func testPluginStopProofContinuesFromPingGenerationAndWaitsForCleanSweep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-plugin-control-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("hello-http"))
        var config = AccountConfig(id: id, displayName: "Hello HTTP", macAddress: "02:11:22:33:44:55", cpus: 2,
                                   memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        try FileManager.default.createDirectory(at: store.paths.accountDir(id), withIntermediateDirectories: false)
        config = try store.save(config)
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        let guest = GuestChannel(writer: writer)
        defer { guest.close(); close(fds[0]) }
        let peer = try PluginSocket(fds[1])
        let rt = AccountRuntime(config: config, store: store, guest: guest)
        let vm = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        let boot = String(repeating: "a", count: 32)
        rt.confirmGuestPing(for: vm, body: ["guestd_boot_id": .string(boot), "plugin_sync_generation": .unsigned(0),
                                          "plugin_sweep_state": .string("sweeping")])
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        defer { rt.finishOperation(permit); peer.close() }
        let service = Task.detached {
            let reader = PluginSocketReader(peer)
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            for step in 0..<4 {
                let bytes = try reader.line(limit: 4096, by: deadline)
                let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let requestID = try XCTUnwrap(request["id"] as? String)
                let reply: [String: Any]
                if step == 1 {
                    XCTAssertEqual(request["op"] as? String, "ping")
                    reply = ["id": requestID, "ok": true, "guestd_boot_id": boot, "plugin_sync_generation": 20,
                             "plugin_sweep_state": "sweeping"]
                } else {
                    let generation = step == 0 ? 1 : 19 + step
                    XCTAssertEqual(request["op"] as? String, "plugin_sync")
                    XCTAssertEqual(request["sync_generation"] as? Int, generation)
                    XCTAssertEqual(request["plugins"] as? [String], [])
                    XCTAssertNil(request["stop_ids"])
                    if step == 0 {
                        reply = ["id": requestID, "ok": false, "error": "superseded", "code": "stale_generation"]
                    } else {
                        reply = ["id": requestID, "ok": true, "guestd_boot_id": boot, "sync_generation": generation,
                                 "plugin_sweep_state": step == 2 ? "sweeping" : "clean", "forward_ready": true,
                                 "results": [["id": "hello-http", "state": "stopped"]]]
                    }
                }
                let replyLine = try JSONSerialization.data(withJSONObject: reply)
                await guest.handle(replyLine)
            }
        }
        try await rt.plugins.proveStopped(nil, owner: permit, timeout: .seconds(4))
        try await service.value
        XCTAssertEqual(rt.operation, permit)
    }


    func testQuitDropsQueuedInteractionWithoutCuttingStartedFrame() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-guest-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("input"))
        let config = AccountConfig(id: id, displayName: "Input", macAddress: "02:11:22:33:44:55", cpus: 2,
                                   memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        try store.save(config)
        var fds: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair failed") }
        defer { close(fds[0]); close(fds[1]) }
        var bufferSize: Int32 = 4096
        XCTAssertEqual(setsockopt(fds[0], SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size)), 0)
        let writer = SerialFDWriter(fd: fds[0], generation: 1)
        defer { writer.cancelAndDrain() }
        let guest = GuestChannel(writer: writer)
        let rt = AccountRuntime(config: config, store: store, guest: guest)
        let started = GuestProtocol.Request.clipboardSet(String(repeating: "a", count: 512 * 1024))
        guest.send(started)
        var ready = pollfd(fd: fds[1], events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 2000) == 1 else { return XCTFail("First frame did not start") }
        guest.send(.pasteText("queued ordinary input"))
        rt.closeAdmission()
        guest.send(.pasteText("new ordinary input")) { result in
            if case .success = result { XCTFail("Quit admitted a new interaction") }
        }
        guest.send(.ping)

        let first = try started.line(id: "1")
        let last = try GuestProtocol.Request.ping.line(id: "3")
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while !received.suffix(last.count).elementsEqual(last) {
            guard poll(&ready, 1, 2000) == 1 else { return XCTFail("Guest channel did not finish writing") }
            let count = read(fds[1], &buffer, buffer.count)
            guard count > 0 else { return XCTFail("Guest channel closed before the last frame") }
            received.append(buffer, count: count)
        }
        XCTAssertTrue(received == first + last, "The started frame and system traffic are complete, with queued input dropped")
    }
}
