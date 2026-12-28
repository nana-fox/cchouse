import CCHCore
import CCHGateway
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

@MainActor
final class NetworkErrorSplitTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for r in roots { try? FileManager.default.removeItem(at: r) }
        roots.removeAll()
        super.tearDown()
    }

    private func makeRoot(_ prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        roots.append(dir)
        return dir
    }

    private func writeHelper(in root: URL, name: String = "nethelper", script: String) throws -> URL {
        let url = root.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6)).sh")
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeFixedRuntime(
        root: URL,
        id rawID: String = "f1-acc",
        baseline: AccountConfig.Probe? = nil,
        mode: NetworkMode = .fixedNode,
        saveSecret: Bool = true
    ) throws -> (AccountRuntime, AccountStore, UUID) {
        try DataLayout.prepare(root)
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = AccountID(rawID)!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        var config = AccountConfig(
            id: id, displayName: "F1 测试环境", macAddress: "02:11:22:33:44:55",
            cpus: 2, memoryMiB: 2048, network: mode, proxy: nil,
            createdAt: Date(), machineIdB64: "AAAA"
        )
        if mode == .fixedNode {
            let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
            config.proxy = AccountStore.proxyBlock(
                id: id, node: try NodeURI.parse(secret.exit).get(), secret: secret
            )
            config.lastProbe = baseline
            if saveSecret {
                try store.secrets.save(secret, for: id)
            }
        }
        try store.save(config)
        let gate = NetGate()
        let rt = AccountRuntime(config: config, store: store, netGate: gate)
        let instance = rt.beginStartAttempt(mode: mode, bootLabel: "正在启动…", completion: nil)
        return (rt, store, instance)
    }

    func testFailedCredentialReadCannotTurnExitConfirmationIntoOrdinaryRetry() throws {
        let (rt, _, instance) = try makeFixedRuntime(root: makeRoot("cch-exit"), saveSecret: false)
        defer { rt.teardown(error: nil) }
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.netGate.open()
        rt.requireExitConfirmation(expected: "192.0.2.1", observed: "192.0.2.2")
        rt.reconnectNow()
        XCTAssertEqual(rt.pendingExitConfirmation?.observedIP, "192.0.2.2")
        XCTAssertEqual(rt.networkNotice(), .changed("192.0.2.1", "192.0.2.2"))
        XCTAssertEqual(rt.networkNotice().retryTitle, "确认并重连")
        XCTAssertTrue(rt.holdForUser)
        XCTAssertFalse(rt.netConnected)
    }

    // MARK: 1. Shared folder rejection across starting / running (with & without overlay) / connected / dismiss

    func testSharedFolderRejectionAcrossBootInitialConnectAndOnline() throws {
        let root = makeRoot("cch-529-boot")
        let (rt, _, instance) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }
        let gw = try rt.makeGateway(for: instance)
        rt.attachGatewayForTesting(gw)

        let folder = AccountConfig.SharedFolder(
            id: "f1", hostPath: "/tmp/example-dir", guestMount: "/home/claude/share/m2", readOnly: false
        )
        let folderReason = "文件夹「m2」已被替换，已跳过共享，请重新授权。"
        rt.noteFolderRejections([(folder: folder, reason: folderReason)])

        // 1. VM is still .starting (bootText != nil): general lastError is preserved & folder issue is recorded,
        //    but workspace banner defers general error so boot never flashes red.
        XCTAssertEqual(rt.vmState, .starting)
        XCTAssertEqual(rt.lastError, folderReason)
        XCTAssertNil(rt.networkError)
        XCTAssertEqual(rt.folderIssues[folder.id], folderReason)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .none)
        XCTAssertFalse(rt.showsDisconnect)
        XCTAssertNil(WorkspaceBanner.pick(for: rt))

        // 2. VM enters .running while bootText != nil and initial connect is active:
        //    fixedNetworkDisplayState stays neutral .connecting (NOT .disconnected), and general banner stays deferred.
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.initialConnectAttempt = .init(
            vmID: instance, requestToken: UUID(), generation: rt.netGeneration,
            deadline: ContinuousClock.now + .seconds(60)
        )
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertNotNil(rt.bootText)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)
        XCTAssertTrue(rt.showsConnecting)
        XCTAssertFalse(rt.showsConnectingBanner)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt, servicePage: true), .connecting)
        XCTAssertFalse(rt.showsDisconnect)
        XCTAssertEqual(rt.accountStatus.dot, .neutral)
        XCTAssertEqual(rt.accountStatus.short, "正在启动…")
        XCTAssertNil(WorkspaceBanner.pick(for: rt), "general lastError must stay deferred while bootText suppresses ConnectingBanner")

        // 2b. Guest answers while desktop overlay (`bootText != nil`) is still active:
        //     status transitions to "正在连接…" (never "已暂停联网"), general banner stays deferred.
        rt.confirmGuestStartup(for: instance, desktopReady: false)
        XCTAssertNotNil(rt.bootText)
        XCTAssertEqual(rt.accountStatus.dot, .neutral)
        XCTAssertEqual(rt.accountStatus.short, "正在连接…")
        XCTAssertNil(WorkspaceBanner.pick(for: rt))

        // 3. Boot overlay disappears while still connecting -> neutral ConnectingBanner shows.
        rt.bootText = nil
        XCTAssertTrue(rt.showsConnectingBanner)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .connecting)

        // 4. Gateway reports .connected -> networkError stays nil, lastError is NOT cleared,
        //    and non-network shared-folder error banner surfaces cleanly (without disconnect prefix).
        let gen = rt.netGeneration
        rt.gatewayDidArm(10, generation: gen, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 10, instance: instance)
        XCTAssertTrue(rt.netConnected)
        XCTAssertNil(rt.networkError)
        XCTAssertEqual(rt.lastError, folderReason)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .none)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .error(folderReason))

        // 5. User dismisses general error ("好") -> clears lastError without affecting network state.
        rt.lastError = nil
        XCTAssertTrue(rt.netConnected)
        XCTAssertNil(rt.networkError)
        XCTAssertNil(WorkspaceBanner.pick(for: rt))
    }

    // MARK: 2. Real network failure beats shared-folder error (even with bootText) & recovery preserves general error

    func testRealNetworkFailurePriorityAndRecoveryPreservesGeneralError() throws {
        let root = makeRoot("cch-529-net-prio")
        let (rt, _, instance) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }
        let gw = try rt.makeGateway(for: instance)
        rt.attachGatewayForTesting(gw)

        let folderReason = "文件夹「m2」已被替换，已跳过共享，请重新授权。"
        rt.lastError = folderReason

        // Pre-flight failure happens during .starting -> deferred during .starting,
        // then surfaces IMMEDIATELY upon entering .running even while bootText != nil and guestStartup == .waiting.
        rt.networkError = "代理连接失败"
        XCTAssertEqual(rt.vmState, .starting)
        XCTAssertFalse(rt.showsDisconnect)
        XCTAssertNil(WorkspaceBanner.pick(for: rt))

        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertNotNil(rt.bootText)
        XCTAssertEqual(rt.guestStartup, .waiting)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        XCTAssertTrue(rt.showsDisconnect)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .disconnect)
        XCTAssertFalse(rt.networkNotice().lineTitle.contains("代理连接失败"))
        XCTAssertEqual(rt.networkError, "代理连接失败")

        // Guest startup timeout still takes top priority over disconnect.
        rt.guestStartup = .timedOut(.ordinary)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .startupError(AccountRuntime.GuestStartupTimeout.ordinary.description))
        rt.guestStartup = .ready
        rt.bootText = nil

        // Retry succeeds -> clears networkError, preserves folderReason, surfaces .error(folderReason).
        let gen = rt.netGeneration
        rt.gatewayDidArm(11, generation: gen, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 11, instance: instance)
        XCTAssertTrue(rt.netConnected)
        XCTAssertNil(rt.networkError)
        XCTAssertEqual(rt.lastError, folderReason)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .error(folderReason))
    }

    // MARK: 3. Non-fixed-node modes and pre-start missing credentials keep showing general lastError

    func testNonFixedModesAndPreStartMissingCredentialsShowGeneralError() throws {
        // Offline mode in .starting still shows general lastError.
        let offlineRoot = makeRoot("cch-529-offline")
        let (offlineRT, _, _) = try makeFixedRuntime(root: offlineRoot, id: "off1", mode: .offline, saveSecret: false)
        defer { offlineRT.teardown(error: nil) }
        offlineRT.lastError = "文件夹「m2」已被替换"
        XCTAssertEqual(offlineRT.vmState, .starting)
        XCTAssertEqual(WorkspaceBanner.pick(for: offlineRT), .error("文件夹「m2」已被替换"))

        // Host-direct mode in .starting still shows general lastError.
        let directRoot = makeRoot("cch-529-direct")
        let (directRT, _, _) = try makeFixedRuntime(root: directRoot, id: "dir1", mode: .hostDirect, saveSecret: false)
        defer { directRT.teardown(error: nil) }
        directRT.lastError = "文件夹「m3」已被替换"
        XCTAssertEqual(directRT.vmState, .starting)
        XCTAssertEqual(WorkspaceBanner.pick(for: directRT), .error("文件夹「m3」已被替换"))

        // Stopped fixed-node missing credentials fails start -> stays stopped with general lastError visible.
        let credRoot = makeRoot("cch-529-nocred")
        try DataLayout.prepare(credRoot)
        let paths = CCHPaths(root: credRoot)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let id = AccountID("nocred")!
        try FileManager.default.createDirectory(at: paths.accountDir(id), withIntermediateDirectories: true)
        var config = AccountConfig(
            id: id, displayName: "缺凭据环境", macAddress: "02:11:22:33:44:66",
            cpus: 2, memoryMiB: 2048, network: .fixedNode, proxy: nil,
            createdAt: Date(), machineIdB64: "AAAA"
        )
        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")
        config.proxy = AccountStore.proxyBlock(id: id, node: try NodeURI.parse(secret.exit).get(), secret: secret)
        try store.save(config)
        let credRT = AccountRuntime(config: config, store: store)
        defer { credRT.teardown(error: nil) }

        var startFailed = false
        credRT.start { result in
            if case .failure = result { startFailed = true }
        }
        XCTAssertTrue(startFailed)
        XCTAssertEqual(credRT.vmState, .stopped)
        XCTAssertNil(credRT.networkError)
        XCTAssertTrue(credRT.lastError?.contains("没有找到该环境的代理信息") == true, String(describing: credRT.lastError))
        XCTAssertEqual(WorkspaceBanner.pick(for: credRT), credRT.lastError.map(WorkspaceBanner.error))
    }

    // MARK: 4. Sleep gating & hot-bind only touch networkError, never general lastError

    func testSleepGatingAndHotBindPreserveGeneralLastError() throws {
        let root = makeRoot("cch-529-sleep-hotbind")
        let (rt, _, instance) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }
        let gw = try rt.makeGateway(for: instance)
        rt.attachGatewayForTesting(gw)

        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.bootText = nil
        let gen = rt.netGeneration
        rt.gatewayDidArm(12, generation: gen, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 12, instance: instance)

        let folderReason = "文件夹「m2」已被替换，已跳过共享，请重新授权。"
        rt.lastError = folderReason
        rt.networkError = "上次连接曾超时"

        // Sleep gating clears stale networkError for neutral wake verification, but preserves lastError.
        rt.hostNetworkInvalidated(.init(satisfied: true, interfaces: ["en0"]), reason: .sleep)
        XCTAssertNil(rt.networkError)
        XCTAssertEqual(rt.lastError, folderReason)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .wakeVerifying)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .wakeVerifying)

        // Online hot-bind clears networkError & enters connecting, but preserves lastError.
        rt.networkError = "旧节点超时"
        rt.startUpstreamForTesting = { _, _ in throw CancellationError() }
        let onlineSecret = ProxySecret(exit: "socks5://198.51.100.20:1080")
        try rt.applyNewNode(secret: onlineSecret, node: try NodeURI.parse(onlineSecret.exit).get(), probe: nil)
        XCTAssertNil(rt.networkError)
        XCTAssertEqual(rt.lastError, folderReason)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .connecting)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .connecting)

        // Offline hot-bind writes deferred message to networkError, but preserves lastError.
        rt.hostNetworkInvalidated(.init(satisfied: false, interfaces: []))
        let offlineSecret = ProxySecret(exit: "socks5://198.51.100.21:1080")
        try rt.applyNewNode(secret: offlineSecret, node: try NodeURI.parse(offlineSecret.exit).get(), probe: nil)
        XCTAssertTrue(rt.networkError?.contains("等待这台 Mac 重新联网") == true)
        XCTAssertEqual(rt.lastError, folderReason)
        XCTAssertEqual(rt.fixedNetworkDisplayState, .disconnected)
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .disconnect)

        // Flush terminal failure must NOT have its networkError cleared by applyNewNode.
        rt.recordGatewayFlushFailure(for: instance)
        XCTAssertEqual(rt.networkError, AccountRuntime.gatewayFlushFailure)
        let afterFlushSecret = ProxySecret(exit: "socks5://198.51.100.22:1080")
        try rt.applyNewNode(secret: afterFlushSecret, node: try NodeURI.parse(afterFlushSecret.exit).get(), probe: nil)
        XCTAssertEqual(rt.networkError, AccountRuntime.gatewayFlushFailure)
        XCTAssertEqual(rt.lastError, folderReason)
    }

    func testNodeBindingPersistenceFailureDoesNotClearNetworkError() throws {
        let root = makeRoot("cch-529-persist-fail")
        let (rt, store, instance) = try makeFixedRuntime(root: root, id: "pfail")
        defer { rt.teardown(error: nil) }
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.bootText = nil

        let priorNetError = "旧节点连接超时"
        let folderReason = "文件夹「m2」已被替换"
        rt.networkError = priorNetError
        rt.lastError = folderReason

        // Fail the prepared journal write after staging the replacement, before commit,
        // exercising the real persistence failure & rollback path in persistNodeBinding.
        let originalSecret = try XCTUnwrap(try store.secrets.load(rt.id))
        let originalConfig = try store.load(rt.id)
        let journal = store.paths.accountsDir.appendingPathComponent(".txn/\(rt.id.rawValue)/op.json").path
        var rolledBack = false
        store.diskCheckpoint = { point in
            if point == "node.secret" { XCTAssertEqual(chflags(journal, UInt32(UF_IMMUTABLE)), 0) }
            if point == "node.rollbackSecret" {
                XCTAssertEqual(chflags(journal, 0), 0)
                rolledBack = true
            }
        }
        defer { chflags(journal, 0) }
        let nextSecret = ProxySecret(exit: "socks5://198.51.100.30:1080")
        XCTAssertThrowsError(try rt.applyNewNode(secret: nextSecret, node: try NodeURI.parse(nextSecret.exit).get(), probe: nil))
        XCTAssertTrue(rolledBack, "must exercise real persistence failure and rollback in persistNodeBinding")
        XCTAssertFalse(store.bindingPending(rt.id))
        XCTAssertEqual(try store.load(rt.id), originalConfig)
        XCTAssertEqual(try store.secrets.load(rt.id), originalSecret)
        XCTAssertFalse(rt.hostRevocation.netGate.acceptsTraffic)
        XCTAssertTrue(rt.showsDisconnect)
        XCTAssertEqual(rt.networkError, priorNetError, "failed node persistence must not clear existing networkError")
        XCTAssertEqual(rt.lastError, folderReason)
    }

    // MARK: 5. Teardown clears stale networkError before callbacks while writing error arg to lastError

    func testTeardownClearsStaleNetworkErrorBeforeCallbacks() throws {
        let root = makeRoot("cch-529-teardown")
        let (rt, _, instance) = try makeFixedRuntime(root: root)
        defer { rt.teardown(error: nil) }
        let gw = try rt.makeGateway(for: instance)
        rt.attachGatewayForTesting(gw)

        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
        rt.bootText = nil
        rt.networkError = AccountRuntime.gatewayProbeFailure
        rt.lastError = nil

        var observedNetworkErrorInCallback: String? = "sentinel"
        rt.stopWaiters.append {
            observedNetworkErrorInCallback = rt.networkError
        }
        rt.teardown(error: nil)

        XCTAssertNil(observedNetworkErrorInCallback, "teardown must clear networkError before firing callbacks")
        XCTAssertNil(rt.networkError)
        XCTAssertNil(rt.lastError)
        XCTAssertNil(WorkspaceBanner.pick(for: rt))

        // Teardown with a startup/crash error clears stale networkError and writes the error into lastError.
        let second = rt.beginStartAttempt(mode: .fixedNode, bootLabel: "正在启动…", completion: nil)
        rt.didStartMachine(for: second, scheduleDeadline: { _ in }, connectGuest: {})
        rt.networkError = AccountRuntime.gatewayProbeFailure
        rt.teardown(error: "环境异常停止：模拟崩溃")
        XCTAssertNil(rt.networkError)
        XCTAssertEqual(rt.lastError, "环境异常停止：模拟崩溃")
        XCTAssertEqual(WorkspaceBanner.pick(for: rt), .error("环境异常停止：模拟崩溃"))
    }

    // MARK: 6. All three recheck failure callbacks return networkError and leave lastError untouched

    func testRecheckCallbacksReturnNetworkErrorAndPreserveGeneralLastError() throws {
        let baseline = AccountConfig.Probe(
            ip: "203.0.113.10", location: "Tokyo, JP", isp: "BaseISP",
            latencyMs: 30, checkedAt: Date()
        )
        let folderReason = "文件夹「docs」已被替换，请重新授权。"

        // Case A: .confirmExitChange
        do {
            let root = makeRoot("cch-529-recheck-drift")
            let (rt, _, instance) = try makeFixedRuntime(root: root, id: "rc-drift", baseline: baseline)
            defer { rt.teardown(error: nil) }
            rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
            rt.setUpstreamForTesting(UpstreamEndpoint(ipv4: "127.0.0.1", port: 1080))
            rt.lastError = folderReason
            rt.probeHelperOverrideForTesting = try writeHelper(in: root, script: """
            #!/bin/sh
            echo '{"ok":true,"ip":"198.51.100.77","location":"Osaka, JP","isp":"NewISP","latency_ms":25}'
            """)

            let done = expectation(description: "recheck drift")
            var returned: String?
            rt.recheck(trigger: .manual) { msg in
                returned = msg
                done.fulfill()
            }
            wait(for: [done], timeout: 3)
            XCTAssertEqual(returned, rt.networkError)
            XCTAssertTrue(returned?.contains("198.51.100.77") == true, String(describing: returned))
            XCTAssertEqual(rt.lastError, folderReason)
            XCTAssertTrue(rt.holdForUser)
            XCTAssertEqual(rt.networkNotice(), .changed(baseline.ip, "198.51.100.77"))
        }

        // Case B: .holdForUser (fake-ip DNS hijack)
        do {
            let root = makeRoot("cch-529-recheck-hold")
            let (rt, _, instance) = try makeFixedRuntime(root: root, id: "rc-hold", baseline: baseline)
            defer { rt.teardown(error: nil) }
            rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
            rt.setUpstreamForTesting(UpstreamEndpoint(ipv4: "127.0.0.1", port: 1080))
            rt.lastError = folderReason
            rt.probeHelperOverrideForTesting = try writeHelper(in: root, script: """
            #!/bin/sh
            echo '{"code":"dns_hijack_fake_ip","message":"检测到 fake-ip"}' >&2
            exit 1
            """)

            let done = expectation(description: "recheck hold")
            var returned: String?
            rt.recheck(trigger: .manual) { msg in
                returned = msg
                done.fulfill()
            }
            wait(for: [done], timeout: 3)
            XCTAssertEqual(returned, rt.networkError)
            XCTAssertTrue(returned?.hasPrefix("检测失败：") == true, String(describing: returned))
            XCTAssertEqual(rt.lastError, folderReason)
            XCTAssertTrue(rt.holdForUser)
            XCTAssertEqual(rt.networkNotice(), .dns)
        }

        // Case C: .reconnect (transient manual recheck failure)
        do {
            let root = makeRoot("cch-529-recheck-reconnect")
            let (rt, _, instance) = try makeFixedRuntime(root: root, id: "rc-reconn", baseline: baseline)
            defer { rt.teardown(error: nil) }
            rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})
            rt.setUpstreamForTesting(UpstreamEndpoint(ipv4: "127.0.0.1", port: 1080))
            rt.reconnectBackoffDelayForTesting = 10
            rt.lastError = folderReason
            rt.probeHelperOverrideForTesting = try writeHelper(in: root, script: """
            #!/bin/sh
            echo '{"code":"upstream_connect_failed","message":"上游暂不可达"}' >&2
            exit 1
            """)

            let done = expectation(description: "recheck reconnect")
            var returned: String?
            rt.recheck(trigger: .manual) { msg in
                returned = msg
                done.fulfill()
            }
            wait(for: [done], timeout: 3)
            XCTAssertEqual(returned, rt.networkError)
            XCTAssertTrue(returned?.hasPrefix("检测失败：") == true, String(describing: returned))
            XCTAssertEqual(rt.lastError, folderReason)
            XCTAssertTrue(rt.reconnecting)
            let deadline = try XCTUnwrap(rt.noticeState.deadline)
            XCTAssertEqual(rt.networkNotice(at: deadline - .seconds(1)), .reconnecting)
            XCTAssertEqual(rt.networkNotice(at: deadline), .failed)
        }
    }

    // MARK: 7. Diagnostics export dual error codes, transitions, and redaction

    func testDiagnosticsDualErrorCodesTransitionsAndRedaction() throws {
        let root = makeRoot("cch-529-diag")
        let (rt, store, instance) = try makeFixedRuntime(root: root, id: "diag1")
        defer { rt.teardown(error: nil) }
        rt.didStartMachine(for: instance, scheduleDeadline: { _ in }, connectGuest: {})

        func exportAccountJSON() throws -> (dict: [String: Any], raw: String) {
            let outDir = root.appendingPathComponent("out-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            var exporter = DiagnosticsExporter(
                paths: store.paths,
                accounts: [AppModel.diagnosticsAccountState(for: rt)],
                secretStore: .file, appVersion: "0.1.41", appBuild: "42"
            )
            exporter.routingTable = { "" }
            try exporter.collect(into: outDir)
            let data = try Data(contentsOf: outDir.appendingPathComponent("accounts.json"))
            let raw = String(decoding: data, as: UTF8.self)
            let list = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            return (try XCTUnwrap(list.first), raw)
        }

        // 1. Both networkError and lastError present (with sensitive text, paths, IPs, and URIs):
        //    last_error_code prefers networkError; independent codes report both; zero raw leaks.
        rt.networkError = "出口 IP 已变化（203.0.113.10 → 198.51.100.99）vless://secret-uuid@node.example.com:443 pw=TopSecret99"
        rt.lastError = "文件夹「/Users/example/ConfidentialProject」已被替换，请重新授权。"

        let both = try exportAccountJSON()
        XCTAssertEqual(both.dict["last_error_code"] as? String, "exit_ip_changed")
        XCTAssertEqual(both.dict["network_error_code"] as? String, "exit_ip_changed")
        XCTAssertEqual(both.dict["general_error_code"] as? String, "folder_rejected")
        for forbidden in ["203.0.113.10", "198.51.100.99", "vless://", "secret-uuid", "node.example.com",
                          "TopSecret99", "/Users/example", "ConfidentialProject", "已被替换"] {
            XCTAssertFalse(both.raw.contains(forbidden), "diagnostics leaked \(forbidden): \(both.raw)")
        }

        // 2. Network recovers (.connected) -> network_error_code clears; last_error_code falls back to general_error_code.
        let gen = rt.netGeneration
        rt.gatewayDidArm(15, generation: gen, instance: instance)
        rt.gatewayStateChanged(.connected, epoch: 15, instance: instance)
        let recovered = try exportAccountJSON()
        XCTAssertTrue(recovered.dict["network_error_code"] is NSNull)
        XCTAssertEqual(recovered.dict["general_error_code"] as? String, "folder_rejected")
        XCTAssertEqual(recovered.dict["last_error_code"] as? String, "folder_rejected")

        // 3. User clicks "好" (clears lastError) -> all three codes become null.
        rt.lastError = nil
        let dismissed = try exportAccountJSON()
        XCTAssertTrue(dismissed.dict["network_error_code"] is NSNull)
        XCTAssertTrue(dismissed.dict["general_error_code"] is NSNull)
        XCTAssertTrue(dismissed.dict["last_error_code"] is NSNull)

        // 4. Stale network error cleared on teardown -> all codes null after shutdown.
        rt.networkError = AccountRuntime.gatewayProbeFailure
        let beforeStop = try exportAccountJSON()
        XCTAssertEqual(beforeStop.dict["network_error_code"] as? String, "timeout")
        XCTAssertEqual(beforeStop.dict["last_error_code"] as? String, "timeout")

        rt.teardown(error: nil)
        let afterStop = try exportAccountJSON()
        XCTAssertTrue(afterStop.dict["network_error_code"] is NSNull)
        XCTAssertTrue(afterStop.dict["general_error_code"] is NSNull)
        XCTAssertTrue(afterStop.dict["last_error_code"] is NSNull)
    }
}
