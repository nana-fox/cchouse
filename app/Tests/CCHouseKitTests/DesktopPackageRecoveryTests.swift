import AppKit
import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class DesktopPackageRecoveryTests: XCTestCase {
    func testStableReconnectResendsLaunchPermissionWithoutCatalogRefresh() async throws {
        let fixture = try Fixture(installed: true, share: true, fixed: true)
        defer { fixture.close() }
        let runtime = fixture.runtime
        let vm = try XCTUnwrap(runtime.readyVM)
        let gate = runtime.hostRevocation.netGate
        runtime.gatewayDidArm(4, generation: gate.current)
        runtime.gatewayStateChanged(.pausedDisconnected, epoch: 4, instance: vm)
        let generation = gate.advance()
        let start = ContinuousClock.now
        runtime.gatewayDidArm(8, generation: generation)
        runtime.gatewayStateChanged(.connected, epoch: 8, instance: vm)
        XCTAssertTrue(runtime.netConnected)
        XCTAssertFalse(runtime.desktopNetworkReady)
        fixture.ping(capabilities: [DesktopGuest.controlCapability, DesktopGuest.appsCapability], build: nil)
        let instance = DesktopGuest.newID()
        try await fixture.guest.handshake(installed: true, window: instance)
        let denied = try await fixture.guest.request("desktop_policy")
        XCTAssertEqual(denied["allow_launch"]?.bool, false)
        let previous = try XCTUnwrap(denied["policy_generation"]?.uint64)
        runtime.finishReconnectStabilityCheck(epoch: 8, generation: generation, now: start + .seconds(29))
        XCTAssertEqual(runtime.retryCount, 1)
        runtime.finishReconnectStabilityCheck(epoch: 8, generation: generation, now: .now + .seconds(30))
        XCTAssertTrue(runtime.desktopNetworkReady)
        XCTAssertEqual(runtime.desktopAppProjection.admission, .available)
        let allowed = try await fixture.guest.request("desktop_policy")
        XCTAssertEqual(allowed["allow_launch"]?.bool, true)
        XCTAssertGreaterThan(try XCTUnwrap(allowed["policy_generation"]?.uint64), previous)
        let focus = Task { try await runtime.desktopApps.focusApp() }
        let activation = try await fixture.guest.request("desktop_activate")
        XCTAssertEqual(activation["policy_generation"], allowed["policy_generation"])
        XCTAssertEqual(activation["instance_id"]?.string, instance)
        try await fixture.guest.reply(activation, [
            "focus_id": try XCTUnwrap(activation["focus_id"]?.string),
            "focus": ["target": "app", "app_id": DesktopGuest.appID, "instance_id": instance]
        ])
        try await focus.value
        XCTAssertEqual(runtime.desktopAppProjection.focus, .app(instance: instance))
    }

    func testGlobalRemovalResumesOnlyBusyAccountAfterRestart() async throws {
        _ = NSApplication.shared
        let a = try Fixture(installed: true)
        defer { a.close() }
        let b = try Fixture(installed: true, sharedStore: a.runtime.store, name: "second")
        defer { b.close() }
        let paths = a.runtime.paths
        let catalog = a.runtime.store.desktopCatalog
        await catalog.startupSweep?.value
        let digest = try XCTUnwrap(a.record().apps.first?.digest)
        let bundle = ["app_version": "1.0", "base_disk_id": digest, "manifest_sha256": digest]
        let entry: [String: Any] = ["id": DesktopGuest.appID, "name": DesktopAppUX.name,
                                    "state": "cached", "bundles": [bundle]]
        let bytes = try JSONSerialization.data(withJSONObject: ["version": 1, "entries": [entry]])
        try FileOps.writeAtomically(bytes, to: paths.appLibraryFile, mode: 0o600)
        catalog.reload()

        let busy = a.serve { guest in
            try await guest.handshake(installed: true)
            let status = try await guest.request("desktop_status")
            try await guest.reply(status, guest.snapshot(installed: true))
            let freeze = try await guest.request("desktop_quiesce")
            let lease = try XCTUnwrap(freeze["lease_id"]?.string)
            try await guest.reply(freeze, ["quiescence": ["lease_id": lease, "purpose": "package", "state": "busy"]])
            try await guest.release(lease)
        }
        let settled = b.serve { guest in
            try await guest.handshake(installed: true)
            try await guest.completeUninstall()
        }
        defer { busy.cancel(); settled.cancel() }
        do {
            try await catalog.remove(using: [a.runtime, b.runtime])
            XCTFail("The first account is busy")
        } catch { XCTAssertEqual(error as? DesktopGuest.Code, .busy) }
        try await busy.value
        try await settled.value
        XCTAssertTrue(try b.record().apps.isEmpty)
        let pending = try XCTUnwrap(catalog.artifacts.library().entries.first)
        XCTAssertEqual(pending.state, .removing)
        XCTAssertEqual(pending.pendingAccounts, [a.runtime.id])

        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        await model.store.desktopCatalog.startupSweep?.value
        let applications = model.extensionsCatalog.applications
        let row = try XCTUnwrap(applications.visibleSpec?.rows.first)
        XCTAssertEqual(row.actionTitle, "继续移除")
        XCTAssertTrue(row.actionEnabled)
        XCTAssertTrue(row.detail.contains("退出 Claude Desktop"))
        XCTAssertEqual(model.desktopRow(for: try XCTUnwrap(model.runtime(a.runtime.id)))?.spec.open, .disabled)

        // The settled account still exists on disk but has no runtime in the retry.
        // Re-enumerating it would make the removal fail with busy.
        let resumed = Task.detached { try await a.guest.completeUninstall() }
        defer { resumed.cancel() }
        try await model.store.desktopCatalog.remove(using: [a.runtime])
        try await resumed.value
        XCTAssertTrue(try a.record().apps.isEmpty)
        XCTAssertTrue(try catalog.artifacts.library().entries.isEmpty)
        XCTAssertNil(applications.visibleSpec)
    }

    func testMissingJobClearsDurablePendingAndReleasesGuestLease() async throws {
        let fixture = try Fixture(pending: true)
        defer { fixture.close() }
        let pending = try XCTUnwrap(fixture.record().pending)
        let service = fixture.serve { guest in
            try await guest.handshake()
            let query = try await guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, pending.jobID)
            try await guest.reply(query, ["ok": false, "code": "invalid_request"])
            let lease = pending.jobID
            try await guest.proveMissing(lease: lease)
            let release = try await guest.request("desktop_release")
            XCTAssertEqual(release["lease_id"]?.string, lease)
            try await guest.reply(release, ["lease_id": lease])
            let status = try await guest.request("desktop_status")
            XCTAssertNil(status["job_id"])
            try await guest.reply(status, guest.snapshot())
        }
        let remove = Task { try await fixture.runtime.desktopApps.uninstall() }
        defer { remove.cancel(); service.cancel() }
        try await service.value
        try await remove.value
        XCTAssertNil(try fixture.record().pending)
        XCTAssertTrue(try fixture.record().apps.isEmpty)
        XCTAssertNil(fixture.runtime.operation)
    }

    func testInvalidatedPackageTicketClearsPendingWithoutDispatch() async throws {
        let fixture = try Fixture(installed: true)
        defer { fixture.close() }
        let writer = fixture.writer
        let unblock = DispatchSemaphore(value: 0)
        let service = fixture.serve { guest in
            let lease = try await guest.prepareUninstall()
            let proof = try await guest.request("desktop_status")
            XCTAssertEqual(proof["lease_id"]?.string, lease)
            writer.afterPendingWrites { _ = unblock.wait(timeout: .now() + 3) }
            try await guest.reply(proof, guest.snapshot(installed: true, quiescence: guest.clear(lease)))
            // The next frame is cleanup. Seeing desktop_package here would prove the invalid ticket was used.
            let freeze = try await guest.request("desktop_quiesce")
            XCTAssertEqual(freeze["lease_id"]?.string, lease)
            try await guest.reply(freeze, ["quiescence": guest.clear(lease)])
            let release = try await guest.request("desktop_release")
            XCTAssertEqual(release["lease_id"]?.string, lease)
            try await guest.reply(release, ["lease_id": lease])
        }
        let remove = Task { try await fixture.runtime.desktopApps.uninstall() }
        defer { unblock.signal(); remove.cancel(); service.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while try fixture.record().pending == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(try fixture.record().pending)
        fixture.runtime.desktopApps.permissionChanged()
        unblock.signal()
        try await service.value
        do {
            try await remove.value
            XCTFail("Unloading was cancelled before dispatch")
        } catch { XCTAssertEqual(error as? DesktopGuest.Code, .notAllowed) }
        XCTAssertNil(try fixture.record().pending)
        XCTAssertEqual(try fixture.record().apps.count, 1)
    }

    func testGuestRefusalOutsidePriorWhitelistChecksDiskAndReleasesLease() async throws {
        let fixture = try Fixture(installed: true)
        defer { fixture.close() }
        let service = fixture.serve { guest in
            let lease = try await guest.prepareUninstall()
            let proof = try await guest.request("desktop_status")
            try await guest.reply(proof, guest.snapshot(installed: true, quiescence: guest.clear(lease)))
            let submit = try await guest.request("desktop_package")
            let job = try XCTUnwrap(submit["job_id"]?.string)
            try await guest.reply(submit, ["ok": false, "code": "keyring_unavailable"])
            let query = try await guest.request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, job)
            try await guest.reply(query, ["ok": false, "code": "invalid_request"])
            try await guest.proveMissing(lease: lease, installed: true)
            let release = try await guest.request("desktop_release")
            try await guest.reply(release, ["lease_id": lease])
        }
        let remove = Task { try await fixture.runtime.desktopApps.uninstall() }
        defer { remove.cancel(); service.cancel() }
        try await service.value
        do {
            try await remove.value
            XCTFail("A refused job cannot report success")
        } catch { XCTAssertEqual(error as? DesktopGuest.Code, .keyringUnavailable) }
        XCTAssertNil(try fixture.record().pending)
        XCTAssertEqual(try fixture.record().apps.count, 1)
    }

    func testMissingJobKeepsPendingWhenDpkgStateCannotBeVerified() async throws {
        let fixture = try Fixture(pending: true)
        defer { fixture.close() }
        let original = try fixture.record()
        let lease = try XCTUnwrap(original.pending?.jobID)
        let service = fixture.serve { guest in
            try await guest.handshake()
            let query = try await guest.request("desktop_status")
            try await guest.reply(query, ["ok": false, "code": "invalid_request"])
            try await guest.proveMissing(lease: lease, incomplete: true)
            // Finishing the operation refreshes policy. A lease release before it would
            // arrive as a different operation on this same ordered stream.
            _ = try await guest.request("desktop_policy")
        }
        let remove = Task { try await fixture.runtime.desktopApps.uninstall() }
        defer { remove.cancel(); service.cancel() }
        try await service.value
        do {
            try await remove.value
            XCTFail("A missing journal entry does not prove dpkg is settled")
        } catch { XCTAssertEqual(error as? DesktopAppError, .packageFailed) }
        XCTAssertEqual(try fixture.record(), original)
    }

    func testExpiredQueuedDesktopFrameCannotReachGuest() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let unblock = DispatchSemaphore(value: 0)
        fixture.writer.afterPendingWrites { _ = unblock.wait(timeout: .now() + 2) }
        do {
            _ = try await fixture.channel.desktop(.hello(boot: DesktopGuest.newID(), client: DesktopGuest.newID(), events: []),
                                                  timeout: 0.02)
            XCTFail("The write queue is still blocked")
        } catch {
            // The request deadline expires before it reaches the write queue.
        }
        unblock.signal()
        await withCheckedContinuation { continuation in
            fixture.channel.afterPendingWrites { continuation.resume() }
        }
        let ready = try fixture.peer.withFD { fd in
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            return poll(&item, 1, 0)
        }
        XCTAssertEqual(ready, 0, "The timed-out desktop frame must never reach the guest")
    }

    func testOnlineExportWithoutDesktopControlOrShareSkipsFreezeForHistoricalAccount() async throws {
        let fixture = try Fixture(registration: false)
        defer { fixture.close() }
        fixture.ping(capabilities: [], build: String(repeating: "b", count: 40))
        try await fixture.exportBackupRoundTrip()
        XCTAssertNil(try DesktopAppRegistration.read(in: fixture.runtime.paths.accountDir(fixture.runtime.id)))
    }

    func testOnlineExportWithoutDesktopControlOrShareSkipsFreezeForAdmittedAccount() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        XCTAssertFalse(try fixture.record().neverAdmitted)
        fixture.ping(capabilities: [], build: String(repeating: "c", count: 40))
        try await fixture.exportBackupRoundTrip()
    }

    func testOnlineExportWithShareButNoDesktopControlStillFailsClosed() async throws {
        let fixture = try Fixture(share: true)
        defer { fixture.close() }
        fixture.ping(capabilities: [], build: AccountDesktopApps.knownLegacyGuestBuilds.first)
        let permit = try XCTUnwrap(fixture.runtime.beginOperation(.exportBackup))
        defer { fixture.runtime.finishOperation(permit) }
        do {
            try await fixture.runtime.desktopApps.freezeForBackup(permit)
            XCTFail("A mounted desktop app share needs a guest quiesce proof")
        } catch { XCTAssertEqual(error as? DesktopAppError, .stopUnverified) }
        XCTAssertFalse(fixture.runtime.desktopApps.backupProofStillBound(permit))
    }

    func testOnlineExportWithDesktopControlStillRequiresClearQuiesce() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let handshake = fixture.serve { try await $0.handshake() }
        try await handshake.value
        let permit = try XCTUnwrap(fixture.runtime.beginOperation(.exportBackup))
        defer { fixture.runtime.finishOperation(permit) }
        let service = Task.detached { [guest = fixture.guest] in
            let freeze = try await guest.request("desktop_quiesce")
            let lease = try XCTUnwrap(freeze["lease_id"]?.string)
            try await guest.reply(freeze, ["quiescence": ["lease_id": lease, "purpose": "backup", "state": "busy"]])
        }
        defer { service.cancel() }
        do {
            try await fixture.runtime.desktopApps.freezeForBackup(permit)
            XCTFail("A busy desktop app must block online export")
        } catch { XCTAssertEqual(error as? DesktopAppError, .stopUnverified) }
        try await service.value
        XCTAssertFalse(fixture.runtime.desktopApps.backupProofStillBound(permit))
    }

    func testLocalBackupFreezeNeverSendsRecoveryFramesAfterGuestGainsDesktopControl() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.ping(capabilities: [], build: nil)
        let permit = try XCTUnwrap(fixture.runtime.beginOperation(.exportBackup))
        defer { fixture.runtime.finishOperation(permit) }
        try await fixture.runtime.desktopApps.freezeForBackup(permit)
        let handshake = fixture.serve { try await $0.handshake() }
        try await handshake.value
        XCTAssertFalse(fixture.runtime.desktopApps.backupProofStillBound(permit))
        do {
            try await fixture.runtime.desktopApps.releaseBackup(permit)
            XCTFail("A local freeze proof that is no longer bound cannot be released as clean")
        } catch { XCTAssertEqual(error as? DesktopAppError, .stopUnverified) }
        let operations = try await fixture.guest.drain()
        XCTAssertFalse(operations.contains("desktop_quiesce"), "\(operations)")
        XCTAssertFalse(operations.contains("desktop_release"), "\(operations)")
        // The local freeze is gone, so a retry has nothing left to release.
        try await fixture.runtime.desktopApps.releaseBackup(permit)
        let retry = try await fixture.guest.drain()
        XCTAssertTrue(retry.isEmpty, "\(retry)")
    }

    @MainActor
    private struct Fixture {
        let ownsRoot: Bool
        let runtime: AccountRuntime
        let writer: SerialFDWriter
        let channel: GuestChannel
        let peer: PluginSocket
        let guest: Guest
        let fd: Int32
        let boot = DesktopGuest.newID()

        init(pending: Bool = false, installed: Bool = false, registration writeRegistration: Bool = true,
             share: Bool = false, fixed: Bool = false, sharedStore: AccountStore? = nil, name: String = "fixture") throws {
            ownsRoot = sharedStore == nil
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-job-\(UUID().uuidString.prefix(12))")
            let store = sharedStore ?? AccountStore(paths: CCHPaths(root: root), secrets: MemorySecretStore())
            try store.prepareDirectories()
            let id = try XCTUnwrap(AccountID(name))
            let proxy = AccountConfig.Proxy(mode: "single", proto: "socks5", endpointLabel: "Fixture",
                                            keychainRef: AccountConfig.keychainRef(for: id))
            let config = AccountConfig(id: id, displayName: "Fixture", macAddress: "02:00:00:00:00:01",
                                       cpus: 2, memoryMiB: 6144, network: fixed ? .fixedNode : .offline,
                                       proxy: fixed ? proxy : nil, machineIdB64: "")
            let directory = store.paths.accountDir(id)
            let configOnDisk = try store.save(config)
            let diskURL = store.paths.disk(id)
            try Data(count: 4096).write(to: diskURL)
            let disk = try DesktopDiskIdentity(disk: diskURL)
            var registration = DesktopAppRegistration(disk: disk, neverAdmitted: false)
            if pending {
                registration.pending = .init(jobID: DesktopGuest.newID(), kind: .install)
            }
            if pending || installed {
                registration.apps = [.init(version: "1.0", digest: String(repeating: "a", count: 64))]
            }
            if writeRegistration { try registration.write(in: directory) }
            let desktopShare = share ? try DesktopArtifactStore.prepareShare(in: store.paths) : nil
            if fixed {
                let ledger: [String: Any] = ["version": 1, "serial": 1, "payload_sha256": String(repeating: "a", count: 64),
                                             "issued_at": "2026-01-01T00:00:00Z", "revoked": []]
                try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: ledger),
                                            to: store.paths.appIndexStateFile, mode: 0o600)
            }
            var fds: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw PluginSocket.Failure.io }
            fd = fds[0]
            writer = SerialFDWriter(fd: fd, generation: 1)
            channel = GuestChannel(writer: writer)
            peer = try PluginSocket(fds[1])
            guest = Guest(peer: peer, channel: channel, boot: boot)
            runtime = AccountRuntime(config: configOnDisk, store: store, guest: channel)
            let vm = runtime.beginStartAttempt(mode: config.network, bootLabel: nil, completion: nil)
            let metadata = fixed ? try DesktopAppMetadataShare(paths: store.paths, diskID: String(repeating: "b", count: 64)) : nil
            runtime.desktopApps.beginVM(vm, disk: disk, registration: writeRegistration ? registration : nil,
                                        share: desktopShare, metadata: metadata, memoryMiB: 6144)
            runtime.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        }

        func record() throws -> DesktopAppRegistration {
            try XCTUnwrap(DesktopAppRegistration.read(in: runtime.paths.accountDir(runtime.id)))
        }

        func ping(capabilities: [String], build: String?) {
            var body: GuestChannel.Body = [
                "guestd_boot_id": .string(boot), "capabilities": .array(capabilities.map { .string($0) })
            ]
            if let build { body["build"] = .string(build) }
            runtime.desktopApps.receivePing(body, vm: runtime.readyVM!)
        }

        func serve(_ body: @escaping @Sendable (Guest) async throws -> Void) -> Task<Void, Error> {
            ping(capabilities: [DesktopGuest.controlCapability], build: nil)
            let guest = guest
            return Task.detached { try await body(guest) }
        }

        /// Without a control-capable peer, no desktop frame may reach the guest at any step.
        func exportBackupRoundTrip() async throws {
            let permit = try XCTUnwrap(runtime.beginOperation(.exportBackup))
            defer { runtime.finishOperation(permit) }
            try await runtime.desktopApps.freezeForBackup(permit)
            XCTAssertTrue(runtime.desktopApps.backupProofStillBound(permit))
            try await runtime.desktopApps.revalidateBackup(permit)
            try await runtime.desktopApps.releaseBackup(permit)
            XCTAssertFalse(runtime.desktopApps.backupProofStillBound(permit))
            let pending = try peer.withFD { fd in
                var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                return poll(&item, 1, 0)
            }
            XCTAssertEqual(pending, 0)
        }

        func close() {
            runtime.teardown(error: nil)
            Darwin.close(fd)
            peer.close()
            if ownsRoot { try? FileManager.default.removeItem(at: runtime.paths.root) }
        }
    }

    private actor Guest {
        let reader: PluginSocketReader
        let channel: GuestChannel
        let boot: String

        init(peer: PluginSocket, channel: GuestChannel, boot: String) {
            reader = PluginSocketReader(peer)
            self.channel = channel
            self.boot = boot
        }

        func handshake(installed: Bool = false, window: String? = nil) async throws {
            let hello = try await request("desktop_hello")
            try await reply(hello, ["events": []])
            let status = try await request("desktop_status")
            XCTAssertNil(status["job_id"])
            try await reply(status, snapshot(installed: installed, window: window))
        }

        func prepareUninstall() async throws -> String {
            try await handshake(installed: true)
            return try await freezeForUninstall()
        }

        func freezeForUninstall() async throws -> String {
            let status = try await request("desktop_status")
            try await reply(status, snapshot(installed: true))
            let freeze = try await request("desktop_quiesce")
            let lease = try XCTUnwrap(freeze["lease_id"]?.string)
            try await reply(freeze, ["quiescence": clear(lease)])
            return lease
        }

        func completeUninstall() async throws {
            let lease = try await freezeForUninstall()
            let proof = try await request("desktop_status")
            try await reply(proof, snapshot(installed: true, quiescence: clear(lease)))
            let submit = try await request("desktop_package")
            XCTAssertEqual(submit["kind"]?.string, "uninstall")
            let job = ["job_id": lease, "app_id": DesktopGuest.appID, "kind": "uninstall", "state": "succeeded"]
            try await reply(submit, ["job": job])
            let query = try await request("desktop_status")
            XCTAssertEqual(query["job_id"]?.string, lease)
            var result = snapshot()
            result["job"] = job
            try await reply(query, result)
            try await release(lease)
        }

        func release(_ lease: String) async throws {
            let freeze = try await request("desktop_quiesce")
            try await reply(freeze, ["quiescence": clear(lease)])
            let release = try await request("desktop_release")
            try await reply(release, ["lease_id": lease])
        }

        func proveMissing(lease: String, installed: Bool = false, incomplete: Bool = false) async throws {
            let refreshed = try await request("desktop_status")
            XCTAssertNil(refreshed["job_id"])
            try await reply(refreshed, snapshot(installed: installed))
            let freeze = try await request("desktop_quiesce")
            XCTAssertEqual(freeze["lease_id"]?.string, lease)
            try await reply(freeze, ["quiescence": clear(lease)])
            let proof = try await request("desktop_status")
            XCTAssertEqual(proof["lease_id"]?.string, lease)
            try await reply(proof, snapshot(installed: installed, incomplete: incomplete, quiescence: clear(lease)))
        }

        /// Every frame the host has sent so far, answering policy frames so none stays pending.
        func drain() async throws -> [String] {
            var operations: [String] = []
            while true {
                let deadline = ContinuousClock.now.advanced(by: .milliseconds(200))
                guard let bytes = try? reader.line(limit: DesktopGuest.maxFrame, by: deadline, exact: true) else {
                    return operations
                }
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let request = object.mapValues(SendableJSON.init)
                let op = try XCTUnwrap(request["op"]?.string)
                operations.append(op)
                if op == "desktop_policy" {
                    try await reply(request, ["policy_generation": try XCTUnwrap(request["policy_generation"]?.uint64)])
                }
            }
        }

        func request(_ op: String) async throws -> [String: SendableJSON] {
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while true {
                let bytes = try reader.line(limit: DesktopGuest.maxFrame, by: deadline, exact: true)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let actual = object["op"] as? String
                let request = object.mapValues(SendableJSON.init)
                if actual == "desktop_policy" {
                    try await reply(request, ["policy_generation": try XCTUnwrap(request["policy_generation"]?.uint64)])
                    if op == actual { return request }
                    continue
                }
                guard actual == op else {
                    XCTFail("Expected \(op), received \(actual ?? "no operation")")
                    throw DesktopGuest.Code.invalidRequest
                }
                return request
            }
        }

        func reply(_ request: [String: SendableJSON], _ payload: [String: Any]) async throws {
            var fields: [String: Any] = [
                "id": try XCTUnwrap(request["id"]?.string), "ok": true, "guestd_boot_id": boot,
                "client_session_id": try XCTUnwrap(request["client_session_id"]?.string), "session_generation": 1
            ]
            fields.merge(payload) { _, value in value }
            let bytes = try JSONSerialization.data(withJSONObject: fields)
            await channel.handle(bytes)
        }

        nonisolated func clear(_ lease: String) -> [String: String] {
            ["lease_id": lease, "purpose": "package", "state": "clear"]
        }

        nonisolated func snapshot(installed: Bool = false, incomplete: Bool = false,
                                  quiescence: [String: String]? = nil, window: String? = nil) -> [String: Any] {
            var entry: [String: Any] = ["app_id": DesktopGuest.appID, "run_state": "stopped", "has_window": false]
            if let window {
                entry["run_state"] = "running"
                entry["has_window"] = true
                entry["instance_id"] = window
            }
            entry["install_state"] = incomplete ? "incomplete" : (installed ? "installed" : "absent")
            if installed && !incomplete {
                entry["app_version"] = "1.0"
                entry["manifest_sha256"] = String(repeating: "a", count: 64)
            }
            var result: [String: Any] = [
                "device": "missing", "session": "legacy", "resource": "unverified",
                "policy_generation": 0, "focus": ["target": "none"],
                "entries": [entry]
            ]
            if let quiescence { result["quiescence"] = quiescence }
            if window != nil {
                for field in ["device", "session", "resource"] { result[field] = "ready" }
            }
            return result
        }
    }
}
