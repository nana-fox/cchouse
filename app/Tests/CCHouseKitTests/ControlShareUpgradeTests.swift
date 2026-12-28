import AppKit
import CCHCore
import CryptoKit
import Darwin
import Foundation
import Virtualization
import XCTest
@testable import CCHouseKit

/// #411: ControlServer error propagation & start/stop refusals (M-04 + #410 stopWedged follow-up),
/// bounded ShareFenceCoordinator & AccountPlugins reconciliation (M-05), and upgrade-aware
/// handshake timeout (M-08).
@MainActor
final class ControlShareUpgradeTests: XCTestCase {
    private var root: URL!
    private let id = AccountID("ctl411")!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        // Keep control.sock path short (< 104 bytes sun_path).
        root = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("cch-411-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("accounts"), withIntermediateDirectories: true)
        try Data("3\n".utf8).write(to: root.appendingPathComponent("layout-version"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeModel(network: NetworkMode = .offline, pendingBinding: Bool = false) throws -> (AppModel, AccountRuntime, String) {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let proxy: AccountConfig.Proxy? = pendingBinding ? .pendingBinding(for: id) : nil
        let cfg = AccountConfig(id: id, displayName: "控制测试", macAddress: "02:11:22:33:44:77",
                                cpus: 2, memoryMiB: 2048, network: network, proxy: proxy, machineIdB64: "AAAA")
        try store.save(cfg)
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        let rt = try XCTUnwrap(model.runtime(id))
        return (model, rt, paths.controlSocket.path)
    }

    private func installBase(in paths: CCHPaths, version: String = "13.20261204.1") throws {
        try FileManager.default.createDirectory(at: paths.baseDir, withIntermediateDirectories: true)
        let diskBytes = Data("source".utf8), efiBytes = Data("efi".utf8)
        try diskBytes.write(to: paths.baseDisk)
        try efiBytes.write(to: paths.baseEFI)
        func sha256Hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        try BaseManifest(version: version, diskID: sha256Hex(Data(version.utf8)),
                         diskSHA256: sha256Hex(diskBytes), diskSize: UInt64(diskBytes.count),
                         efiSHA256: sha256Hex(efiBytes)).encoded().write(to: paths.baseManifest)
    }

    private nonisolated static func sendControl(_ req: ControlRequest, socket: String, timeout: TimeInterval = 5) async throws -> ControlResponse.Parsed {
        try await Task.detached {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw RuntimeError("socket failed") }
            defer { close(fd) }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(socket.utf8)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                raw.copyBytes(from: bytes)
                raw[bytes.count] = 0
            }
            addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { throw RuntimeError("connect failed: \(errno)") }
            let line = req.line()
            let written = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, line.count) }
            guard written == line.count else { throw RuntimeError("write failed") }
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let waitMs = max(1, Int32(deadline.timeIntervalSinceNow * 1000))
                let ready = poll(&pfd, 1, waitMs)
                if ready <= 0 { continue }
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 { break }
                data.append(contentsOf: buf.prefix(n))
                if data.contains(0x0A) { break }
            }
            guard let parsed = ControlResponse.parse(data) else {
                throw RuntimeError("invalid response: \(String(decoding: data, as: UTF8.self))")
            }
            return parsed
        }.value
    }

    func testCLIAndMaintenanceCannotConfirmLowSpaceColdBoot() async throws {
        let (model, rt, socket) = try makeModel()
        defer { model.shutdownControl() }
        model.store.availableBytes = { _ in 1 << 30 }
        rt.onStartVMForTesting = { _, _, completion in
            XCTFail("unexpected boot")
            completion?(.failure(RuntimeError("unexpected boot")))
            return true
        }
        model.powerToggle(rt)
        guard case .lowDiskSpaceStart = model.dialog else { return XCTFail("missing prompt") }
        for request in [ControlRequest.start(id), .sshProxy(id)] {
            let response = try await Self.sendControl(request, socket: socket)
            XCTAssertEqual(response.code, "start_failed")
            XCTAssertEqual(response.error, HostDiskSpaceGuard.startRefusal)
        }
        let permit = try XCTUnwrap(rt.beginOperation(.desktopApps))
        defer { rt.finishOperation(permit) }
        var refused = false
        rt.start(owner: permit, bootNetworkOverride: .offline, desktopMaintenance: true) {
            if case .failure = $0 { refused = true }
        }
        XCTAssertTrue(refused)
        guard case .lowDiskSpaceStart = model.dialog else { return XCTFail("prompt consumed") }
    }

    func testConcurrentCLIStartsCannotAcceptAnOpenDesktopPrompt() async throws {
        let (model, rt, socket) = try makeModel(network: .hostDirect)
        defer { model.shutdownControl() }
        try Data(count: 4096).write(to: rt.paths.disk(id))
        let file = rt.paths.accountDesktopAppsFile(id)
        var old = DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: rt.paths.disk(id)), neverAdmitted: false)
        old.apps = [.init(version: "1.0", digest: String(repeating: "a", count: 64))]
        try old.writeRenumberedLegacy(to: file)
        let original = try Data(contentsOf: file)
        var purposes = [VMBootPurpose]()
        rt.hostMemoryPressure = { .normal }
        rt.onStartVMForTesting = { _, purpose, completion in
            purposes.append(purpose)
            completion?(.failure(RuntimeError("启动替身")))
            return true
        }
        model.performDesktopRemedy(.grantDesktop, for: rt)
        guard case .desktopGrant(let prompt) = model.dialog else { return XCTFail("missing confirmation") }
        let session = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestHome, exec: [])
        let account = id
        async let start = Self.sendControl(.start(account), socket: socket)
        async let attach = Self.sendControl(.attachV2(account, session), socket: socket)
        let responses = try await [start, attach]
        XCTAssertEqual(responses.map(\.error), ["启动替身", "启动替身"])
        XCTAssertEqual(purposes, [.standard, .standard])
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(model.dialog?.id, prompt.id.uuidString)
        model.dialog = nil
        model.acceptDesktopGrant(prompt)
        XCTAssertNotNil(rt.desktopApps.presentation.installed)
        XCTAssertNotEqual(try Data(contentsOf: file), original)
    }

    // MARK: - M-04: ControlServer.withRunningVM error propagation & start/stop refusals

    /// M-04: `.attach`, `.attachV2`, and `.sshProxy` must enforce `rt.powerControl.startRefusal` when stopped.
    func testControlAttachAndSSHProxyEnforceStartRefusal() async throws {
        let (model, _, socket) = try makeModel(network: .fixedNode, pendingBinding: true)
        defer { model.shutdownControl() }

        let legacyResp = try await Self.sendControl(.attach(id, cols: 80, rows: 24, cwd: nil, exec: [], share: .ask), socket: socket)
        XCTAssertEqual(legacyResp.code, "start_failed")
        XCTAssertEqual(legacyResp.error, "需先绑定网络")

        let session = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestHome, exec: ["claude"])
        let attachResp = try await Self.sendControl(.attachV2(id, session), socket: socket)
        XCTAssertEqual(attachResp.code, "start_failed")
        XCTAssertEqual(attachResp.error, "需先绑定网络")

        let sshResp = try await Self.sendControl(.sshProxy(id), socket: socket)
        XCTAssertEqual(sshResp.code, "start_failed")
        XCTAssertEqual(sshResp.error, "需先绑定网络")
    }

    /// M-04: When a running VM timed out with `filesystemDamaged`, `withRunningVM` (and version probe)
    /// must propagate the real `guestStartupError` instead of falling back to generic "启动失败".
    func testControlAttachPropagatesFilesystemDamagedStartupError() async throws {
        let (model, rt, socket) = try makeModel(network: .offline)
        defer { rt.teardown(error: nil); model.shutdownControl() }

        let consoleLog = model.store.paths.logsDir(id).appendingPathComponent("console.log")
        try FileManager.default.createDirectory(at: consoleLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mount: mounting /dev/vda1 on /root failed: Structure needs cleaning\n(initramfs) ".utf8).write(to: consoleLog)

        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        var deadline: (@MainActor () -> Void)?
        rt.didStartMachine(for: instance, consoleSince: .distantPast, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        try XCTUnwrap(deadline)()
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertEqual(rt.guestStartupError, "环境磁盘文件系统损坏，无法正常启动。")
        XCTAssertNil(rt.lastError)

        let session = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestHome, exec: ["claude"])
        let attachResp = try await Self.sendControl(.attachV2(id, session), socket: socket)
        XCTAssertEqual(attachResp.code, "start_failed")
        XCTAssertEqual(attachResp.error, "环境磁盘文件系统损坏，无法正常启动。")

        let versionSession = AttachV2(cols: 80, rows: 24, tty: false, stdin: .null, cwd: .guestHome, exec: ["claude", "--version"])
        let versionResp = try await Self.sendControl(.attachV2(id, versionSession), socket: socket)
        XCTAssertEqual(versionResp.code, "start_failed")
        XCTAssertEqual(versionResp.error, "环境磁盘文件系统损坏，无法正常启动。")

        let sshResp = try await Self.sendControl(.sshProxy(id), socket: socket)
        XCTAssertEqual(sshResp.code, "start_failed")
        XCTAssertEqual(sshResp.error, "环境磁盘文件系统损坏，无法正常启动。")
    }

    /// M-04: When `rt.start()` fails with a real error, `withRunningVM` must propagate that exact
    /// error rather than being preempted by `teardown`'s generic `busy` session revocation.
    func testControlAttachPropagatesRealStartError() async throws {
        let (model, rt, socket) = try makeModel(network: .offline)
        defer { model.shutdownControl() }

        rt.onStartVMForTesting = { _, _, completion in
            completion?(.failure(RuntimeError("模拟真实启动错误")))
            return true
        }
        let session = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestHome, exec: ["claude"])
        let resp = try await Self.sendControl(.attachV2(id, session), socket: socket)
        XCTAssertEqual(resp.code, "start_failed")
        XCTAssertEqual(resp.error, "模拟真实启动错误")
    }

    /// #454: CLI `start_failed` responses across `.start`, `.attachV2`, and `connectGuest` (`.attach`/`.sshProxy`)
    /// must route raw VZError / NSError values through `UserErrorFormatter` instead of leaking raw domains.
    func testControlStartFailedSanitizesRawVZErrorAndNSError() async throws {
        let (model, rt, socket) = try makeModel(network: .offline)
        defer { model.shutdownControl() }

        let rawVZ = NSError(
            domain: "VZErrorDomain",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The virtual machine failed to start."]
        )
        let rawCocoa = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileWriteOutOfSpaceError,
            userInfo: [NSLocalizedDescriptionKey: "The file couldn’t be saved because there isn’t enough space."]
        )

        for rawError in [rawVZ, rawCocoa] {
            let expected = UserErrorFormatter.message(rawError)
            rt.onStartVMForTesting = { _, _, completion in
                completion?(.failure(rawError))
                return true
            }

            let startResp = try await Self.sendControl(.start(id), socket: socket)
            let session = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestHome, exec: ["claude"])
            let attachV2Resp = try await Self.sendControl(.attachV2(id, session), socket: socket)
            let sshResp = try await Self.sendControl(.sshProxy(id), socket: socket)

            for resp in [startResp, attachV2Resp, sshResp] {
                XCTAssertEqual(resp.code, "start_failed")
                XCTAssertEqual(resp.error, expected)
                let message = try XCTUnwrap(resp.error)
                XCTAssertFalse(message.contains("VZErrorDomain"), "raw VZErrorDomain leaked: \(message)")
                XCTAssertFalse(message.contains("NSCocoaErrorDomain"), "raw NSCocoaErrorDomain leaked: \(message)")
                XCTAssertFalse(message.contains("Error Domain="), "raw NSError dump leaked: \(message)")
            }
        }
    }

    /// Wedged stop error reporting: CLI `cch stop` must report an error instead of `{"state":"stopped"}`
    /// when a VM wedges during stop.
    func testControlStopReportsErrorWhenVMStopWedges() async throws {
        let (model, rt, socket) = try makeModel(network: .offline)
        defer { rt.closeAdmission(); _ = rt.stop(force: true); model.shutdownControl() }

        rt.setVMStateForTesting(.running)
        rt.stopGraceForTesting = 0.02
        rt.hardStopRetryLimitForTesting = .milliseconds(80)
        rt.hardStopRetryIntervalForTesting = 0.02
        final class Wedged {}
        let w = Wedged()
        rt.stopTargetForTesting = AccountRuntime.StopTarget(
            id: ObjectIdentifier(w),
            state: { .running },
            canStop: { false },
            stop: { _ in }
        )

        let resp = try await Self.sendControl(.stop(id), socket: socket)
        XCTAssertFalse(resp.ok, "wedged VM stop must not report ok/stopped")
        XCTAssertEqual(resp.code, "stop_failed")
        XCTAssertEqual(resp.error, "环境未能停止，请重启 cchouse")

        // Subsequent stop attempt while wedged must return `stop_failed` immediately via the
        // `!accepted` branch without hanging or double-finishing the control socket.
        let second = try await Self.sendControl(.stop(id), socket: socket)
        XCTAssertFalse(second.ok)
        XCTAssertEqual(second.code, "stop_failed")
        XCTAssertEqual(second.error, "环境未能停止，请重启 cchouse")

        // Non-stop lifecycle requests (e.g. start) remain refused with `busy` while wedged.
        let blockedStart = try await Self.sendControl(.start(id), socket: socket)
        XCTAssertFalse(blockedStart.ok)
        XCTAssertEqual(blockedStart.code, "busy")
        XCTAssertEqual(blockedStart.error, "环境未能停止，请重启 cchouse")
    }

    // MARK: - M-05: Bounded ShareFenceCoordinator & AccountPlugins reconciliation

    /// M-05: When local `mount()` returns `nil` (e.g. non-APFS missing st_birthtimespec),
    /// `ShareFenceCoordinator.reconcile` must stop retrying until a fresh `remount()`, and wake `wait()`.
    func testShareFenceStopsRetryingOnDeterministicMountFailureAndRecoversOnRemount() async throws {
        var begins = 0
        var mounts = 0
        var shouldFailMount = true
        let fence = ShareFenceCoordinator(retryDelay: 5_000_000, send: { req, _ in
            switch req {
            case .shareFenceBegin(let boot, let tx, let gen):
                begins += 1
                return ["ok": .bool(true), "guestd_boot_id": .string(boot), "tx_id": .string(tx), "generation": .unsigned(gen)]
            case .shareFenceCommit(let boot, let tx, let gen, _):
                return ["ok": .bool(true), "guestd_boot_id": .string(boot), "tx_id": .string(tx), "generation": .unsigned(gen)]
            default:
                throw RuntimeError("unexpected")
            }
        }) { _ in
            mounts += 1
            return shouldFailMount ? nil : [.init(shareName: "repo", requireNewInode: false, expectedBirthSeconds: 10, expectedBirthNanoseconds: 1)]
        }
        defer { fence.stopped() }

        fence.connected(.init(["guestd_boot_id": .string("boot-1"), "capabilities": .array([.string("share_fence")])]))
        let woke = await fence.wait(timeout: 1) { fence.hasFailedCurrentRevision }
        XCTAssertTrue(woke, "wait() should wake immediately on permanent mount failure")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(mounts, 1, "deterministic mount() == nil must stop retrying until next remount()")
        XCTAssertEqual(begins, 1)
        XCTAssertTrue(fence.hasPermanentlyFailedCurrentRevision)
        XCTAssertEqual(fence.failedRevision, fence.revision)

        // retryIfTransientlyFailed() must NOT retry a permanent local mount failure.
        fence.retryIfTransientlyFailed()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(mounts, 1, "permanent mount failure must stay paused until remount()")

        // A fresh remount() advances revision, clears failure, and succeeds cleanly.
        shouldFailMount = false
        let target = fence.remount()
        let settled = await fence.wait(timeout: 1) { fence.settledRevision == target }
        XCTAssertTrue(settled)
        XCTAssertFalse(fence.hasFailedCurrentRevision)
        XCTAssertEqual(mounts, 2)
    }

    /// M-05: Transient vsock errors in `ShareFenceCoordinator.reconcile` back off exponentially, stop at the cap
    /// in the background, and self-heal when `retryIfTransientlyFailed()` is triggered after guest recovery.
    func testShareFenceTransientErrorsBackOffAndStopAtCap() async throws {
        var attempts = 0
        var shouldFail = true
        let fence = ShareFenceCoordinator(retryDelay: 5_000_000, maxRetryDelay: 20_000_000, maxTransientRetries: 4, send: { req, _ in
            attempts += 1
            if shouldFail {
                throw RuntimeError("transient vsock error")
            }
            switch req {
            case .shareFenceBegin(let boot, let tx, let gen):
                return ["ok": .bool(true), "guestd_boot_id": .string(boot), "tx_id": .string(tx), "generation": .unsigned(gen)]
            case .shareFenceCommit(let boot, let tx, let gen, _):
                return ["ok": .bool(true), "guestd_boot_id": .string(boot), "tx_id": .string(tx), "generation": .unsigned(gen)]
            default:
                throw RuntimeError("unexpected")
            }
        }) { _ in [] }
        defer { fence.stopped() }

        fence.connected(.init(["guestd_boot_id": .string("boot-2"), "capabilities": .array([.string("share_fence")])]))
        let failed = await fence.wait(timeout: 2) { fence.hasFailedCurrentRevision }
        XCTAssertTrue(failed)
        XCTAssertTrue(fence.hasTransientlyFailedCurrentRevision)
        XCTAssertFalse(fence.hasPermanentlyFailedCurrentRevision)
        let afterCap = attempts
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(attempts, 4, "transient retries must stop at maxTransientRetries")
        XCTAssertEqual(attempts, afterCap)

        // Once the guest recovers, a caller-triggered retry self-heals without requiring a VM restart.
        shouldFail = false
        fence.retryIfTransientlyFailed()
        let settled = await fence.wait(timeout: 2) { fence.settledRevision == fence.revision }
        XCTAssertTrue(settled, "transient failure cap must recover via retryIfTransientlyFailed()")
        XCTAssertFalse(fence.hasFailedCurrentRevision)
    }

    /// M-05: `AccountPlugins.reconcile` must back off exponentially on consecutive failures and stop at its cap.
    func testAccountPluginsReconcileBacksOffAndStopsAtFailureCap() async throws {
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let cfg = AccountConfig(id: id, displayName: "扩展退避", macAddress: "02:11:22:33:44:78",
                                cpus: 2, memoryMiB: 2048, network: .fixedNode,
                                proxy: .init(mode: "single", proto: "socks5", endpointLabel: "node",
                                             keychainRef: AccountConfig.keychainRef(for: id)),
                                machineIdB64: "AAAA")
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        let saved = try store.save(cfg)

        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        var one: Int32 = 1
        _ = setsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fds[0], F_SETNOSIGPIPE, 1)
        let prevSigPipe = signal(SIGPIPE, SIG_IGN)
        defer { _ = signal(SIGPIPE, prevSigPipe) }
        let guest = GuestChannel(writer: SerialFDWriter(fd: fds[0], generation: 1))
        // Close peer after writer setup so writes fail deterministically with EPIPE without SIGPIPE.
        close(fds[1])
        defer { guest.close(); close(fds[0]) }
        let gate = NetGate()
        gate.open()
        let pluginRT = AccountRuntime(config: saved, store: store, netGate: gate, guest: guest)
        let shareRoot = try PluginArtifactStore.prepareShare(in: paths)
        let vm = pluginRT.beginStartAttempt(mode: .fixedNode, bootLabel: nil, pluginShare: shareRoot, completion: nil)
        pluginRT.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        defer { pluginRT.teardown(error: nil) }

        let plugins = AccountPlugins(runtime: pluginRT, gate: gate, probeWindow: .milliseconds(20),
                                     baseRetryDelay: .milliseconds(10), maxRetryDelay: .milliseconds(40),
                                     maxConsecutiveFailures: 4)
        // Simulate a guest peer that needs a sync (sent > 0 via peer generation).
        let boot = String(repeating: "c", count: 32)
        plugins.receivePing([
            "guestd_boot_id": .string(boot),
            "capabilities": .array([.string("plugin_host")]),
            "plugin_sync_generation": .unsigned(1),
            "plugin_sweep_state": .string("clean"),
        ])

        let deadline = ContinuousClock.now + .seconds(3)
        while !plugins.reconcileExhausted && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(plugins.reconcileExhausted, "AccountPlugins.reconcile must stop after consecutive failure cap")
        XCTAssertEqual(plugins.recordedRetryDelaysForTesting, [.milliseconds(10), .milliseconds(20), .milliseconds(40)])

        // A same-boot ping must not defeat the failure cap.
        plugins.receivePing([
            "guestd_boot_id": .string(boot),
            "capabilities": .array([.string("plugin_host")]),
            "plugin_sync_generation": .unsigned(1),
            "plugin_sweep_state": .string("clean"),
        ])
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(plugins.reconcileExhausted)
        XCTAssertEqual(plugins.recordedRetryDelaysForTesting.count, 3)

        // A network recovery event resets the failure backoff and allows reconciliation to resume.
        plugins.networkChanged(generation: gate.current)
        XCTAssertFalse(plugins.reconcileExhausted)

        // A configuration change also resets the failure backoff.
        plugins.configurationChanged()
        XCTAssertFalse(plugins.reconcileExhausted)
    }

    // MARK: - M-08: Upgrade-aware handshake timeout

    /// M-08: `ControlServer.reserveSession` must pause its 70 s handshake countdown while `rt.isUpgrading`
    /// is true, while still timing out normal non-upgrading sessions cleanly.
    func testControlReserveSessionPausesHandshakeTimeoutDuringUpgrade() async throws {
        let paths = CCHPaths(root: root)
        try installBase(in: paths)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        _ = try store.create(id: id, displayName: "升级测试", network: .offline, node: nil, secret: nil, probe: nil)
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.runtime(id))

        let manifestURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../Resources/runtime-manifest.json")
            .standardizedFileURL
        let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: manifestURL))
        rt.upgradeManifest = { manifest }
        rt.prepareUpgradePackages = { _ in
            // Longer than `handshakeTimeoutForTesting` (0.12 s), proving timeout pauses during upgrade.
            try await Task.sleep(for: .milliseconds(350))
            throw ComponentDownloader.Failure.invalidCacheEntry
        }

        let testSock = root.appendingPathComponent("upgrade-ctl.sock")
        let server = ControlServer(path: testSock, model: model)
        server.handshakeTimeoutForTesting = 0.12
        server.upgradePollIntervalForTesting = 0.02
        server.upgradeHandshakeMaxWaitForTesting = 5.0
        try server.start()
        defer { server.stop() }

        // A Desktop launch requires the upgrade. Ordinary boots can defer a cache failure.
        rt.start(bootPurpose: .desktopApp) { _ in }
        XCTAssertTrue(rt.isUpgrading, "upgrade task should be active")

        let session = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestHome, exec: ["claude"])
        let resp = try await Self.sendControl(.attachV2(id, session), socket: testSock.path, timeout: 3)
        // Must receive the real upgrade failure at ~0.35 s, NOT the 0.12 s generic `busy` handshake timeout.
        XCTAssertEqual(resp.code, "start_failed", "upgrade-joining attach must not be killed by normal handshake timeout")
        XCTAssertEqual(resp.error, "此环境无法自动更新，已保留原状。请重新启动环境。")

        // Verify a normal non-upgrading pending handshake STILL times out at handshakeTimeoutForTesting.
        XCTAssertFalse(rt.isUpgrading)
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[1]) }
        _ = server.reserveSession(pair[0], rt, strict: true)

        let timeoutResp = try await Task.detached { () -> ControlResponse.Parsed in
            var buf = [UInt8](repeating: 0, count: 4096)
            var pfd = pollfd(fd: pair[1], events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 2000)
            guard ready > 0 else { throw RuntimeError("normal handshake did not time out") }
            let n = Darwin.read(pair[1], &buf, buf.count)
            guard n > 0, let parsed = ControlResponse.parse(Data(buf.prefix(n))) else {
                throw RuntimeError("invalid timeout response")
            }
            return parsed
        }.value
        XCTAssertEqual(timeoutResp.code, "busy")

        // Verify the CLI attachV2 timeout retains headroom above server upgrade + boot budgets.
        let cliMainURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../../cli/Sources/cch/main.swift")
            .standardizedFileURL
        let cliSource = try String(contentsOf: cliMainURL, encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"attachV2\(account, session\), timeout: session\.isVersionProbe \? 5 : (\d+)"#)
        let match = try XCTUnwrap(regex.firstMatch(in: cliSource, range: NSRange(cliSource.startIndex..., in: cliSource)))
        let timeoutRange = try XCTUnwrap(Range(match.range(at: 1), in: cliSource))
        let cliAttachTimeout = try XCTUnwrap(TimeInterval(cliSource[timeoutRange]))
        XCTAssertGreaterThanOrEqual(
            cliAttachTimeout,
            ControlServer.upgradeHandshakeMaxWait + ControlServer.defaultHandshakeTimeout + 10,
            "CLI attachV2 timeout must exceed server upgrade ceiling + normal handshake window + slack"
        )
    }

    /// HR-1: While a VM is running but still awaiting guest startup (`guestStartup == .waiting`),
    /// `isVersionProbe` must return `not_running` immediately (not `start_failed`/`guest_unavailable`),
    /// and `attachV2` must wait on `rt.start` rather than short-circuiting.
    func testControlServerHandlesAwaitingGuestStartupForVersionProbeAndAttach() async throws {
        let (model, rt, socket) = try makeModel(network: .offline)
        defer { rt.teardown(error: nil); model.shutdownControl() }

        let consoleLog = model.store.paths.logsDir(id).appendingPathComponent("console.log")
        try FileManager.default.createDirectory(at: consoleLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mount: mounting /dev/vda1 on /root failed: Structure needs cleaning\n(initramfs) ".utf8).write(to: consoleLog)

        let instance = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        var deadline: (@MainActor () -> Void)?
        rt.didStartMachine(for: instance, consoleSince: .distantPast, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertTrue(rt.awaitingGuestStartup)
        XCTAssertNil(rt.guestStartupError)
        XCTAssertFalse(ControlServer.isGuestReadyForDirectAttach(rt),
                       "withRunningVM must not short-circuit while guestStartup is waiting")

        // Version probe during guest startup must return `not_running` immediately so CLI falls back to cache.
        let versionSession = AttachV2(cols: 80, rows: 24, tty: false, stdin: .null, cwd: .guestHome, exec: ["claude", "--version"])
        let versionResp = try await Self.sendControl(.attachV2(id, versionSession), socket: socket)
        XCTAssertEqual(versionResp.code, "not_running")

        // Normal attach waits on rt.start's waiter instead of short-circuiting; when startup later times out,
        // it receives the real `start_failed` diagnostic.
        let attachSession = AttachV2(cols: 80, rows: 24, tty: true, stdin: nil, cwd: .guestHome, exec: ["claude"])
        let pendingAttach = Task {
            try await Self.sendControl(.attachV2(id, attachSession), socket: socket, timeout: 3)
        }
        try await Task.sleep(for: .milliseconds(80))
        try XCTUnwrap(deadline)()
        let attachResp = try await pendingAttach.value
        XCTAssertEqual(attachResp.code, "start_failed")
        XCTAssertEqual(attachResp.error, "环境磁盘文件系统损坏，无法正常启动。")
    }

    /// HR-2: When `samePath` is enabled and `sync_binds` transiently fails / times out (`!acknowledged`),
    /// `ShareFenceCoordinator` must NOT commit empty `samePathShares: []`; it must retry with bounded
    /// backoff and commit the real binds once acknowledged.
    func testShareFenceRetriesUnacknowledgedSyncBindsWhenSamePathEnabled() async throws {
        var syncAttempts = 0
        var shouldAckSync = false
        let spec = GuestProtocol.BindSpec(shareName: "repo", hostPath: "/Users/example/repo", readOnly: false)
        let fence = ShareFenceCoordinator(
            retryDelay: 5_000_000,
            maxRetryDelay: 20_000_000,
            maxTransientRetries: 4,
            send: { req, _ in
                switch req {
                case .shareFenceBegin(let boot, let tx, let gen):
                    return ["ok": .bool(true), "guestd_boot_id": .string(boot), "tx_id": .string(tx), "generation": .unsigned(gen)]
                case .shareFenceCommit(let boot, let tx, let gen, _):
                    return ["ok": .bool(true), "guestd_boot_id": .string(boot), "tx_id": .string(tx), "generation": .unsigned(gen)]
                case .syncBinds(let boot, let tx, let gen, _):
                    syncAttempts += 1
                    if !shouldAckSync {
                        if syncAttempts == 1 {
                            shouldAckSync = true
                        }
                        throw RuntimeError("transient sync_binds timeout")
                    }
                    return [
                        "ok": .bool(true),
                        "guestd_boot_id": .string(boot),
                        "tx_id": .string(tx),
                        "generation": .unsigned(gen),
                        "results": .array([.object([
                            "share_name": .string(spec.shareName),
                            "host_path": .string(spec.hostPath),
                            "ok": .bool(true),
                        ])])
                    ]
                default:
                    throw RuntimeError("unexpected")
                }
            },
            binds: { (enabled: true, specs: [spec]) },
            mount: { _ in [.init(shareName: "repo", requireNewInode: false, expectedBirthSeconds: 10, expectedBirthNanoseconds: 1)] }
        )
        defer { fence.stopped() }

        let body: GuestChannel.Body = [
            "guestd_boot_id": .string("boot-hr2"),
            "capabilities": .array([.string("share_fence"), .string("same_path")]),
        ]
        fence.connected(.init(body))
        let settled = await fence.wait(timeout: 2) { fence.committed != nil }
        XCTAssertTrue(settled)
        XCTAssertEqual(syncAttempts, 2, "unacknowledged sync_binds must retry instead of committing empty samePathShares")
        XCTAssertEqual(fence.committed?.samePathShares, ["repo"])
        XCTAssertTrue(fence.committed?.samePathErrors.isEmpty == true)
    }
}
