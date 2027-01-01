import CCHCore
import Darwin
import SwiftUI
import XCTest
@testable import CCHouseKit

private struct SetupRow {
    let id: String
    let snapshot: SetupSnapshot
    var spec: SetupScreenSpec { .derive(snapshot) }
}

private struct NodeRow {
    let flavor: String
    let netMode: NetworkMode
    let accountMode: NetworkMode?
    let phase: String
    let willRestart: Bool
    let hasExitText: Bool
    let duplicateIP: Bool
    let latencyMs: Int?
    let exitRiskCase: String?
    let exitIPVerificationCase: String?
    let spec: NodeSheetSpec
}

private enum UXMatrix {
    static var setup: [SetupRow] {
        Surface.allCases.flatMap { surface in
            // Visit every combination, including overlapping work and transient model updates.
            (0..<128).map { flags in
                func has(_ bit: Int) -> Bool { flags & (1 << bit) != 0 }
                return SetupRow(id: "\(surface.rawValue)-\(flags)", snapshot: .init(
                    surface: surface, needsSetup: has(0), updating: has(1), working: has(2),
                    failed: has(3), paused: has(4), hasPartial: has(5),
                    downloading: has(6)
                ))
            }
        }
    }

    static var node: [NodeRow] {
        let flows: [(String, NodeWizard.Flavor, NetworkMode, NodeReplacePath)] = [
            ("new", .new, .fixedNode, .replaceExit),
            ("new", .new, .hostDirect, .replaceExit),
            ("new", .new, .offline, .replaceExit),
            ("replace", .replace, .fixedNode, .replaceExit),
            ("replace-swap-relay", .replace, .fixedNode, .swapRelay),
            ("upgrade", .upgrade, .hostDirect, .replaceExit),
            ("configure", .configure, .offline, .replaceExit),
            ("pending-fixed-node", .configure, .fixedNode, .replaceExit),
        ]
        let entry: [(String, NodeWizard.Phase)] = [("edit", .edit)]
        let check: [(String, NodeWizard.Phase)] = [
            ("checking", .checking), ("failed", .failed("检查失败")), ("passed", .passed),
        ]
        let create: [(String, NodeWizard.Phase)] = [
            ("building", .building(0.5, "正在创建")), ("ready", .ready(AccountID("example")!)),
        ]
        return flows.flatMap { name, flavor, mode, replacePath in
            let wizardMode = flavor == .new ? mode : .fixedNode
            let checksNode = flavor != .new || mode == .fixedNode
            let isSwapRelay = flavor == .replace && replacePath == .swapRelay
            let phases = entry + (checksNode ? check : [("failed", .failed("创建失败"))]) + (flavor == .new ? create : [])
            return phases.flatMap { phaseName, phase in
                let restartStates = flavor == .upgrade && phase == .passed ? [false, true] : [false]
                // Keep (hasExitText: false, duplicateIP: false) first so preview matching hits the empty-input state.
                let combos: [(hasExitText: Bool, duplicateIP: Bool)]
                if isSwapRelay {
                    combos = [(false, false)]
                } else if checksNode && phase == .edit {
                    combos = [(false, false), (true, false), (true, true)]
                } else if checksNode && phase == .passed {
                    combos = [(false, false), (false, true)]
                } else {
                    combos = [(false, false)]
                }
                let utc = TimeZone(secondsFromGMT: 0)!
                let sampleFlaggedDate = ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")!
                let datacenterOnly = [ExitRiskAdvisor.datacenterISPAdvisory(isp: "DigitalOcean, LLC")!]
                let flaggedAndRegion = ExitRiskAdvisor.evaluate(
                    probe: .init(ip: "198.51.100.7", location: "Hong Kong", isp: "DigitalOcean, LLC",
                                 latencyMs: 120, countryCode: "HK"),
                    flaggedRecord: FlaggedExitRecord(ip: "198.51.100.7", reason: .banned, flaggedAt: sampleFlaggedDate),
                    timeZone: utc
                )
                return restartStates.flatMap { willRestart in
                    combos.flatMap { hasExitText, duplicateIP in
                        let samples: [(latencyMs: Int?, riskCase: String?, risks: [ExitRiskAdvisory], verificationCase: String?, prevIP: String?, probedIP: String?)]
                        if flavor == .new && phase == .passed && !duplicateIP {
                            samples = [
                                (2499, nil, [], nil, nil, nil),
                                (2500, nil, [], nil, nil, nil),
                                (nil, "datacenter-isp", datacenterOnly, nil, nil, nil),
                                (nil, "flagged-and-region", flaggedAndRegion, nil, nil, nil),
                            ]
                        } else if isSwapRelay && phase == .passed {
                            samples = [
                                (nil, nil, [], "unchanged", "203.0.113.42", "203.0.113.42"),
                                (nil, nil, [], "drifted", "203.0.113.42", "198.51.100.250"),
                                (nil, nil, [], "unverified", nil, "203.0.113.42"),
                            ]
                        } else {
                            samples = [(nil, nil, [], nil, nil, nil)]
                        }
                        return samples.map { latencyMs, riskCase, risks, verificationCase, prevIP, probedIP in
                            NodeRow(flavor: name, netMode: wizardMode, accountMode: flavor == .new ? nil : mode,
                                    phase: phaseName, willRestart: willRestart, hasExitText: hasExitText,
                                    duplicateIP: duplicateIP, latencyMs: latencyMs, exitRiskCase: riskCase,
                                    exitIPVerificationCase: verificationCase,
                                    spec: .derive(.init(flavor: flavor, netMode: wizardMode, phase: phase,
                                                        willRestart: willRestart, duplicateName: duplicateIP ? "已有环境" : nil,
                                                        hasExitText: hasExitText, latencyMs: latencyMs,
                                                        exitRisks: risks,
                                                        replacePath: replacePath,
                                                        canSwapRelay: flavor == .replace,
                                                        previousExitIP: prevIP,
                                                        probedExitIP: probedIP)))
                        }
                    }
                }
            }
        }
    }
}

final class UXMatrixTests: XCTestCase {
    func testSetupMatrix() throws {
        let rows = UXMatrix.setup
        var markdown = """
        # 系统组件准备矩阵

        由 UXMatrixTests 生成。以 1 表示开启，0 表示关闭。

        | 状态 | 需要准备 | 有新版 | 工作中 | 失败 | 暂停 | 有断点 | 下载阶段 | 标题 | 主按钮 | 停止按钮 | 失败补充 | 自动开始 | 可新建环境 |
        | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |

        """
        for row in rows {
            let s = row.snapshot
            let spec = row.spec
            let input = [s.needsSetup, s.updating, s.working, s.failed, s.paused, s.hasPartial, s.downloading].map(bit)
            let output = [spec.title, spec.primaryTitle, spec.stopTitle, spec.failureNote ?? "—", bit(spec.autoStart), bit(spec.newAccountEnabled)]
            markdown += "| " + ([row.id] + input + output).joined(separator: " | ") + " |\n"
        }
        try assertGolden("setup.md", markdown)
    }

    func testNodeSheetMatrix() throws {
        let rows = UXMatrix.node
        let options = NodeSheetSpec.modeOptions.map(\.title).joined(separator: " → ")
        var markdown = """
        # 代理与环境向导矩阵

        由 UXMatrixTests 生成。默认网络模式为 `\(NodeSheetSpec.defaultNetMode.rawValue)`。选项顺序为 \(options)。

        | 用途 | 向导网络模式 | 已有环境网络 | 阶段 | 会重启 | 已填代理 | 标题 | 显示模式选择 | 显示更换方式选择 | 模式说明 | 提示 | 同 IP 提示 | 延迟（ms） | 高延迟提示 | 出口风险提示 | 出口 IP 核对 | 获取代理 | 检测 | 确认 | 次按钮 | 完成页主按钮 | 完成页次按钮 |
        | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |

        """
        for row in rows {
            let spec = row.spec
            let inputs: [String] = [row.flavor, row.netMode.rawValue, row.accountMode?.rawValue ?? "—",
                                    row.phase, bit(row.willRestart), bit(row.hasExitText)]
            let latency = row.latencyMs.map { String($0) } ?? "—"
            let exitRisks = spec.exitRisks?.map { "〔\($0.severity.rawValue)〕\($0.message)" }.joined(separator: "；") ?? "—"
            let exitVerification = spec.exitIPVerification?.message ?? "—"
            let labels: [String] = [spec.title, bit(spec.showModePicker), bit(spec.showReplacePathPicker == true), spec.modeDescription ?? "—",
                                    spec.warning ?? "—", spec.duplicateNote ?? "—", latency, spec.latencyNote ?? "—", exitRisks, exitVerification]
            let actions: [String] = [spec.getNodeLinkTitle ?? "—", spec.checkTitle ?? "—",
                                     spec.applyTitle ?? "—", spec.secondaryTitle ?? "—",
                                     spec.readyPrimaryTitle ?? "—", spec.readySecondaryTitle ?? "—"]
            markdown += "| " + (inputs + labels + actions).joined(separator: " | ") + " |\n"
        }
        try assertGolden("node-sheet.md", markdown)
    }

    @MainActor func testAccountOperationMatrix() throws {
        struct Row {
            let operation: String
            let status: String
            let canBeginAnotherOperation: Bool
            let canEnterGuest: Bool
        }
        let root = URL(fileURLWithPath: "/tmp/cch-ops-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        try store.prepareDirectories()
        let id = AccountID("ops")!
        let config = AccountConfig(id: id, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                                   cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        try store.save(config)
        let runtime = AccountRuntime(config: config, store: store)
        var overview: [(String, OverviewSpec)] = []
        func row(_ name: String) -> Row {
            let spec = runtime.overview
            overview.append((name, spec))
            for control in OverviewSpec.Control.allCases {
                // A refusing account leaves no 概览 write control enabled; read-only ones stay usable.
                let refusal = control.writes ? runtime.lifecycleRefusal : nil
                XCTAssertEqual(spec.isEnabled(control), refusal == nil, "\(name) \(control)")
                XCTAssertEqual(spec.disabledReason(control), refusal, "\(name) \(control)")
            }
            return Row(operation: name, status: runtime.lifecycleRefusal ?? "—",
                canBeginAnotherOperation: runtime.lifecycleRefusal == nil,
                canEnterGuest: runtime.lifecycleRefusal == nil)
        }
        var rows = [row("空闲")]
        let actions: [(String, AccountRuntime.OperationKind)] = [
            ("重启", .restart), ("重置", .reset), ("绑定固定节点", .bind), ("导出备份", .exportBackup), ("恢复登录态", .restore), ("删除", .delete),
        ]
        for (name, action) in actions {
            let permit = try XCTUnwrap(runtime.beginOperation(action))
            rows.append(row(name))
            runtime.finishOperation(permit)
        }
        runtime.externalSessionOpened()
        rows.append(row("终端或 SSH 会话已接收"))
        runtime.externalSessionClosed()
        let journal = store.paths.accountsDir.appendingPathComponent(".txn/\(id.rawValue)")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let reset = AccountTxn.Journal(account: id, id: UUID(), kind: .reset, before: try config.encoded(), target: nil,
                                       artifacts: .init(hadEFI: nil, credential: nil))
        try JSONEncoder().encode(reset).write(to: journal.appendingPathComponent("op.json"))
        rows.append(row("待恢复重置"))
        try FileManager.default.removeItem(at: journal)

        enum Interrupted: Error { case synthetic }
        let secret = ProxySecret(exit: "socks5://192.0.2.1:1080")
        var target = config
        target.network = .fixedNode
        target.proxy = AccountStore.proxyBlock(id: id, node: try NodeURI.parse(secret.exit).get(), secret: secret)
        XCTAssertThrowsError(try store.bindFixedNode(target, secret: secret) {
            if $0 == .readyWritten { throw Interrupted.synthetic }
        })
        rows.append(row("待恢复节点绑定"))
        // The layout 3 intent includes a staged credential. Recovery refuses when it is unavailable.
        try store.secrets.discardReplacement(id)
        XCTAssertEqual(store.recoverInterruptedTransactions().bindingFailed.map(\.0), [id])
        rows.append(row("节点绑定意图暂时不可访问"))
        try FileManager.default.removeItem(at: journal)
        runtime.closeAdmission()
        rows.append(row("退出"))
        let checking = OverviewSpec.derive(lifecycleRefusal: nil, checking: true)
        let refusing = OverviewSpec.derive(lifecycleRefusal: try XCTUnwrap(runtime.lifecycleRefusal), checking: true)
        XCTAssertFalse(checking.isEnabled(.probe))
        XCTAssertEqual(checking.disabledReason(.probe), "正在检测网络")
        XCTAssertTrue(checking.isEnabled(.network))
        XCTAssertEqual(refusing.disabledReason(.probe), runtime.lifecycleRefusal)
        overview.append(("检测中", checking))
        let header = "# 环境操作互斥\n\n| 状态 | 界面状态 | 可开始其他环境操作 | 可进入客机或修改共享 |\n| --- | --- | --- | --- |\n"
        try assertGolden("account-operation.md", header + rows.map {
            "| \($0.operation) | \($0.status) | \(bit($0.canBeginAnotherOperation)) | \(bit($0.canEnterGuest)) |\n"
        }.joined())
        let controls = OverviewSpec.Control.allCases
        let controlTitles = controls.map(\.rawValue).joined(separator: " | ")
        let overviewHeader = "# 概览控件\n\n| 状态 | 环境拒绝原因 | \(controlTitles) |\n"
        let separator = "| --- | --- |" + String(repeating: " --- |", count: controls.count) + "\n"
        let overviewRows = overview.map { name, spec in
            let states = controls.map { bit(spec.isEnabled($0)) }.joined(separator: " | ")
            return "| \(name) | \(spec.refusal ?? "—") | \(states) |\n"
        }
        try assertGolden("overview.md", overviewHeader + separator + overviewRows.joined())
    }

    func testNetworkNoticeMatrix() throws {
        struct Row {
            let title: String
            let detail: String
            let line: String
            let retry: String
        }
        let states: [NetworkNotice] = [.connecting, .wake, .reconnecting, .failed, .retrying, .authentication,
                                       .dns, .changed("192.0.2.1", "192.0.2.2"), .flagged("192.0.2.2", "已封禁"),
                                       .settings, .missingComponent, .hostOffline, .restart]
        let rows = states.map { Row(title: $0.title, detail: $0.subtitle,
                                    line: $0.lineTitle + " · " + AccountPhase.pausedDisconnected.label,
                                    retry: $0.retryTitle ?? "—") }
        try assertSheetMatrix("network-notice", title: "独立网络暂停提示", rows: rows,
                              headers: ["网络卡", "说明", "其他页面", "重试操作"]) {
            [$0.title, $0.detail, $0.line, $0.retry]
        }
    }

    @MainActor func testWorkspaceStartupMatrix() throws {
        struct Row {
            let state: String
            let sidebar: String
            let toolbar: String
            let dot: String
            let halo: Bool
            let banner: String
            let desktopOverlay: Bool
            let start: String
        }

        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cchux-start-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        try store.prepareDirectories()
        let config = AccountConfig(id: AccountID("startup")!, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                                   cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        try store.save(config)
        let runtime = AccountRuntime(config: config, store: store)
        defer { runtime.teardown(error: nil) }
        var rows: [Row] = []
        func record(_ state: String) {
            var start = "等待"
            runtime.start { result in
                switch result {
                case .success: start = "成功"
                case .failure: start = "start_failed"
                }
            }
            let banner: String
            switch WorkspaceBanner.pick(disconnected: runtime.showsDisconnect,
                                        wakeVerifying: runtime.showsWakeVerification,
                                        connecting: runtime.showsConnectingBanner,
                                        error: runtime.lastError,
                                        startupError: runtime.guestStartupError) {
            case .startupError(let error), .error(let error): banner = error
            case .wakeVerifying: banner = NetworkNotice.wake.title
            case .connecting: banner = NetworkNotice.connecting.title
            case .disconnect: banner = runtime.networkNotice().lineTitle
            case .hostSpace(let message): banner = message
            case .baseSetup: banner = "系统组件未就绪"
            case nil: banner = "—"
            }
            let color = runtime.workspaceStatusDot
            let dot = color == Palette.grayDot ? "灰" : (color == Palette.red ? "红" : "绿")
            rows.append(.init(state: state, sidebar: runtime.workspaceSidebarStatus,
                              toolbar: runtime.workspaceToolbarStatus, dot: dot, halo: runtime.workspaceStatusHalo,
                              banner: banner, desktopOverlay: runtime.workspaceBootOverlay(for: .browser) != nil,
                              start: start))
            XCTAssertEqual(runtime.workspaceBootOverlay(for: .terminal), runtime.workspaceBootOverlay(for: .browser))
            XCTAssertNil(runtime.workspaceBootOverlay(for: .overview))
        }

        var deadline: (@MainActor () -> Void)?
        let normal = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        record("虚拟机正在开机")
        runtime.didStartMachine(for: normal, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        record("已开机，等待服务应答")
        runtime.confirmGuestStartup(for: normal, desktopReady: false)
        record("服务已应答，桌面加载中")
        runtime.guest.onEvent?(.guiReady(width: 1280, height: 800))
        record("桌面已就绪")
        try XCTUnwrap(deadline)()
        runtime.teardown(error: nil)

        let slow = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        runtime.didStartMachine(for: slow, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        try XCTUnwrap(deadline)()
        record("服务应答超时")
        runtime.guest.onEvent?(.guiReady(width: 1280, height: 800))
        record("同一实例迟到恢复")

        let header = """
            # 环境启动状态

            由 UXMatrixTests 生成。示例为离线环境，独立网络断开时概览只显示网络卡，其他页面显示一行状态和「已暂停联网」。启动失败和一般错误最多两行，悬停可看全文，其他横幅保持一行。横幅优先级和整窗布局由 UXSnapshotTests 与 WindowChromeLayoutTests 校验。

            | 启动状态 | 侧栏 | 工具栏 | 状态点 | 光晕 | 横幅 | 浏览器与终端遮罩 | 新的 cch start 请求 |
            | --- | --- | --- | --- | --- | --- | --- | --- |

            """
        let lines = rows.map {
            "| \($0.state) | \($0.sidebar) | \($0.toolbar) | \($0.dot) | \(bit($0.halo)) | \($0.banner) | \($0.desktopOverlay ? "显示" : "—") | \($0.start) |"
        }
        try assertGolden("workspace-startup.md", header + lines.joined(separator: "\n") + "\n")
    }

    func testStatusSurfacesMatrix() throws {
        struct Row {
            let id: String
            let sidebar: String
            let toolbar: String
            let statusMenu: String
            let environmentMenu: String
            let statusTitle: String
            let dot: AccountStatusSpec.Dot
            let halo: Bool
        }

        var probe = BackupUXFixture.probe
        probe.location = "东京, 日本"
        var unlocatedProbe = probe
        unlocatedProbe.location = " "
        let fixtures: [(String, AccountStatusSpec)] = [
            ("stopped-proxy", .derive(vmState: .stopped, phase: .stopped, mode: .fixedNode, probe: probe)),
            ("stopped-unprobed", .derive(vmState: .stopped, phase: .stopped, mode: .fixedNode)),
            ("stopped-pending", .derive(vmState: .stopped, phase: .stopped, mode: .fixedNode, pendingBinding: true)),
            ("stopped-local", .derive(vmState: .stopped, phase: .stopped, mode: .hostDirect)),
            ("stopped-offline", .derive(vmState: .stopped, phase: .stopped, mode: .offline)),
            ("starting", .derive(vmState: .starting, phase: .stopped, mode: .fixedNode)),
            ("waiting-for-guest", .derive(vmState: .running, phase: .online, mode: .hostDirect, awaitingStartup: true)),
            ("startup-timeout", .derive(vmState: .running, phase: .online, mode: .hostDirect, startupFailed: true)),
            ("verifying-exit", .derive(vmState: .running, phase: .pausedDisconnected, mode: .fixedNode, probe: probe, verifyingExit: true)),
            ("connecting", .derive(vmState: .running, phase: .pausedDisconnected, mode: .fixedNode, connecting: true)),
            ("online-unprobed", .derive(vmState: .running, phase: .online, mode: .fixedNode)),
            ("online-proxy", .derive(vmState: .running, phase: .online, mode: .fixedNode, probe: probe)),
            ("degraded-proxy", .derive(vmState: .running, phase: .online, mode: .fixedNode, probe: probe, networkDegraded: true)),
            ("online-without-location", .derive(vmState: .running, phase: .online, mode: .fixedNode, probe: unlocatedProbe)),
            ("online-local", .derive(vmState: .running, phase: .online, mode: .hostDirect)),
            ("running-offline", .derive(vmState: .running, phase: .offline, mode: .offline)),
            ("disconnected", .derive(vmState: .running, phase: .pausedDisconnected, mode: .fixedNode, probe: probe)),
            ("stopping", .derive(vmState: .stopping, phase: .stopped, mode: .fixedNode)),
            ("stop-timeout", .derive(vmState: .stopping, phase: .stopped, mode: .fixedNode, stopFailed: true))
        ]
        let rows = fixtures.map { id, status in
            let summary = AccountStatusSpec.statusBarTitle([("示例环境", status)])
            XCTAssertEqual(summary.dot, status.dot, id)
            XCTAssertEqual(status.halo, status.dot == .online, id)
            return Row(id: id, sidebar: status.long, toolbar: status.short, statusMenu: status.long,
                       environmentMenu: status.menuText, statusTitle: summary.text, dot: status.dot, halo: status.halo)
        }
        let states = Dictionary(uniqueKeysWithValues: fixtures)
        let unprobed = try XCTUnwrap(states["online-unprobed"])
        let proxy = try XCTUnwrap(states["online-proxy"])
        let degraded = try XCTUnwrap(states["degraded-proxy"])
        let local = try XCTUnwrap(states["online-local"])
        let disconnected = try XCTUnwrap(states["disconnected"])
        XCTAssertFalse(rows.contains { $0.environmentMenu.contains("东京") })
        XCTAssertEqual(proxy.menuText, "运行中")
        XCTAssertEqual(states["running-offline"]?.menuText, "运行中")
        XCTAssertEqual(states["stopped-proxy"]?.menuText, "已关机")
        XCTAssertEqual(states["startup-timeout"]?.menuText, "未响应")
        XCTAssertEqual(degraded.menuText, "连接不稳定")
        XCTAssertEqual(disconnected.menuText, "已暂停联网")
        XCTAssertEqual(unprobed.short, "未检测")
        XCTAssertEqual(degraded.short, "东京 · 连接不稳定")
        XCTAssertEqual(degraded.dot, .degraded)
        XCTAssertEqual(states["online-without-location"]?.short, "位置未知")
        XCTAssertEqual(states["online-without-location"]?.dot, .online)
        XCTAssertEqual(AccountStatusSpec.statusBarTitle([("a", proxy), ("b", unprobed), ("c", local)]).text, "2 个环境在线")
        XCTAssertEqual(AccountStatusSpec.statusBarTitle([("a", proxy), ("b", degraded)]).text, "2 个环境在线")
        XCTAssertEqual(AccountStatusSpec.statusBarTitle([("a", proxy), ("b", degraded)]).dot, .degraded)
        XCTAssertEqual(AccountStatusSpec.statusBarTitle([("a", degraded), ("b", disconnected)]).text, "b \(disconnected.short)")
        XCTAssertEqual(AccountStatusSpec.statusBarTitle([("a", proxy), ("b", disconnected)]).text, "b \(disconnected.short)")
        XCTAssertEqual(AccountStatusSpec.statusBarTitle([]).text, "0 个环境在线")
        try assertSheetMatrix("status-surfaces", title: "环境状态 · 侧栏、工具栏与状态栏", rows: rows,
                              headers: ["状态", "侧栏", "工具栏", "其他环境", "状态栏菜单", "状态栏标题（单环境）", "状态点", "光晕"]) {
            [$0.id, $0.sidebar, $0.toolbar, $0.environmentMenu, $0.statusMenu, $0.statusTitle, $0.dot.rawValue, bit($0.halo)]
        }
    }

    @MainActor func testAccountEntryMatrix() throws {
        struct Row {
            let id: String
            let spec: AccountEntrySpec
        }
        let phases: [(String, NodeWizard.Phase)] = [
            ("new-edit", .edit), ("new-checking", .checking), ("new-passed", .passed),
            ("new-failed", .failed("检查失败")), ("new-building", .building(0.35, "")),
            ("new-ready", .ready(BackupUXFixture.id)),
        ]
        let pick = RestoreSheetSpec.derive(phase: .pickFile)
        let rows = phases.map { id, phase in
            Row(id: id, spec: .derive(mode: .new, nodePhase: phase, restore: pick))
        } + restoreRows.map { row in
            Row(id: row.id, spec: .derive(mode: .restore, nodePhase: .edit, restore: row.spec))
        }
        try assertSheetMatrix("account-entry", title: "新建与恢复环境顶栏", rows: rows,
                              headers: ["阶段", "标题", "右侧入口", "左侧返回"]) {
            [$0.id, $0.spec.title, $0.spec.restoreLink ?? "—", $0.spec.backLabel ?? "—"]
        }
    }

    private struct RestoreRow {
        let id: String
        let spec: RestoreSheetSpec
        var nodeLine: String? = nil
        var duplicateNote: String? = nil
        var failedNodeNote: String? = nil
    }

    private var restoreRows: [RestoreRow] {
        let inspected = BackupUXFixture.inspected()
        let preview = RestoreSheetSpec.derive(phase: .preview(inspected))
        let receivedBytes: UInt64 = 42 << 20
        let totalBytes: UInt64 = 118 << 20
        let probes: [(String, RestoreFlow.ProbeState)] = [
            ("preview-checking", .checking), ("preview-ok", .passed(BackupUXFixture.probe)),
            ("preview-failed", .failed("检测失败：网络用户名或密码错误")),
        ]
        var rows: [RestoreRow] = [
            RestoreRow(id: "pick-file", spec: .derive(phase: .pickFile)),
            RestoreRow(id: "verifying-link", spec: .derive(phase: .verifyingLink)),
            RestoreRow(id: "downloading", spec: .derive(phase: .downloading(receivedBytes: receivedBytes, totalBytes: totalBytes))),
            RestoreRow(id: "download-interrupted", spec: .derive(phase: .downloadInterrupted(receivedBytes: receivedBytes, totalBytes: totalBytes))),
            RestoreRow(id: "inspecting", spec: .derive(phase: .inspecting(.init(stage: .decrypting(completedBytes: 10, totalBytes: 20))))),
            RestoreRow(id: "preview-no-secret", spec: preview),
        ]
        let probeRows: [RestoreRow] = probes.map { id, state in
            RestoreRow(id: id, spec: preview, nodeLine: state.nodeLine(endpoint: inspected.endpointPreview),
                       failedNodeNote: state.failed ? RestoreSheetSpec.failedNodeNote : nil)
        }
        rows.append(contentsOf: probeRows)
        let trailingRows: [RestoreRow] = [
            RestoreRow(id: "preview-duplicate", spec: preview,
                       nodeLine: RestoreFlow.ProbeState.passed(BackupUXFixture.probe).nodeLine(endpoint: inspected.endpointPreview),
                       duplicateNote: NodeSheetSpec.duplicateNote("已有环境")),
            RestoreRow(id: "restoring", spec: .derive(phase: .restoring(inspected, .init(stage: .creatingAccount)))),
            RestoreRow(id: "failed-inspect", spec: .derive(phase: .failed("密码错误或备份文件已损坏", nil))),
            RestoreRow(id: "failed-before-create", spec: .derive(phase: .failed("环境名称不能为空", inspected))),
            RestoreRow(id: "failed-after-create", spec: .derive(phase: .createdIncomplete(BackupUXFixture.id, "恢复未完成"))),
            RestoreRow(id: "done-pending", spec: .derive(phase: .ready(BackupUXFixture.id, restoredBrowser: true), pendingNode: true)),
            RestoreRow(id: "done-browser", spec: .derive(phase: .ready(BackupUXFixture.id, restoredBrowser: true))),
            RestoreRow(id: "done-claude-only", spec: .derive(phase: .ready(BackupUXFixture.id, restoredBrowser: false))),
        ]
        rows.append(contentsOf: trailingRows)
        return rows
    }

    func testRestoreMatrix() throws {
        try assertSheetMatrix("restore", title: "恢复备份", rows: restoreRows,
                              headers: ["阶段", "主动作", "次动作", "取消", "处理中", "节点行", "同 IP 提示", "失效处理", "浏览器提示", "待绑定提示"]) {
            [$0.id, $0.spec.primaryTitle ?? "—", $0.spec.secondaryTitle ?? "—", bit($0.spec.hasCancel), bit($0.spec.isWorking),
             $0.nodeLine ?? "—", $0.duplicateNote ?? "—", $0.failedNodeNote ?? "—", $0.spec.browserNote ?? "—", $0.spec.pendingNote ?? "—"]
        }
    }

    func testRestoreContentsMatrix() throws {
        struct Row {
            let id: String
            let spec: RestoreContentsSpec
        }
        let states = [
            ("empty", false, false, false), ("claude", true, false, false),
            ("browser", false, true, false), ("both", true, true, false), ("skip-browser", true, true, true),
        ]
        let rows = states.map { id, claude, browser, skip in
            let backup = BackupUXFixture.inspected(browser: browser, claude: claude)
            return Row(id: id, spec: RestoreContentsSpec(backup, skipBrowser: skip))
        }
        try assertSheetMatrix("restore-contents", title: "恢复预览中的资料", rows: rows,
                              headers: ["状态", "Claude Code", "浏览器", "本次恢复浏览器资料"]) {
            [$0.id, $0.spec.claudeLabel, $0.spec.browserLabel, bit($0.spec.restoreBrowserState)]
        }
    }

    func testExportMatrix() throws {
        struct Row {
            let id: String
            let spec: ExportSheetSpec
        }
        let uploadedBytes: UInt64 = 42 << 20
        let totalBytes: UInt64 = 118 << 20
        let sampleReceipt = BackupLinkReceipt(
            linkID: "AbCdEfGhIjKlMnOpQrStUv",
            url: "https://cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv",
            revokeToken: "rev_sample",
            size: totalBytes,
            expiresAt: Date(timeIntervalSince1970: 1_797_676_200)
        )
        var states: [(String, ExportBackupSheet.Phase, String?, Bool)] = [
            ("form", .form, nil, false), ("form-connected", .form, nil, false),
            ("busy", .form, "正在重置", false), ("stopping", .form, nil, true),
            ("working", .working(.init(stage: .preparingVM)), nil, false),
            ("uploading-link", .working(.init(stage: .uploading(completedBytes: uploadedBytes, totalBytes: totalBytes)), isLink: true), nil, false),
        ]
        let terminalStates: [(String, ExportBackupSheet.Phase, String?, Bool)] = [
            ("failed", .failed("导出失败"), nil, false),
            ("done", .done(URL(fileURLWithPath: "/tmp/example.cchbackup")), nil, false),
            ("done-random", .done(URL(fileURLWithPath: "/tmp/example.cchbackup"), randomPassword: "fixture"), nil, false),
            ("link-created", .linkCreated(sampleReceipt, randomPassword: nil), nil, false),
            ("link-revoked", .linkCreated(sampleReceipt, randomPassword: nil, revokeNotice: "链接已撤销。", isRevoked: true), nil, false),
        ]
        states.append(contentsOf: terminalStates)
        let networks: [(String, NetworkMode, Bool)] = [
            ("fixedNode", .fixedNode, false), ("pendingFixedNode", .fixedNode, true),
            ("hostDirect", .hostDirect, false), ("offline", .offline, false),
        ]
        var rows: [Row] = []
        for (net, mode, needsBinding) in networks {
            for (name, phase, refusal, stopping) in states {
                let spec = ExportSheetSpec.derive(phase: phase, mode: mode, needsBinding: needsBinding,
                                                  lifecycleRefusal: refusal, stopping: stopping,
                                                  externalSessions: name == "form-connected" ? 1 : 0)
                XCTAssertEqual(spec.passwordNote != nil, name == "done-random")
                XCTAssertEqual(spec.extraTitle == "复制密码", name == "done-random")
                XCTAssertEqual(spec.sessionWarning != nil, name == "form-connected")
                if case .form = phase {
                    XCTAssertFalse(spec.needsSessionWarning(externalSessions: 0))
                    XCTAssertEqual(spec.needsSessionWarning(externalSessions: 1), name != "form-connected")
                }
                // Issue #176: only a bound fixed node carries connection details into the backup, and only the form says so.
                let carriesNode = mode == .fixedNode && !needsBinding
                XCTAssertEqual(ExportSheetSpec.includesNodeSecret(mode: mode, needsBinding: needsBinding), carriesNode, net)
                if case .form = phase, carriesNode {
                    XCTAssertEqual(spec.nodeNote, ExportSheetSpec.nodeSecretNote, "\(net)-\(name)")
                } else {
                    XCTAssertNil(spec.nodeNote, "\(net)-\(name)")
                }
                rows.append(Row(id: "\(net)-\(name)", spec: spec))
            }
        }
        try assertSheetMatrix("export", title: "导出备份", rows: rows,
                              headers: ["状态", "主动作", "附加动作", "次动作", "取消", "处理中", "禁用原因", "备份内容提示", "外部连接提醒", "密码提示"]) {
            [$0.id, $0.spec.primaryTitle ?? "—", $0.spec.extraTitle ?? "—", $0.spec.secondaryTitle ?? "—", bit($0.spec.hasCancel), bit($0.spec.isWorking),
             $0.spec.refusal ?? "—", $0.spec.nodeNote ?? "—", $0.spec.sessionWarning ?? "—", $0.spec.passwordNote ?? "—"]
        }
    }

    @MainActor func testConfirmationCopyMatrix() throws {
        struct Row {
            let surface: String
            let title: String?
            let message: String
            let action: String?
            let secondaryAction: String?
        }
        XCTAssertNil(OverviewSpec.FolderWarning(sensitive: nil, connected: false))
        let shared = try XCTUnwrap(OverviewSpec.FolderWarning(sensitive: nil, connected: true))
        let sensitive = try XCTUnwrap(OverviewSpec.FolderWarning(sensitive: .homeDirectory, connected: false))
        let combined = try XCTUnwrap(OverviewSpec.FolderWarning(sensitive: .homeDirectory, connected: true))
        XCTAssertEqual(shared.message, AttachCwd.interruptWarning)
        XCTAssertEqual(sensitive.message, FolderPolicy.Warning.homeDirectory.message)
        XCTAssertEqual(combined.message, sensitive.message + "\n\n" + shared.message)
        let rows = [
            Row(surface: "关机", title: DialogsModifier.confirmationTitle("关机", "示例环境"),
                message: DialogsModifier.activeTerminalMessage, action: AppModel.ActiveTerminalAction.shutdown.rawValue, secondaryAction: nil),
            Row(surface: "重启", title: DialogsModifier.confirmationTitle("重启", "示例环境"),
                message: DialogsModifier.activeTerminalMessage, action: AppModel.ActiveTerminalAction.restart.rawValue, secondaryAction: nil),
            Row(surface: "概览 · 关机时授权", title: DesktopAppUX.grantTitle,
                message: DesktopAppUX.grantMessage("示例环境"), action: DesktopAppUX.allowOpen,
                secondaryAction: "取消"),
            Row(surface: "概览 · 运行中授权", title: DesktopAppUX.grantTitle,
                message: DesktopAppUX.grantMessage("示例环境"), action: DesktopAppUX.enableOnStop,
                secondaryAction: "取消"),
            Row(surface: "启动环境 · Mac 空间不足", title: DialogsModifier.confirmationTitle("启动", "示例环境"),
                message: DialogsModifier.lowSpaceMessage(1 << 30), action: DialogsModifier.continueStart, secondaryAction: "取消"),
            Row(surface: "重置环境", title: DialogsModifier.confirmationTitle("重置", "示例环境"), message: DialogsModifier.resetMessage,
                action: "重置", secondaryAction: DialogsModifier.resetBackupAction),
            Row(surface: "删除环境", title: DialogsModifier.confirmationTitle("删除", "示例环境"), message: DialogsModifier.deleteMessage,
                action: "删除", secondaryAction: nil),
            // Issue #346: a damaged plugins.json is repaired only after its own confirmation.
            Row(surface: "删除环境 · 扩展设置可修复", title: DialogsModifier.confirmationTitle("修复扩展设置并删除", "示例环境"),
                message: DialogsModifier.repairPluginSettingsMessage, action: DialogsModifier.repairPluginSettingsAction,
                secondaryAction: nil),
            Row(surface: "删除环境 · 扩展设置无读取权限", title: DialogsModifier.recoveryTitle,
                message: PluginSettingsFault.permissionDenied.deleteFailure, action: DialogsModifier.revealAction,
                secondaryAction: "好"),
            Row(surface: "删除环境 · 扩展设置损坏且无法确认归属", title: DialogsModifier.recoveryTitle,
                message: PluginSettingsFault.unprovable.deleteFailure, action: DialogsModifier.revealAction,
                secondaryAction: "好"),
            Row(surface: "导出备份", title: "导出环境备份", message: ExportBackupSheet.exportNote,
                action: "导出…", secondaryAction: nil),
            Row(surface: "导出备份 · 撤销上次链接", title: ExportSheetSpec.previousLinkTitle,
                message: ExportSheetSpec.previousLinkConfirmation, action: ExportSheetSpec.previousLinkConfirm,
                secondaryAction: ExportSheetSpec.previousLinkKeep),
            Row(surface: "选择项目文件夹", title: nil, message: AppModel.folderChooserAccessMessage,
                action: nil, secondaryAction: nil),
            Row(surface: "新增项目文件夹 · 已连接终端", title: shared.title, message: shared.message,
                action: shared.confirm, secondaryAction: "取消"),
            Row(surface: "新增敏感目录 · 无终端", title: sensitive.title, message: sensitive.message,
                action: sensitive.confirm, secondaryAction: "取消"),
            Row(surface: "新增敏感目录 · 已连接终端", title: combined.title, message: combined.message,
                action: combined.confirm, secondaryAction: "取消"),
            Row(surface: "通用错误", title: DialogsModifier.errorTitle, message: "重启失败：…",
                action: "好", secondaryAction: nil),
        ]
        try assertSheetMatrix("confirmations", title: "操作确认文案", rows: rows,
                              headers: ["界面", "标题", "文案", "主动作", "次动作"]) {
            [$0.surface, $0.title ?? "—", $0.message.replacingOccurrences(of: "\n\n", with: "<br>"),
             $0.action ?? "—", $0.secondaryAction ?? "—"]
        }
    }

    /// 账号「…」菜单: every state keeps the same rows, disables what cannot run with a reason, and never
    /// starts, ends or doubles a separator (Issue #150 n: the dangling line under 删除…).
    func testPowerControlMatrix() throws {
        struct Row {
            let condition: String
            let title: String
            let isOn: Bool
            let value: String
            let transition: String?
            let toggleRefusal: String?
            let restartRefusal: String?
        }
        let cases: [(String, PowerControlSpec)] = [
            ("已关机", .init(vmState: .stopped)),
            ("待绑定代理", .init(vmState: .stopped, needsBinding: true)),
            ("准备系统组件", .init(vmState: .stopped, preparing: true)),
            ("启动中", .init(vmState: .starting)),
            ("等待环境应答", .init(vmState: .running, awaitingGuest: true)),
            ("运行中", .init(vmState: .running)),
            ("编辑扩展", .init(vmState: .running, editingPlugin: true)),
            ("导出中", .init(vmState: .running, lifecycleRefusal: AccountTxn.Kind.exportBackup.status)),
            ("关机中", .init(vmState: .stopping)),
            ("关机超时", .init(vmState: .stopping, lifecycleRefusal: "环境未能停止，请重启 cchouse", stopFailed: true))
        ]
        let rows = cases.map { condition, power in
            Row(condition: condition, title: PowerControlSpec.title(power.vmState), isOn: power.isOn,
                value: power.accessibilityValue, transition: power.transition, toggleRefusal: power.toggleRefusal, restartRefusal: power.restartRefusal)
        }
        try assertSheetMatrix("power-control", title: "环境电源", rows: rows,
                              headers: ["条件", "动作", "开关", "辅助功能值", "开关过程状态", "电源禁用原因", "重启禁用原因"]) { row in
            [row.condition, row.title, row.isOn ? "开" : "关", row.value, row.transition ?? "—", row.toggleRefusal ?? "—", row.restartRefusal ?? "—"]
        }
    }

    @MainActor
    func testMenuQuitMatrix() throws {
        struct Row {
            let state: String
            let refusal: String?
        }
        func row(_ state: String, _ activity: AppUpdateActivitySnapshot = .init(),
                 locked: Bool = false, cliBusy: Bool = false) -> Row {
            Row(state: state, refusal: AppDelegate.quitRefusal(activity, sheetLocked: locked, cliBusy: cliBusy))
        }
        let rows = [
            row("普通弹窗或确认框"), row("有环境在运行", .init(runningAccountCount: 1)),
            row("弹窗禁止关闭", locked: true), row("命令行工具操作中", cliBusy: true),
            row("导出", .init(accountOperation: "导出备份")), row("备份链接", .init(backupTransferActivity: "上传备份链接")),
            row("环境升级", .init(accountUpgrading: true, runningAccountCount: 1)),
            row("安装应用", .init(desktopAppActivity: "安装桌面应用")), row("安装扩展", .init(pluginActivity: "安装扩展")),
            row("安装系统组件", .init(baseSetupWorking: true)), row("仅下载系统组件或 Claude Code"),
        ]
        try assertSheetMatrix("menu-quit", title: "菜单退出与 ⌘Q", rows: rows, headers: ["状态", "尝试退出", "提示"]) {
            [$0.state, $0.refusal == nil ? "正常退出" : "保留任务", $0.refusal ?? "—"]
        }
    }

    func testMoreMenuMatrix() throws {
        struct Row {
            let id: String
            let vmState: String
            let lifecycleRefusal: String?
            let cliInstalled: Bool
            let isDefault: Bool
            let powerTitle: String
            let powerRefusal: String?
            let spec: MoreMenuSpec
        }
        let states: [(String, AccountRuntime.VMState)] = [("stopped", .stopped), ("starting", .starting),
                                                          ("running", .running), ("stopping", .stopping)]
        let refusal = AccountTxn.Kind.restart.status
        var rows: [Row] = []
        for (stateName, vmState) in states {
            for lifecycleRefusal in [nil, refusal] {
                for cliInstalled in [false, true] {
                    for isDefault in [false, true] {
                        // 设为默认 needs the cch command (and 2+ accounts, assumed here).
                        let power = PowerControlSpec(vmState: vmState, lifecycleRefusal: lifecycleRefusal)
                        let spec = MoreMenuSpec.derive(power: power,
                                                       operationStatus: lifecycleRefusal, cliInstalled: cliInstalled,
                                                       showsDefaultControls: cliInstalled,
                                                       isDefault: isDefault)
                        let id = [stateName, lifecycleRefusal == nil ? "idle" : "busy", cliInstalled ? "cli" : "nocli",
                                  isDefault ? "default" : "other"].joined(separator: "-")
                        rows.append(Row(id: id, vmState: stateName, lifecycleRefusal: lifecycleRefusal,
                                        cliInstalled: cliInstalled, isDefault: isDefault,
                                        powerTitle: PowerControlSpec.title(vmState), powerRefusal: power.toggleRefusal, spec: spec))
                    }
                }
            }
        }
        for row in rows {
            let spec = row.spec
            XCTAssertTrue(spec.separatorsAreWellFormed, row.id)
            let kinds = spec.entries.filter { if case .status = $0 { return false }; return true }
            XCTAssertEqual(spec.entries.count - kinds.count, row.lifecycleRefusal == nil ? 0 : 1, "\(row.id): one status line at most")
            XCTAssertNotEqual(kinds.first, .separator, row.id)
            XCTAssertNotEqual(kinds.last, .separator, row.id)
            for (a, b) in zip(kinds, kinds.dropFirst()) {
                XCTAssertFalse(a == .separator && b == .separator, "\(row.id): two separators in a row")
            }
            let actions = spec.items.map(\.action)
            let copy: [MoreMenuSpec.Entry] = row.cliInstalled ? [.item(.init(action: .copyCommand, title: "复制终端命令"))] : []
            let setDefault: [MoreMenuSpec.Entry] = row.cliInstalled && !row.isDefault
                ? [.item(.init(action: .setDefault, title: "设为命令行默认环境"))] : []
            XCTAssertEqual(Array(kinds.prefix(copy.count + setDefault.count)), copy + setDefault, row.id)
            XCTAssertEqual(actions, (copy.isEmpty ? [] : [.copyCommand]) + (setDefault.isEmpty ? [] : [.setDefault])
                            + [.rename, .restart, .exportBackup, .extensions, .preferences, .reset, .delete], row.id)
            XCTAssertEqual(kinds.map { entry -> String? in
                if case .item(let item) = entry { return item.title }
                return "—"
            }, (copy.isEmpty ? [] : ["复制终端命令"]) + (setDefault.isEmpty ? [] : ["设为命令行默认环境"])
                            + ["重命名…", "重启环境", "导出备份…", "—", "扩展管理…", "设置…", "—", "重置环境…", "删除环境…"], row.id)
            for item in spec.items where [.extensions, .preferences].contains(item.action) {
                XCTAssertTrue(item.isEnabled, "\(row.id): \(item.title) does not depend on the account")
            }
            XCTAssertEqual(spec.items.filter(\.danger).map(\.action), [.delete], row.id)
            for item in spec.items where !item.isEnabled {
                XCTAssertFalse(item.disabledReason?.isEmpty ?? true, "\(row.id): \(item.title) says why")
            }
            if let refusal = row.lifecycleRefusal {
                XCTAssertEqual(spec.entries.first, .status(refusal), row.id)
                for item in spec.items where [.rename, .restart, .exportBackup, .reset, .delete].contains(item.action) {
                    XCTAssertEqual(item.disabledReason, refusal, "\(row.id): \(item.title)")
                }
            }
            let rename = try XCTUnwrap(spec.item(for: .rename))
            XCTAssertEqual(rename.isEnabled, row.lifecycleRefusal == nil, row.id)
            let restart = try XCTUnwrap(spec.items.first { $0.action == .restart })
            XCTAssertEqual(restart.isEnabled, row.vmState == "running" && row.lifecycleRefusal == nil, row.id)
        }
        let editingPlugin = MoreMenuSpec.derive(power: .init(vmState: .running, lifecycleRefusal: nil, editingPlugin: true),
                                                operationStatus: nil, cliInstalled: false,
                                                showsDefaultControls: false, isDefault: false)
        XCTAssertEqual(editingPlugin.item(for: .rename)?.disabledReason, AccountTxn.Kind.configurePlugin.status)
        let pendingBinding = MoreMenuSpec.derive(power: .init(vmState: .stopped, lifecycleRefusal: nil, needsBinding: true),
                                                 operationStatus: nil, cliInstalled: false,
                                                 showsDefaultControls: false, isDefault: false)
        XCTAssertTrue(pendingBinding.item(for: .rename)?.isEnabled == true)
        XCTAssertEqual(MoreMenuSpec.managementActions, [.rename, .exportBackup, .copyCommand, .setDefault, .reset, .delete])
        XCTAssertEqual(MoreMenuSpec.join([[], [], []]), [])
        let one = MoreMenuSpec.Item(action: .delete, title: "删除环境…")
        XCTAssertEqual(MoreMenuSpec.join([[], [one], [], [one], []]), [.item(one), .separator, .item(one)])

        try assertSheetMatrix("more-menu", title: "环境菜单", rows: rows,
                              headers: ["状态", "操作状态", "当前环境", "管理环境（方括号内为禁用项及原因）", "全局"]) { row in
            func label(_ title: String, _ reason: String?) -> String {
                reason.map { "[\(title)：\($0)]" } ?? title
            }
            func action(_ action: MoreMenuSpec.Action) -> String? {
                guard let item = row.spec.item(for: action) else { return nil }
                return label(item.menuTitle, item.disabledReason)
            }
            let status = row.spec.entries.compactMap { if case .status(let s) = $0 { return s }; return nil }.first
            let current = [label(row.powerTitle, row.powerRefusal), action(.restart), "管理环境"].compactMap { $0 }
            let management = MoreMenuSpec.managementActions.compactMap(action)
            return [row.id, status ?? "—", current.joined(separator: " · "), management.joined(separator: " · "),
                    "新建环境 · 从备份恢复"]
        }
    }

    /// 「扩展管理…」 entry points (docs/ux/README.md §11.1): global, 0-account reachable, disabled only behind another sheet.
    func testExtensionsEntryMatrix() throws {
        struct Row {
            let surface: String
            let accounts: Int
            let sheetOpen: Bool
            let title: String
            let enabled: Bool
        }
        var rows: [Row] = []
        for surface in ["cchouse 菜单", "状态栏菜单", "环境「…」菜单"] {
            // The account menu only exists with an account; the other two are reachable with none.
            for accounts in surface == "环境「…」菜单" ? [1] : [0, 1] {
                for sheetOpen in surface == "环境「…」菜单" ? [false] : [false, true] {
                    rows.append(Row(surface: surface, accounts: accounts, sheetOpen: sheetOpen, title: ExtensionsEntrySpec.title,
                                    enabled: ExtensionsEntrySpec.isEnabled(sheetOpen: sheetOpen)))
                }
            }
        }
        for row in rows {
            XCTAssertEqual(row.title, "扩展管理…")
            XCTAssertEqual(row.enabled, !row.sheetOpen, row.surface)
        }
        try assertSheetMatrix("extensions-entry", title: "扩展 · 入口", rows: rows,
                              headers: ["入口", "环境数", "其他弹窗打开", "菜单项", "可用"]) {
            [$0.surface, "\($0.accounts)", bit($0.sheetOpen), $0.title, bit($0.enabled)]
        }
    }

    func testExtensionsRollbackMatrix() throws {
        try assertSheetMatrix("extensions-rollback", title: "扩展 · 服务回退", rows: ["扩展管理", "概览", "服务详情"],
                              headers: ["入口", "已启用的运行环境启动失败且有前版", "操作", "确认"]) {
            [$0, ServiceRollbackSpec.notice("0.1.6071"), ServiceRollbackSpec.action,
             ServiceRollbackSpec.message(from: "0.1.6072", to: "0.1.6071").replacingOccurrences(of: "\n", with: " ")]
        }
    }

    /// 「扩展」 sheet list (docs/ux/README.md §11.2), including update actions and progress.
    func testExtensionsSheetMatrix() throws {
        struct Row {
            let id: String
            let spec: ExtensionsSheetSpec
        }
        typealias Index = ExtensionsSheetSpec.IndexItem
        typealias Installed = ExtensionsSheetSpec.InstalledItem
        let official = Index(id: "hello-http", name: "Hello HTTP", version: "0.2.0", description: "示例 HTTP 扩展")
        let next = Index(id: "hello-http-next", name: "Hello HTTP Next", version: "0.3.0", description: nil)
        let newer = Index(id: "hello-http-pro", name: "Hello HTTP Pro", version: "1.0.0", description: "需要新版 App",
                          block: .updateRequired)
        let installed = Installed(id: "hello-http", name: "Hello HTTP", version: "0.1.0", description: "示例 HTTP 扩展",
                                  local: false)
        let delisted = Installed(id: "hello-http-legacy", name: "Hello HTTP Legacy", version: "0.0.9", description: nil,
                                 local: false)
        let local = Installed(id: "hello-http-dev", name: "Hello HTTP Dev", version: "0.1.0-dev", description: "本地开发包",
                              local: true)
        let localMatchingIndex = Installed(id: official.id, name: "Hello HTTP Local", version: "0.1.0",
                                           description: nil, local: true)
        let removing = Installed(id: "hello-http", name: "Hello HTTP", version: "0.1.0", description: nil, local: false,
                                 removal: .active)
        let installedCached = Installed(id: "hello-http-cached", name: "Hello HTTP Cached", version: "0.1.0",
                                        description: "本机已缓存", local: false)
        let cachedIndex = Index(id: "hello-http-cached", name: "Hello HTTP Cached", version: "0.1.0", description: "本机已缓存")
        let accountAllowed = ExtensionsSheetSpec.AccountContext(name: "工作环境", access: .allowed,
                                                                installedPluginIDs: [official.id, delisted.id])
        let accountUnreadable = ExtensionsSheetSpec.AccountContext(name: "工作环境", access: .unreadable,
                                                                   installedPluginIDs: [])
        let accountDisallowed = ExtensionsSheetSpec.AccountContext(name: "离线环境",
                                                                   access: .disallowed(ExtensionsSheetSpec.networkRequiredHelp),
                                                                   installedPluginIDs: [official.id])
        let cases: [(String, ExtensionsSheetSpec)] = [
            ("loading", .derive(listing: .loading, library: [installed])),
            ("official", .derive(listing: .loaded([official, next, newer]), library: [installed])),
            ("installing", .derive(listing: .loaded([official, next]), library: [],
                                   installing: ["hello-http-next": ExtensionsSheetSpec.progress(received: 1_200_000, total: 3_400_000)])),
            ("update-available", .derive(listing: .loaded([official]), library: [installed],
                                         updateVersions: [official.id: official.version])),
            ("updating", .derive(listing: .loaded([official]), library: [installed],
                                 updateVersions: [official.id: official.version],
                                 updating: [official.id: .progress(ExtensionsSheetSpec.progress(received: 1_200_000, total: 3_400_000))])),
            ("cancelling-update", .derive(listing: .loaded([official]), library: [installed],
                                          updateVersions: [official.id: official.version],
                                          updating: [official.id: .cancelling(waitingForTrial: false)])),
            ("account-cancelling-trial", .derive(listing: .loaded([official]), library: [installed],
                                                 updateVersions: [official.id: official.version],
                                                 updating: [official.id: .cancelling(waitingForTrial: true)], account: accountAllowed)),
            ("delisted-and-local", .derive(listing: .loaded([official]), library: [local, delisted, installed])),
            ("account-local-update", .derive(listing: .loaded([official]), library: [localMatchingIndex],
                                             updateVersions: [official.id: official.version], account: accountAllowed)),
            ("account-local-install", .derive(listing: .loaded([official]), library: [localMatchingIndex],
                                              updateVersions: [official.id: official.version],
                                              account: .init(name: "示例", access: .allowed, installedPluginIDs: []))),
            ("local-matches-index", .derive(listing: .loaded([official, next]), library: [localMatchingIndex, delisted])),
            ("removing", .derive(listing: .loaded([official]), library: [removing])),
            ("removing-in-flight", .derive(listing: .loaded([official]), library: [installed], removing: ["hello-http"])),
            ("failed", .derive(listing: .failed("无法连接"), library: [installed, local])),
            ("failed-empty", .derive(listing: .failed("签名无效"), library: [])),
            ("library-unreadable", .derive(listing: .loaded([official]), library: nil)),
            ("empty-index", .derive(listing: .loaded([]), library: [])),
            ("account-mixed", .derive(listing: .loaded([official, cachedIndex, next, newer]),
                                      library: [installed, installedCached, delisted, local],
                                      updateVersions: [official.id: official.version],
                                      account: accountAllowed)),
            ("account-removing", .derive(listing: .loaded([official]), library: [removing], account: accountAllowed)),
            ("account-settings-unreadable", .derive(listing: .loaded([official, next]), library: [installed],
                                                    account: accountUnreadable)),
            ("account-disallowed", .derive(listing: .loaded([official, cachedIndex, next, newer]),
                                           library: [installed, installedCached],
                                           account: accountDisallowed)),
            ("account-library-unreadable", .derive(listing: .loaded([official]), library: nil,
                                                   account: accountAllowed)),
        ]
        let rows = cases.map { Row(id: $0.0, spec: $0.1) }
        for row in rows {
            XCTAssertEqual(Set(row.spec.rows.map(\.id)).count, row.spec.rows.count, "\(row.id): one row per id")
            for item in row.spec.rows {
                XCTAssertTrue(item.action == .unsupported || ["安装", "移除", "更新…", "检查更新", "正在移除…",
                    "正在取消…", "正在取消，等待环境结束检查…"].contains(item.actionTitle) || item.actionTitle.hasSuffix(" MB"),
                              "\(row.id): store action or progress")
                XCTAssertFalse(item.detail.contains("://"), "\(row.id): never a URL")
            }
            if row.spec.libraryUnreadable { XCTAssertTrue(row.spec.rows.isEmpty, row.id) }
            if row.id.hasPrefix("account-") {
                XCTAssertNotNil(row.spec.subtitle, row.id)
            } else {
                XCTAssertNil(row.spec.subtitle, row.id)
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.spec) })
        for (id, secondary) in [("account-local-update", "移除"), ("account-local-install", "安装")] {
            let row = try XCTUnwrap(byID[id]?.rows.first)
            XCTAssertEqual(row.detail, "版本 0.1.0 → 0.2.0")
            XCTAssertEqual(row.actionTitle, "更新…")
            XCTAssertEqual(row.secondaryActionTitle, secondary)
        }
        // Index order first, then delisted official, then local.
        XCTAssertEqual(byID["delisted-and-local"]?.rows.map(\.id), ["hello-http", "hello-http-legacy", "hello-http-dev"])
        XCTAssertEqual(byID["delisted-and-local"]?.rows.map(\.badge), [nil, "已下架", nil])
        XCTAssertEqual(byID["local-matches-index"]?.rows.map(\.id), [next.id, delisted.id, localMatchingIndex.id])
        XCTAssertEqual(byID["local-matches-index"]?.rows.last?.name, localMatchingIndex.name)
        XCTAssertEqual(byID["local-matches-index"]?.rows.last?.action, .remove)
        // An installed row shows the installed manifest's version, not the index's.
        XCTAssertEqual(byID["official"]?.rows.first?.detail, "版本 0.1.0 · 示例 HTTP 扩展")
        XCTAssertEqual(byID["official"]?.rows.map(\.action), [.remove, .install, .updateRequired])
        XCTAssertEqual(byID["official"]?.rows[1].detail, "版本 0.3.0", "no description: version only")
        XCTAssertEqual(byID["installing"]?.rows[1].actionTitle, "1.2 / 3.4 MB")
        let update = try XCTUnwrap(byID["update-available"]?.rows.first)
        XCTAssertEqual(update.detail, "版本 0.1.0 → 0.2.0")
        XCTAssertEqual(update.action, .update)
        XCTAssertEqual(update.actionTitle, "更新…")
        XCTAssertEqual(update.secondaryActionTitle, "移除")
        XCTAssertTrue(update.actionEnabled)
        let updating = try XCTUnwrap(byID["updating"]?.rows.first)
        XCTAssertEqual(updating.detail, update.detail)
        XCTAssertEqual(updating.actionTitle, "正在更新 1.2 / 3.4 MB")
        XCTAssertFalse(updating.isCancellingUpdate)
        for id in ["cancelling-update", "account-cancelling-trial"] {
            XCTAssertTrue(try XCTUnwrap(byID[id]?.rows.first).isCancellingUpdate)
        }
        XCTAssertNil(updating.secondaryActionTitle)
        XCTAssertFalse(updating.actionEnabled)
        XCTAssertEqual(byID["removing"]?.rows.first?.action, .removing)
        XCTAssertEqual(byID["removing-in-flight"]?.rows.first?.action, .removing)
        // A failed list keeps installed extensions removable, without calling them 已下架.
        XCTAssertEqual(byID["failed"]?.rows.map(\.action), [.remove, .remove])
        XCTAssertEqual(byID["failed"]?.rows.map(\.badge), [nil, nil])
        XCTAssertEqual(byID["failed"]?.retry, true)
        XCTAssertEqual(byID["library-unreadable"]?.status, "无法读取已安装的扩展")
        XCTAssertEqual(ExtensionsSheetSpec.failureReason(PluginStoreError.pluginInvalid), "签名无效")
        XCTAssertEqual(ExtensionsSheetSpec.failureReason(PluginStoreError.indexExpired), "列表已过期")
        XCTAssertEqual(ExtensionsSheetSpec.failureReason(PluginStoreError.indexRollback), "列表版本回退")
        XCTAssertEqual(ExtensionsSheetSpec.failureReason(PluginStoreError.indexStateCorrupt), "扩展列表状态损坏")
        XCTAssertEqual(ExtensionsSheetSpec.failureReason(URLError(.notConnectedToInternet)), "无法连接")
        XCTAssertEqual(ExtensionsSheetSpec.removeTitle("Hello HTTP"), "移除「Hello HTTP」？")
        XCTAssertEqual(ExtensionsSheetSpec.accountRemoveTitle(account: "工作环境", name: "Hello HTTP"), "从「工作环境」移除「Hello HTTP」？")
        XCTAssertEqual(ExtensionsSheetSpec.accountRemoveMessage, "此环境将停止并移除该扩展，其他环境不受影响。")
        XCTAssertEqual(ExtensionsSheetSpec.subtitle(accountName: "工作环境"), "安装到「工作环境」")
        XCTAssertEqual(ExtensionsSheetSpec.updateTitle("Hello HTTP"), "更新 Hello HTTP？")
        for running in [false, true] {
            for imported in [false, true] {
                let message = ExtensionsSheetSpec.updateMessage(versions: update.detail, running: running, replacingLocal: imported)
                XCTAssertTrue(message.hasPrefix(update.detail))
                XCTAssertTrue(message.contains("已安装此服务的环境都会使用新版"))
                XCTAssertTrue(message.contains("配置和本机接入设置会保留"))
                XCTAssertEqual(message.contains("重启"), running)
                XCTAssertEqual(message.contains("请求可能中断"), running)
                XCTAssertEqual(message.contains("自定义改动"), imported)
            }
        }
        let accountMixed = try XCTUnwrap(byID["account-mixed"])
        XCTAssertEqual(accountMixed.subtitle, "安装到「工作环境」")
        XCTAssertEqual(accountMixed.rows.map(\.action), [.update, .install, .install, .updateRequired, .remove, .install])
        XCTAssertEqual(accountMixed.rows.map(\.badge), [nil, nil, nil, nil, "已下架", nil])
        let accountRemoving = try XCTUnwrap(byID["account-removing"])
        XCTAssertEqual(accountRemoving.rows.first?.action, .removing)
        let accountUnreadableSpec = try XCTUnwrap(byID["account-settings-unreadable"])
        XCTAssertEqual(accountUnreadableSpec.rows.map(\.action), [.unsupported, .unsupported])
        XCTAssertTrue(accountUnreadableSpec.rows.allSatisfy { $0.detail == "此环境扩展设置无法读取" && $0.detailIsError })
        let accountDisallowedSpec = try XCTUnwrap(byID["account-disallowed"])
        XCTAssertEqual(accountDisallowedSpec.subtitle, "安装到「离线环境」")
        XCTAssertEqual(accountDisallowedSpec.rows.map(\.action), [
            .removeDisabled(ExtensionsSheetSpec.networkRequiredHelp),
            .installDisabled(ExtensionsSheetSpec.networkRequiredHelp),
            .installDisabled(ExtensionsSheetSpec.networkRequiredHelp),
            .updateRequired,
        ])
        XCTAssertEqual(accountDisallowedSpec.rows.first?.actionTitle, "移除")
        XCTAssertEqual(accountDisallowedSpec.rows.first?.actionHelp, ExtensionsSheetSpec.networkRequiredHelp)
        XCTAssertTrue(accountDisallowedSpec.rows.prefix(3).allSatisfy { $0.detail.contains("需要独立网络") && !$0.actionEnabled })
        XCTAssertEqual(byID["account-library-unreadable"]?.subtitle, "安装到「工作环境」")
        XCTAssertEqual(byID["account-library-unreadable"]?.status, "无法读取已安装的扩展")

        try assertSheetMatrix("extensions-sheet", title: "扩展 · 弹窗列表", rows: rows,
                              headers: ["状态", "副标题", "状态行", "状态行标红", "重试", "行（ID · 名称〔标记〕 · 第二行 · 按钮）"]) {
            [$0.id, $0.spec.subtitle ?? "—", $0.spec.status ?? "—", bit($0.spec.statusIsError), bit($0.spec.retry), extensionRows($0.spec.rows)]
        }
    }

    /// 概览「扩展」 card: the 20 rows of docs/contracts/plugin.md §8.3 in order, the library-level state, and
    /// the live projection for export (row 5, never row 6), operations, network modes and a stopped account.
    @MainActor func testExtensionsCardMatrix() throws {
        struct Row {
            let id: String
            let content: ExtensionsCardSpec.Content
            let spec: PluginRowSpec?
        }
        typealias F = PluginRowSpec.Facts
        let contract: [(String, F, Int)] = [
            ("removing", F(phase: .removing, enabled: true, toggleAllowed: false), 1),
            ("settings-unreadable", F(phase: .settingsUnreadable, enabled: false, toggleAllowed: false), 2),
            ("offline-or-pending", F(phase: .notAllowed, enabled: false, toggleAllowed: false), 3),
            ("host-direct", F(phase: .notAllowed, enabled: false, toggleAllowed: false, hostDirect: true), 4),
            ("exporting", F(phase: .paused, enabled: true, toggleAllowed: false, exportBanned: true,
                            gateReason: AccountTxn.Kind.exportBackup.status), 5),
            ("operation", F(phase: .running, enabled: true, toggleAllowed: false,
                            gateReason: AccountTxn.Kind.restart.status), 6),
            ("stopped", F(phase: .stopped, enabled: false, toggleAllowed: true), 7),
            ("vm-stopped", F(phase: .waitingVM, enabled: true, toggleAllowed: true), 8),
            ("vm-starting", F(phase: .starting, enabled: true, toggleAllowed: true, vmStarting: true), 9),
            ("restart-required", F(phase: .restartRequired, enabled: true, toggleAllowed: true), 10),
            ("store-unavailable", F(phase: .storeUnavailable, enabled: true, toggleAllowed: true), 11),
            ("guest-not-ready", F(phase: .starting, enabled: true, toggleAllowed: true), 12),
            ("unsupported", F(phase: .unsupported, enabled: true, toggleAllowed: false, guestReady: true), 13),
            ("network-paused", F(phase: .paused, enabled: true, toggleAllowed: true, guestReady: true), 14),
            ("connecting", F(phase: .starting, enabled: true, toggleAllowed: true, guestReady: true, connecting: true), 15),
            ("port-in-use", F(phase: .portInUse, enabled: true, toggleAllowed: true, guestReady: true), 16),
            ("failed", F(phase: .failed, enabled: true, toggleAllowed: true, guestReady: true,
                         failureCode: "artifact_mismatch"), 17),
            ("unavailable", F(phase: .unavailable, enabled: true, toggleAllowed: true, guestReady: true), 18),
            ("running", F(phase: .running, enabled: true, toggleAllowed: true, guestReady: true, port: 43125), 19),
            ("other", F(phase: .starting, enabled: true, toggleAllowed: true, guestReady: true), 20),
        ]
        let sampleEntry = try ExtensionsUXFixture.entry()
        var sampleLibrary = PluginLibrary()
        sampleLibrary.plugins = [sampleEntry]
        var otherSettings = AccountPluginSettings()
        otherSettings.plugins["other-http"] = .init(enabled: true)
        var rows: [Row] = [
            Row(id: "no-extensions", content: ExtensionsCardSpec.content(library: PluginLibrary(), settings: .missing), spec: nil),
            Row(id: "cached-no-key", content: ExtensionsCardSpec.content(library: sampleLibrary, settings: .missing), spec: nil),
            Row(id: "cached-other-key", content: ExtensionsCardSpec.content(library: sampleLibrary, settings: .available(otherSettings)), spec: nil),
            Row(id: "library-unreadable", content: ExtensionsCardSpec.content(library: nil, settings: .missing), spec: nil),
        ]
        XCTAssertEqual(rows.map(\.content), [.hidden, .hidden, .hidden, .unreadable])
        XCTAssertEqual(ExtensionsCardSpec.content(library: sampleLibrary, settings: .unreadable), .rows)
        var keyDisabled = AccountPluginSettings()
        keyDisabled.plugins[sampleEntry.id] = .init(enabled: false)
        XCTAssertEqual(ExtensionsCardSpec.content(library: sampleLibrary, settings: .available(keyDisabled)), .rows)
        var removingLibrary = sampleLibrary
        removingLibrary.plugins[0].state = .removing
        XCTAssertEqual(ExtensionsCardSpec.content(library: removingLibrary, settings: .missing), .hidden,
                       "removing entries also follow account key presence")
        XCTAssertEqual(ExtensionsCardSpec.content(library: removingLibrary, settings: .available(keyDisabled)), .rows)
        XCTAssertEqual(ExtensionsCardSpec.content(installedCount: 1), .rows)
        for (id, facts, expected) in contract {
            let spec = PluginRowSpec.derive(facts, name: "Hello HTTP")
            XCTAssertEqual(spec.row, expected, id)
            rows.append(Row(id: "\(expected)-\(id)", content: .rows, spec: spec))
        }
        XCTAssertEqual(Set(contract.map(\.2)), Set(1...20), "every contract row is covered")
        let specs = rows.compactMap(\.spec)
        let byRow = Dictionary(uniqueKeysWithValues: specs.map { ($0.row, $0) })
        rows.insert(Row(id: "settings-unreadable-with-library",
                        content: ExtensionsCardSpec.content(library: sampleLibrary, settings: .unreadable),
                        spec: PluginRowSpec.derive(F(phase: .settingsUnreadable, enabled: false, toggleAllowed: false),
                                                   name: sampleEntry.name)), at: 3)
        // Rows 3/4: offline, pending proxy and 本机网络 are off and disabled.
        for n in [2, 3, 4] { XCTAssertEqual([byRow[n]?.toggleOn, byRow[n]?.toggleEnabled], [false, false], "row \(n)") }
        // Rows 1, 5, 6 keep the current intent and disable the switch.
        for n in [1, 5, 6] { XCTAssertEqual([byRow[n]?.toggleOn, byRow[n]?.toggleEnabled], [true, false], "row \(n)") }
        XCTAssertEqual(byRow[6]?.text, AccountTxn.Kind.restart.status, "the overview's shared gate reason")
        let unsupportedDuringOperation = PluginRowSpec.derive(F(phase: .unsupported, enabled: true, toggleAllowed: false,
                                                                gateReason: AccountTxn.Kind.restart.status), name: "Hello HTTP")
        XCTAssertEqual(unsupportedDuringOperation.row, 6, "an operation takes priority over an earlier unsupported state")
        XCTAssertEqual(byRow[14]?.text, AccountPhase.pausedDisconnected.label, "a network pause is not 未启动")
        XCTAssertEqual(byRow[14]?.toggleOn, true)
        XCTAssertEqual(byRow[13]?.toggleEnabled, false)
        XCTAssertNil(byRow[13]?.remedy)
        let upgradeableUnsupported = PluginRowSpec.derive(
            F(phase: .unsupported, enabled: true, toggleAllowed: false, guestReady: true, canAutoUpgrade: true),
            name: "Hello HTTP"
        )
        XCTAssertEqual(upgradeableUnsupported.row, 13)
        XCTAssertEqual(upgradeableUnsupported.text, "重启更新后可用")
        XCTAssertEqual(upgradeableUnsupported.remedy, .upgrade)
        rows.append(Row(id: "unsupported-upgradeable", content: .rows, spec: upgradeableUnsupported))
        XCTAssertEqual(byRow[3]?.remedy, .bind)
        XCTAssertEqual(byRow[4]?.remedy, .bind)
        XCTAssertEqual(byRow[10]?.remedy, .restart)
        XCTAssertNil(byRow[17]?.remedy)
        let retry = PluginRowSpec.derive(F(phase: .failed, enabled: true, toggleAllowed: true,
                                          failureCode: "spawn_failed"), name: "Hello HTTP")
        XCTAssertEqual(retry.remedy, .retry)
        rows.append(Row(id: "failed-retry", content: .rows, spec: retry))
        XCTAssertEqual(byRow[17]?.text, "扩展文件校验失败")
        for n in [2, 11, 16, 17] { XCTAssertEqual(byRow[n]?.red, true, "row \(n) is red") }
        XCTAssertEqual(byRow[19]?.address, "127.0.0.1:43125")
        XCTAssertEqual(byRow[19]?.text, "运行中")
        XCTAssertEqual(specs.filter { $0.address != nil }.map(\.row), [19], "only a running row can copy the address")
        XCTAssertEqual(byRow[19]?.menu, [.copyAddress, .copyToken])
        XCTAssertNil(byRow[19]?.hostCheckbox, "an ineligible extension still offers copy actions while running")
        XCTAssertEqual(ExtensionsCardSpec.manageTitle, "管理…")
        XCTAssertEqual(ExtensionRowMetrics.iconSlot, 32)
        XCTAssertEqual(ExtensionRowMetrics.iconSpacing, 12)
        XCTAssertEqual(ExtensionRowMetrics.textLeading, 44)
        XCTAssertEqual(ExtensionRowMetrics.tileSize(for: ExtensionRowMetrics.iconSlot), 26)
        XCTAssertEqual(ExtensionRowMetrics.cornerRadius(forTile: 26), 6)

        typealias Checkbox = PluginRowSpec.HostCheckbox
        let hostCases: [(String, F, Checkbox?, [PluginRowSpec.MenuItem])] = [
            ("host-switch-off", F(phase: .stopped, enabled: false, toggleAllowed: true, hostEligible: true, otherActiveAccount: "工作环境"),
             nil, []),
            ("host-use-vm-stopped", F(phase: .waitingVM, enabled: true, toggleAllowed: true, hostEligible: true),
             .init(isOn: false, disabledReason: "请先打开环境", status: "请先打开环境"), []),
            ("host-active-vm-stopped", F(phase: .waitingVM, enabled: true, toggleAllowed: true, hostEligible: true,
                                         ownership: .verified, runtimeAvailability: .stopped, hasRestoreRecord: true),
             .init(isOn: true, status: "暂不可用"), []),
            ("host-active-manifest-unavailable", F(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                                   ownership: .verified, runtimeAvailability: .stopped, hasRestoreRecord: true),
             .init(isOn: true, status: "暂不可用"), []),
            ("host-use-running", F(phase: .running, enabled: true, toggleAllowed: true, port: 43125, hostEligible: true),
             .init(isOn: false), [.copyAddress, .copyToken]),
            ("host-active-running", F(phase: .running, enabled: true, toggleAllowed: true, port: 43125,
                                      hostEligible: true, ownership: .verified, runtimeAvailability: .forwarding, hasRestoreRecord: true),
             .init(isOn: true, status: "已接入"), [.copyAddress, .copyToken]),
            ("host-active-elsewhere", F(phase: .running, enabled: true, toggleAllowed: true, port: 43125,
                                        hostEligible: true, otherActiveAccount: "工作环境"),
             .init(isOn: false, otherAccountLabel: "已接入「工作环境」"), [.copyAddress, .copyToken]),
            ("host-gated", F(phase: .waitingVM, enabled: true, toggleAllowed: false,
                             gateReason: AccountTxn.Kind.restart.status, hostEligible: true, otherActiveAccount: "工作环境"),
             .init(isOn: false, disabledReason: AccountTxn.Kind.restart.status, status: "暂不可用"), []),
        ]
        for (id, facts, checkbox, menu) in hostCases {
            let spec = PluginRowSpec.derive(facts, name: "Hello HTTP")
            XCTAssertEqual(spec.hostCheckbox, checkbox, id)
            XCTAssertEqual(spec.menu, menu, id)
            rows.append(Row(id: id, content: .rows, spec: spec))
        }

        let unavailable: [(PluginRuntimeAvailability, String)] = [
            (.starting, "正在启动"), (.stopping, "正在停止"), (.paused, "已暂停"),
            (.portInUse, "端口被占用"), (.failed, "启动失败"),
        ]
        for (runtime, reason) in unavailable {
            // Even a retained running phase is not proof of current forwarding.
            let spec = PluginRowSpec.derive(F(phase: .running, enabled: true, toggleAllowed: false,
                                              ownership: .verified, runtimeAvailability: runtime, hasRestoreRecord: true),
                                            name: "Hello HTTP")
            let checkbox = try XCTUnwrap(spec.hostCheckbox)
            XCTAssertTrue(checkbox.isOn && checkbox.isEnabled && spec.hasRestoreRecord)
            XCTAssertEqual(checkbox.status, "暂不可用", reason)
            rows.append(Row(id: "host-configured-\(runtime.rawValue)", content: .rows, spec: spec))
        }
        let recovery: [(HostOwnership, String, Checkbox.Recovery)] = [
            (.partial, "需要处理", .check),
            (.drifted, "需要处理", .disconnect),
            (.missing, "需要处理", .disconnect),
            (.restorePending, "需要处理", .restore),
            (.unknown, "需要处理", .retry),
        ]
        let loading = PluginRowSpec.derive(F(phase: .running, enabled: true, toggleAllowed: true,
                                              hostEligible: true, ownership: nil, runtimeAvailability: .forwarding),
                                            name: "Hello HTTP")
        XCTAssertEqual(loading.hostCheckbox, .init(isOn: false, disabledReason: "暂不可用", status: "暂不可用"))
        rows.append(Row(id: "host-reading", content: .rows, spec: loading))
        let unreadable = PluginRowSpec.derive(F(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                                ownership: .unknown, hasRestoreRecord: true), name: "Hello HTTP")
        XCTAssertEqual(unreadable.hostCheckbox?.recovery, .retry)
        XCTAssertTrue(unreadable.hasRestoreRecord)
        rows.append(Row(id: "host-unknown-recorded", content: .rows, spec: unreadable))
        let interrupted = PluginRowSpec.derive(F(phase: .waitingVM, enabled: true, toggleAllowed: true,
                                                 hostEligible: true, ownership: .restorePending), name: "Hello HTTP")
        XCTAssertEqual(interrupted.hostCheckbox?.recovery, .guide)
        XCTAssertEqual(interrupted.hostCheckbox?.guidance?.action, .copyCommand)
        XCTAssertFalse(interrupted.hasRestoreRecord)
        rows.append(Row(id: "host-interrupted-first-use", content: .rows, spec: interrupted))
        for (ownership, status, action) in recovery {
            let spec = PluginRowSpec.derive(F(phase: .waitingVM, enabled: true, toggleAllowed: true, hostEligible: true,
                                              ownership: ownership, hasRestoreRecord: ownership != .unknown), name: "Hello HTTP")
            let checkbox = try XCTUnwrap(spec.hostCheckbox)
            XCTAssertFalse(checkbox.isOn || checkbox.isEnabled)
            XCTAssertEqual(checkbox.recovery, action)
            if action == .check {
                XCTAssertEqual(checkbox.guidance?.action, .openSettings)
            } else if action == .guide {
                XCTAssertEqual(checkbox.guidance?.action, .copyCommand)
            } else {
                XCTAssertNil(checkbox.guidance)
            }
            XCTAssertTrue(checkbox.accessibilityLabel.contains(status))
            XCTAssertEqual(spec.hasRestoreRecord, ownership != .unknown)
            rows.append(Row(id: "host-\(ownership.rawValue)", content: .rows, spec: spec))
        }

        // The live projection, from a real account runtime.
        let root = URL(fileURLWithPath: "/tmp/cch-ext-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        try store.prepareDirectories()
        let entry = try ExtensionsUXFixture.entry()
        let artifact = try ExtensionsUXFixture.installHostManifest(for: entry, in: store.paths)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        var library = PluginLibrary()
        library.plugins = [entry]
        store.pluginLibrary = library
        let id = AccountID("ext")!
        func runtime(_ mode: NetworkMode, _ proxy: AccountConfig.Proxy?, name: String = "ext") throws -> AccountRuntime {
            let config = AccountConfig(id: AccountID(name)!, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                                       cpus: 2, memoryMiB: 2048, network: mode, proxy: proxy, machineIdB64: "AAAA")
            try store.save(config)
            return AccountRuntime(config: config, store: store)
        }
        let bound = AccountConfig.Proxy(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                                        keychainRef: AccountConfig.keychainRef(for: id))
        func live(_ rt: AccountRuntime) -> PluginRowSpec {
            .derive(ExtensionsCard.facts(entry, rt: rt), name: entry.name)
        }
        let fixed = try runtime(.fixedNode, bound)
        XCTAssertEqual(live(fixed).row, 7, "a stopped account with the intent off reads 未启动")
        XCTAssertNil(live(fixed).hostCheckbox)
        let other = PluginHostActivation.Reference(account: AccountID("cc02")!, accountInstanceUUID: UUID(),
                                                   pluginID: entry.id, tokenVersion: 1)
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let activation = PluginHostActivation(paths: store.paths, home: home)
        let endpoint = PluginHostActivation.Endpoint(port: 43125, token: UUID().uuidString)
        try activation.use(other, endpoint: endpoint, lookup: { _ in endpoint })
        let verified = activation.snapshot { _ in endpoint }
        XCTAssertEqual(ExtensionsCard.facts(entry, rt: fixed, activation: verified,
                                            activeAccountName: "另一环境").otherActiveAccount, "另一环境")
        try FileManager.default.removeItem(at: XCTUnwrap(activation.watchedSettingsFile))
        let missing = activation.snapshot { _ in endpoint }
        XCTAssertNil(ExtensionsCard.facts(entry, rt: fixed, activation: missing).otherActiveAccount)
        let export = try XCTUnwrap(fixed.beginOperation(.exportBackup))
        let exporting = live(fixed)
        XCTAssertEqual(exporting.row, 5, "export holds the start ban: row 5, not the generic row 6")
        XCTAssertEqual(exporting.text, "正在导出备份")
        XCTAssertFalse(exporting.toggleEnabled)
        fixed.finishOperation(export)
        let restart = try XCTUnwrap(fixed.beginOperation(.restart))
        let restarting = live(fixed)
        XCTAssertEqual(restarting.row, 6)
        XCTAssertEqual(restarting.text, AccountTxn.Kind.restart.status)
        fixed.finishOperation(restart)
        var liveRows: [(String, PluginRowSpec)] = [("live-fixed-stopped", live(fixed)), ("live-fixed-exporting", exporting),
                                                   ("live-fixed-restarting", restarting)]
        for (name, mode, proxy, expected) in [("live-offline", NetworkMode.offline, nil as AccountConfig.Proxy?, 3),
                                              ("live-pending", .fixedNode, .pendingBinding(for: AccountID("pending")!), 3),
                                              ("live-host-direct", .hostDirect, nil, 4)] {
            let account = name == "live-pending" ? "pending" : (mode == .offline ? "offline" : "direct")
            let spec = live(try runtime(mode, proxy, name: account))
            XCTAssertEqual(spec.row, expected, name)
            liveRows.append((name, spec))
        }
        rows += liveRows.map { Row(id: $0.0, content: .rows, spec: $0.1) }

        try assertSheetMatrix("extensions-card", title: "概览 · 扩展卡片", rows: rows,
                              headers: ["状态", "卡片", "契约行", "阶段", "中间区", "标红", "悬停", "补救", "运行开关", "宿主接入复选框", "恢复记录", "地址", "更多操作"]) { row in
            guard let spec = row.spec else {
                return [row.id, row.content.rawValue, "—", "—",
                        row.content == .unreadable ? ExtensionsCardSpec.libraryUnreadable : "（不显示）", "—", "—", "—", "—", "—", "—", "—", "—"]
            }
            let toggle = (spec.toggleOn ? "开" : "关") + (spec.toggleEnabled ? "" : "、禁用")
            let menu = spec.menu.map(\.rawValue).joined(separator: "、")
            var host = "—"
            if let checkbox = spec.hostCheckbox {
                host = checkbox.isOn ? "已勾选" : "未勾选"
                if !checkbox.isOn && checkbox.isEnabled {
                    host += " · \(checkbox.actionTitle) · \(PluginRowSpec.HostCheckbox.testNotice)"
                }
                if let reason = checkbox.disabledReason { host += reason == checkbox.status ? "、禁用" : "、禁用（\(reason)）" }
                if let other = checkbox.otherAccountLabel { host += " · \(other)" }
                if let status = checkbox.status { host += " · \(status)" }
                if let action = checkbox.recovery { host += " · \(action.rawValue)" }
                if let guidance = checkbox.guidance { host += " · \(guidance.text)〔\(guidance.actionTitle)〕" }
            }
            return [row.id, row.content.rawValue, "\(spec.row)", spec.state, spec.text, bit(spec.red), spec.help ?? "—",
                    spec.remedy?.rawValue ?? "—", toggle, host, bit(spec.hasRestoreRecord), spec.address ?? "—", menu.isEmpty ? "—" : menu]
        }
    }

    func testHostConnectConfirmationMatrix() throws {
        struct Row {
            let id: String
            let spec: HostConnectConfirmationSpec
        }
        let address = "http://127.0.0.1:3425"
        let row = Row(id: "connection", spec: .init(pluginName: "Hello HTTP", currentAddress: address, accountDisplayName: "工作环境"))
        XCTAssertEqual(row.spec.title, "本机 Claude Code 接入 Hello HTTP？")
        XCTAssertEqual(row.spec.accountLabel, "目标环境：工作环境")
        XCTAssertEqual(row.spec.currentConnectionLabel, "当前连接")
        XCTAssertEqual(row.spec.currentAddress, address)
        XCTAssertEqual(row.spec.cancelTitle, "取消")
        XCTAssertEqual(row.spec.confirmTitle, "测试并接入")
        XCTAssertEqual(row.spec.message, "新会话将使用环境「工作环境」的 Hello HTTP。测试会发一条短消息，可能计费。通过后备份原设置，断开后恢复。")
        XCTAssertTrue(HostConnectConfirmationSpec.feedback(switchedFrom: nil, backedUp: false) == ("已接入本机 Claude Code", 1.5))
        XCTAssertTrue(HostConnectConfirmationSpec.feedback(switchedFrom: nil, backedUp: true) == ("已接入，原设置已备份", 3))
        XCTAssertTrue(HostConnectConfirmationSpec.feedback(switchedFrom: "cc02", backedUp: true) == ("已从 cc02 切换接入", 1.5))
        XCTAssertEqual(HostConnectConfirmationSpec.feedback(switchedFrom: nil, backedUp: true,
                                                            modelAction: .preserved).message, "已接入，原设置已备份，保留本机模型")
        XCTAssertEqual(HostConnectConfirmationSpec.feedback(switchedFrom: "other", backedUp: false,
                                                            modelAction: .initialized).message, "已切换接入，可用 /model 改选")
        try assertSheetMatrix("host-connect-confirmation", title: "本机 Claude Code 接入确认", rows: [row],
                              headers: ["状态", "标题", "当前连接", "目标环境", "说明", "按钮"]) { row in
            let spec = row.spec
            return [row.id, spec.title, spec.currentAddress, spec.accountLabel, spec.message, spec.cancelTitle + "、" + spec.confirmTitle]
        }
    }

    @MainActor func testOverviewFolderIdentityMatrix() async throws {
        struct Row {
            let state: String
            let badge: String
            let action: String
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("project")
        let store = AccountStore(paths: CCHPaths(root: root.appendingPathComponent("data")))
        try store.prepareDirectories()
        let fm = FileManager.default
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        let folder = FolderPolicy.makeFolder(try FolderPolicy.inspect(project.path), existing: [], readOnly: true)
        let cfg = AccountConfig(id: AccountID("folders")!, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil,
                                sharedFolders: [folder], machineIdB64: "AAAA")
        let rt = AccountRuntime(config: cfg, store: store)
        var rows: [Row] = []
        func record(_ state: String) async {
            await rt.refreshFolderIdentities()
            let status = rt.folderUnavailable(folder)
            rows.append(Row(state: state, badge: FolderRow.unavailableBadge(for: status)?.label ?? "—",
                            action: status?.reauthorizationTitle ?? "—"))
        }
        await record("原文件夹")
        try fm.moveItem(at: project, to: root.appendingPathComponent("old"))
        await record("原位置为空")
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        await record("原位置同名重建")
        try fm.removeItem(at: project)
        try fm.moveItem(at: root.appendingPathComponent("old"), to: project)
        await record("原文件夹移回")
        try assertSheetMatrix("overview-folders", title: "概览 · 文件夹访问", rows: rows,
                              headers: ["回到概览时", "状态", "行内授权按钮"]) { [$0.state, $0.badge, $0.action] }
    }

    /// 概览's 网络 card: the button and the wizard it opens for every network state.
    @MainActor func testOverviewActionsMatrix() throws {
        struct Row {
            let id: String
            let mode: NetworkMode
            let action: OverviewSpec.NetworkAction
            let wizardFlavor: String
            let wizardTitle: String
            let claudeCard: String
            let stoppedPage: String
        }
        let root = URL(fileURLWithPath: "/tmp/cch-ovw-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(paths: CCHPaths(root: root))
        try store.prepareDirectories()
        let id = AccountID("overview")!
        func config(_ mode: NetworkMode, _ proxy: AccountConfig.Proxy?) -> AccountConfig {
            AccountConfig(id: id, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                          cpus: 2, memoryMiB: 2048, network: mode, proxy: proxy, machineIdB64: "AAAA")
        }
        let bound = AccountConfig.Proxy(mode: "single", proto: "socks5", endpointLabel: "192.0.2.10:1080",
                                        keychainRef: AccountConfig.keychainRef(for: id))
        let cases: [(String, AccountConfig)] = [
            ("offline", config(.offline, nil)), ("hostDirect", config(.hostDirect, nil)),
            ("pendingFixedNode-no-proxy", config(.fixedNode, nil)),
            ("pendingFixedNode-restored", config(.fixedNode, .pendingBinding(for: id))),
            ("fixedNode", config(.fixedNode, bound)),
        ]
        let rows = cases.map { name, config -> Row in
            let runtime = AccountRuntime(config: config, store: store)
            let needsBinding = NodeWizard.needsBinding(runtime)
            let flavor = NodeWizard.flavor(for: config.network, needsBinding: needsBinding)
            let title = NodeSheetSpec.derive(.init(flavor: flavor, netMode: .fixedNode, phase: .edit)).title
            return Row(id: name, mode: config.network, action: OverviewSpec.networkAction(mode: config.network, needsBinding: needsBinding),
                       wizardFlavor: "\(flavor)", wizardTitle: title,
                       claudeCard: { spec in spec.login ? (spec.loginActionTitle ?? ClaudeCardSpec.loginTitle) : spec.text }(
                           ClaudeCardSpec.derive(status: nil, vmState: .stopped, mode: config.network,
                                                 needsBinding: needsBinding, loadError: nil)),
                       stoppedPage: "\(StoppedPage.title(needsBinding: needsBinding)) · \(StoppedPage.button(needsBinding: needsBinding))")
        }
        for row in rows {
            // §9: wherever a network is still missing the button reads 绑定网络 and opens 绑定独立网络.
            let binds = row.id != "fixedNode"
            XCTAssertEqual(row.action.title, binds ? "绑定网络" : "更换出口网络", row.id)
            XCTAssertEqual(row.wizardTitle, binds ? "绑定独立网络" : "更换网络", row.id)
            XCTAssertEqual(row.action.primary, row.id.hasPrefix("pendingFixedNode"), row.id)
            // A pending fixed-network account cannot start or log in: every page points at 绑定网络 instead.
            let pending = row.id.hasPrefix("pendingFixedNode")
            XCTAssertEqual(row.stoppedPage, pending ? "待绑定网络 · 绑定网络" : "环境已关机 · 启动", row.id)
            XCTAssertEqual(row.claudeCard == ClaudeCardSpec.startAndLoginTitle, !(pending || row.mode == .offline), row.id)
            // 未联网 is said once, on the 网络 card.
            XCTAssertFalse(row.claudeCard.contains("未联网"), row.id)
        }
        try assertSheetMatrix("overview-actions", title: "概览 · 网络卡片按钮", rows: rows,
                              headers: ["状态", "网络模式", "按钮", "主按钮", "向导", "向导标题", "Claude 卡片提示"]) {
            [$0.id, $0.mode.rawValue, $0.action.title, bit($0.action.primary), $0.wizardFlavor, $0.wizardTitle, $0.claudeCard]
        }
    }

    func testOverviewMaintenanceMatrix() throws {
        let rows = [
            ("磁盘不符，可授权", OverviewSpec.systemUpdateNote(.diskMismatch, canGrant: true)),
            ("磁盘不符，无授权入口", OverviewSpec.systemUpdateNote(.diskMismatch)),
            ("登记不可读", OverviewSpec.systemUpdateNote(.unreadable)),
            ("桌面操作未完成", OverviewSpec.systemUpdateNote(.pending)),
            ("系统文件变更", OverviewSpec.systemUpdateNote(.modified)),
            ("系统组件缺 Mac 空间", OverviewSpec.systemUpdateNote(.macSpace)),
            ("系统组件缺环境空间", OverviewSpec.systemUpdateNote(.guestSpace)),
            ("系统组件下载失败", OverviewSpec.systemUpdateNote(.download)),
            ("系统组件准备失败", OverviewSpec.systemUpdateNote(.preparation)),
            ("系统组件安装失败", OverviewSpec.systemUpdateNote(.installation)),
            ("浏览器检查未通过", OverviewSpec.browserUpdateNote(.blocked)),
            ("浏览器缺 Mac 空间", OverviewSpec.browserUpdateNote(.macSpace)),
            ("浏览器缺环境空间", OverviewSpec.browserUpdateNote(.guestSpace)),
            ("浏览器准备失败", OverviewSpec.browserUpdateNote(.preparation)),
            ("浏览器安装失败", OverviewSpec.browserUpdateNote(.installation)),
        ]
        for (state, note) in rows {
            XCTAssertTrue(note.hasPrefix("系统组件未更新") || note.hasPrefix("浏览器未更新"), state)
            XCTAssertLessThanOrEqual(note.split(separator: "。").count, 2, state)
        }
        try assertSheetMatrix("overview-maintenance", title: "概览 · 更新提示", rows: rows, headers: ["状态", "提示"]) {
            [$0.0, $0.1]
        }
    }

    /// 概览's space note (#614): two amounts and which side to clean, only while it helps.
    func testOverviewSpaceMatrix() throws {
        struct Row { let id: String; let note: String? }
        let low: UInt64 = 858_993_459, plenty: UInt64 = 80 << 30, cap = AccountDesktopApps.guestFreeReadingLimit
        func row(_ id: String, _ guest: UInt64?, _ issue: OverviewSpec.GuestSpaceIssue?, _ mac: UInt64?, _ macLow: Bool) -> Row {
            Row(id: id, note: OverviewSpec.spaceNote(guestFree: guest, issue: issue, macFree: mac, macLow: macLow))
        }
        let rows = [
            row("充足", cap, nil, plenty, false),
            row("环境不足", low, .space, plenty, false),
            row("环境内可用文件数不足", 20 << 30, .files, plenty, false),
            row("环境升级因空间不足停止", nil, .afterUpgradeFailure, plenty, false),
            row("Mac 不足", cap, nil, 3 << 30, true),
            row("两边都不足", low, .space, 3 << 30, true),
            row("环境读不到", nil, .unreadable, plenty, false),
            row("Mac 读不到", 20 << 30, nil, nil, false),
            row("环境不足，Mac 读不到", low, .space, nil, false),
            row("已关机，Mac 充足", nil, nil, plenty, false),
            row("已关机，Mac 不足", nil, nil, 3 << 30, true),
        ]
        XCTAssertEqual(rows.filter { $0.note == nil }.map(\.id), ["充足", "已关机，Mac 充足"])
        try assertSheetMatrix("overview-space", title: "概览 · 空间提示", rows: rows, headers: ["状态", "提示"]) {
            [$0.id, $0.note?.replacingOccurrences(of: "\n", with: "<br>") ?? "不显示"]
        }
    }

    /// 概览「Claude 账号」card (docs/ux/README.md「概览 Claude 卡片」, Issues #161 / #169): Claude Code wins, a
    /// browser session (with its email and plan when guestd could verify them) shows only while running, and
    /// neither a stopped nor an offline account loses its gate.
    func testClaudeCardMatrix() throws {
        struct Row {
            let id: String
            let gate: String
            let vmState: String
            let loggedIn: String
            let browserLoggedIn: String
            let header: String
            let text: String
            let badge: String
            let login: Bool
        }
        let alice = "alice@example.invalid"
        let statuses: [(String, ClaudeStatus?)] = [
            ("nil", nil),
            ("cc", ClaudeStatus(loggedIn: true, email: "user@example.invalid", plan: "Max 5x")),
            // Browser fields never surface beside a Claude Code login.
            ("cc+browser", ClaudeStatus(loggedIn: true, email: "user@example.invalid", plan: "Max 5x",
                                        browserLoggedIn: true, browserEmail: alice, browserPlan: "Pro")),
            ("browser", ClaudeStatus(loggedIn: false, browserLoggedIn: true)),
            ("browser-email-max", ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: alice, browserPlan: "Max")),
            ("browser-email-free", ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: alice, browserPlan: "Free")),
            ("browser-email", ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserEmail: alice)),
            ("browser-plan", ClaudeStatus(loggedIn: false, browserLoggedIn: true, browserPlan: "Team")),
            // A dead browser session's leftovers are never shown.
            ("browser-off", ClaudeStatus(loggedIn: false, browserLoggedIn: false, browserEmail: alice, browserPlan: "Max")),
            ("none", ClaudeStatus(loggedIn: false)),
            ("unknown", ClaudeStatus(loggedIn: nil)),
            ("token", ClaudeStatus(loggedIn: true)),
            ("cache", ClaudeStatus(loggedIn: true, email: "user@example.invalid", plan: "Pro", usageCache: [
                try XCTUnwrap(ClaudeStatus.Window(period: .fiveHour, percent: 26,
                                                  reset: Date().addingTimeInterval(3600), now: Date())),
            ])),
        ]
        let gates: [(String, NetworkMode, Bool)] = [
            ("fixedNode", .fixedNode, false), ("hostDirect", .hostDirect, false),
            ("offline", .offline, false), ("pendingFixedNode", .fixedNode, true),
        ]
        let states: [(String, AccountRuntime.VMState)] = [
            ("stopped", .stopped), ("starting", .starting), ("running", .running), ("stopping", .stopping),
        ]
        let transitions: [(String, PowerControlSpec)] = [
            ("starting", .init(vmState: .starting)), ("waiting-for-guest", .init(vmState: .running, awaitingGuest: true)),
            ("stopping", .init(vmState: .stopping)), ("stop-timeout", .init(vmState: .stopping, stopFailed: true)),
        ]
        var rows: [Row] = []
        for (gate, mode, needsBinding) in gates {
            for (state, vmState) in states {
                for (name, status) in statuses {
                    let spec = ClaudeCardSpec.derive(status: status, vmState: vmState, mode: mode,
                                                     needsBinding: needsBinding, loadError: nil)
                    rows.append(Row(id: "\(gate)-\(state)-\(name)", gate: gate, vmState: state,
                                    loggedIn: status?.login.map { $0 ? "1" : "0" } ?? "—",
                                    browserLoggedIn: status.map { $0.browserLoggedIn ? "1" : "0" } ?? "—",
                                    header: spec.header ?? "—", text: spec.text, badge: spec.badge ?? "—",
                                    login: spec.login))
                    let gated = mode == .offline || needsBinding
                    if gated {
                        XCTAssertEqual(spec, .init(body: .note(ClaudeCardSpec.offlineHint), login: false))
                    } else if vmState == .running && status?.loggedIn == true {
                        XCTAssertEqual(spec, .init(body: .account, missingIdentity: name == "token",
                                                   showsUsage: name == "cache", login: false))
                    } else if vmState == .stopped {
                        // A cached browser session must never hide the button that boots a stopped account.
                        XCTAssertEqual(spec, .init(body: .note(ClaudeCardSpec.stopped), login: true, loginActionTitle: ClaudeCardSpec.startAndLoginTitle))
                    }
                    XCTAssertEqual(spec.body == .browserSession,
                                   !gated && vmState == .running && status?.loggedIn == false && status?.browserLoggedIn == true)
                    if spec.body == .browserSession, let status {
                        XCTAssertFalse(spec.login)
                        XCTAssertEqual(spec.text, status.browserEmail ?? ClaudeCardSpec.browserSession)
                        XCTAssertEqual(spec.header, status.browserEmail == nil ? nil : ClaudeCardSpec.browserSession)
                        XCTAssertEqual(spec.badge, status.browserPlan)
                    } else {
                        XCTAssertNil(spec.header)
                        XCTAssertNil(spec.badge)
                        XCTAssertFalse(spec.text.contains(alice))
                    }
                }
            }
        }
        // While the power changes no cached login shows, and the card says what the switch says.
        for (gate, mode, needsBinding) in gates {
            for (state, power) in transitions {
                for (name, status) in statuses {
                    let spec = ClaudeCardSpec.derive(status: status, vmState: power.vmState, mode: mode, needsBinding: needsBinding,
                                                     loadError: "读取失败", awaitingGuest: power.awaitingGuest, stopFailed: power.stopFailed)
                    let text = mode == .offline || needsBinding ? ClaudeCardSpec.offlineHint
                        : power.stopFailed ? "关机未完成，请重启 cchouse" : power.accessibilityValue
                    XCTAssertEqual(spec, .init(body: .note(text), login: false), "\(gate)-\(state)-\(name)")
                    if name == "nil", power.awaitingGuest || power.stopFailed {
                        rows.append(Row(id: "\(gate)-\(state)-nil", gate: gate, vmState: state, loggedIn: "—", browserLoggedIn: "—",
                                        header: "—", text: spec.text, badge: "—", login: spec.login))
                    }
                }
            }
        }
        let fixed = { (status: ClaudeStatus?, error: String?) in
            ClaudeCardSpec.derive(status: status, vmState: .running, mode: .fixedNode, needsBinding: false, loadError: error)
        }
        XCTAssertEqual(fixed(ClaudeStatus(loggedIn: nil), nil), .init(body: .note(ClaudeCardSpec.unknown), login: false))
        XCTAssertEqual(fixed(nil, nil), .init(body: .note("正在读取…"), login: false))
        XCTAssertEqual(fixed(nil, "读取失败"), .init(body: .note("读取失败"), login: false))
        XCTAssertEqual(fixed(statuses[3].1, nil), .init(body: .browserSession, login: false))
        XCTAssertEqual(fixed(statuses[4].1, nil), .init(body: .browserSession, login: false,
                                                        browserEmail: alice, browserPlan: "Max"))
        XCTAssertEqual(fixed(statuses[8].1, nil), .init(body: .note("未登录"), login: true, loginActionTitle: ClaudeCardSpec.loginTitle))
        XCTAssertEqual(fixed(statuses[9].1, nil), .init(body: .note("未登录"), login: true, loginActionTitle: ClaudeCardSpec.loginTitle))
        try assertSheetMatrix("claude-card", title: "概览 · Claude 卡片", rows: rows,
                              headers: ["状态", "门控", "虚拟机", "CC 登录", "浏览器登录", "右上角", "卡片主体", "档位胶囊",
                                        "登录按钮"]) {
            [$0.id, $0.gate, $0.vmState, $0.loggedIn, $0.browserLoggedIn, $0.header, $0.text, $0.badge, bit($0.login)]
        }
    }

    /// One word per thing across the sidebar, toolbar, banners, scrims, menus and alerts (docs/ux/README.md §9).
    func testTerminologyMatrix() throws {
        struct Row {
            let concept: String
            let surface: String
            let text: String
        }
        let paused = AccountPhase.pausedDisconnected.label
        let rows = [
            Row(concept: "本地隔离容器", surface: "欢迎页 / 新建向导", text: OnboardingSpec.newAccountTitle),
            Row(concept: "底座虚拟机镜像", surface: "桌面应用更新提示", text: DesktopAppUX.baseUpdating),
            Row(concept: "备份加密用的字串", surface: "导出备份", text: ExportSheetSpec.uploadingNote),
            Row(concept: "在线分享的加密备份", surface: "导出备份", text: ExportSheetSpec.derive(phase: .form, mode: .offline, needsBinding: false, lifecycleRefusal: nil, stopping: false).extraTitle ?? "—"),
            Row(concept: "环境的出口设置", surface: "概览控件", text: OverviewSpec.Control.network.rawValue),
            Row(concept: "环境网络断开", surface: "侧栏 / 环境菜单 / 菜单栏", text: paused),
            Row(concept: "环境网络断开", surface: "浏览器遮罩", text: paused),
            Row(concept: "环境网络断开", surface: "网络卡", text: NetworkNotice.reconnecting.subtitle),
            Row(concept: "环境网络断开", surface: "工作区细条", text: NetworkNotice.reconnecting.lineTitle + " · " + paused),
            Row(concept: "环境关机", surface: "环境菜单 / 侧栏右键", text: PowerControlSpec.title(.running)),
            Row(concept: "环境关机", surface: "确认框", text: AppModel.ActiveTerminalAction.shutdown.rawValue),
            Row(concept: "环境已关机", surface: "浏览器 / 终端 / 桌面工作区", text: StoppedPage.title),
            Row(concept: "给环境绑定网络", surface: "概览网络卡片", text: OverviewSpec.networkAction(mode: .offline, needsBinding: false).title),
            Row(concept: "给环境绑定网络", surface: "恢复完成页", text: RestoreSheetSpec.derive(phase: .ready(BackupUXFixture.id, restoredBrowser: false), pendingNode: true).primaryTitle ?? "—"),
            Row(concept: "通用错误", surface: "错误弹窗标题", text: DialogsModifier.errorTitle),
        ]
        XCTAssertEqual(paused, "已暂停联网")
        XCTAssertTrue(NetworkNotice.failed.subtitle.hasPrefix(paused))
        XCTAssertEqual(Set(rows.filter { $0.concept == "环境关机" }.map(\.text)), ["关机"])
        XCTAssertEqual(Set(rows.filter { $0.concept == "给环境绑定网络" }.map(\.text)), ["绑定网络"])
        try assertSheetMatrix("terminology", title: "术语一致性", rows: rows, headers: ["概念", "界面", "用语"]) {
            [$0.concept, $0.surface, $0.text]
        }
    }

    func testOnboardingMatrix() throws {
        let rows = OnboardingSpec.Surface.allCases.flatMap { surface in
            OnboardingSpec.Slide.allCases.map { slide in
                OnboardingSpec.derive(surface: surface, slide: slide)
            }
        }
        XCTAssertEqual(OnboardingSpec.Slide.allCases.map(\.tabTitle), ["安全稳定", "网络怎么选", "怎么开始用"])
        for row in rows {
            switch row.surface {
            case .setup:
                XCTAssertNil(row.primaryActionTitle)
                XCTAssertNil(row.secondaryActionTitle)
                XCTAssertNil(row.docsLinkTitle)
            case .welcome:
                XCTAssertEqual(row.primaryActionTitle, "新建环境")
                XCTAssertEqual(row.secondaryActionTitle, "从备份恢复…")
                XCTAssertNil(row.docsLinkTitle)
            case .guideSheet:
                XCTAssertEqual(row.primaryActionTitle, "好")
                XCTAssertNil(row.secondaryActionTitle)
                XCTAssertEqual(row.docsLinkTitle, "完整说明")
                XCTAssertEqual(OnboardingSpec.websiteURL.absoluteString, "https://cchouse.app/docs/")
            }
            if row.slide == .network {
                XCTAssertEqual(row.networkCards.map(\.title), ["独立网络", "本机网络"])
                XCTAssertNotNil(row.footnote)
            } else {
                XCTAssertEqual(row.bullets.count, 3)
            }
        }
        try assertSheetMatrix("onboarding", title: "三页新手引导与使用说明", rows: rows,
                              headers: ["容器", "页签", "主标题", "导语", "要点（图标）", "网络卡", "脚注", "左入口", "次动作", "主动作"]) { row in
            let bullets = row.bullets.map { "\($0.title)：\($0.detail)（\($0.icon)）" }.joined(separator: "<br>")
            let cards = row.networkCards.map { "\($0.title)〔\($0.badge)〕：\($0.detail)\($0.recommended ? "（突出显示）" : "")" }
                .joined(separator: "<br>")
            return [row.surface.rawValue, row.slide.tabTitle, row.headline, row.lead.isEmpty ? "—" : row.lead,
             bullets.isEmpty ? "—" : bullets, cards.isEmpty ? "—" : cards, row.footnote ?? "—",
             row.docsLinkTitle ?? "—", row.secondaryActionTitle ?? "—", row.primaryActionTitle ?? "—"]
        }
    }

    @MainActor func testDesktopAppRowMatrix() throws {
        typealias Facts = DesktopAppRowSpec.Facts
        struct Row {
            let id: String
            let overviewVisible: Bool
            let spec: DesktopAppRowSpec
        }
        let states: [(String, Facts, DesktopAppRowSpec.Open, DesktopAppRowSpec.Exit)] = [
            ("removing", .init(removing: true, knownActive: true, canExit: true), .disabled, .available),
            ("exiting", .init(knownActive: true, work: .exiting), .disabled, .progress),
            ("exit-failed", .init(knownActive: true, canExit: true, failure: .exit), .disabled, .available),
            ("stop-unknown", .init(knownActive: true, failure: .stopUnverified), .disabled, .disabled),
            ("installing", .init(work: .installing), .progress, .hidden),
            ("installing-system-upgrade", .init(work: .installing, progressText: "正在更新系统组件…"), .progress, .hidden),
            ("installing-downloading", .init(work: .installing, progressText: "正在下载 45%"), .progress, .hidden),
            ("upgrading", .init(installed: true, work: .upgrading), .progress, .hidden),
            ("install-failed", .init(failure: .install), .firstInstall, .hidden),
            ("upgrade-failed", .init(installed: true, failure: .upgrade, update: true), .chooseUpdate, .hidden),
            ("desktop-grant-stopped", .init(diskMismatch: true, canGrant: true, stopped: true), .disabled, .hidden),
            ("desktop-grant-running", .init(diskMismatch: true, canGrant: true), .disabled, .hidden),
            ("desktop-grant-scheduled", .init(diskMismatch: true, canGrant: true, grantScheduled: true), .disabled, .hidden),
            ("desktop-install-incomplete", .init(installed: true, installationIncomplete: true), .disabled, .hidden),
            ("desktop-install-conflict", .init(installed: true, installationConflict: true), .disabled, .hidden),
            ("disk-mismatch-running", .init(diskMismatch: true), .disabled, .hidden),
            ("disk-mismatch-stopped", .init(diskMismatch: true, stopped: true), .disabled, .hidden),
            ("disk-mismatch-exporting", .init(diskMismatch: true, operation: "正在导出备份"), .disabled, .hidden),
            ("library-unreadable", .init(knownActive: true, canExit: true, libraryUnreadable: true), .disabled, .available),
            ("record-unreadable", .init(knownActive: true, recordUnreadable: true), .disabled, .disabled),
            ("revoked", .init(installed: true, knownActive: true, canExit: true, revoked: true, update: true), .disabled, .available),
            ("revoked-replacement", .init(installed: true, revoked: true, update: true), .chooseUpdate, .hidden),
            ("export", .init(knownActive: true, canExit: true, operation: "正在导出备份"), .disabled, .available),
            ("shutdown", .init(operation: "正在关机…"), .disabled, .hidden),
            ("reset", .init(operation: "正在重置…"), .disabled, .hidden),
            ("restart", .init(knownActive: true, canExit: true, restartRequired: true), .disabled, .available),
            ("memory", .init(knownActive: true, canExit: true, memoryRequired: true), .disabled, .available),
            ("offline", .init(knownActive: true, canExit: true, network: "需绑定独立网络", update: true), .disabled, .available),
            ("not-bound", .init(network: DesktopAppUX.binding), .disabled, .hidden),
            ("connecting", .init(network: "正在连接…"), .disabled, .hidden),
            ("network-paused", .init(knownActive: true, canExit: true, network: AccountPhase.pausedDisconnected.label), .disabled, .available),
            ("base-updating", .init(environment: DesktopAppUX.baseUpdating), .disabled, .hidden),
            ("legacy-upgrade-stopped", .init(authorization: DesktopAppUX.autoUpgradeStopped), .disabled, .hidden),
            ("legacy-upgrade-running", .init(environment: DesktopAppUX.autoUpgradeRunning), .disabled, .hidden),
            ("legacy-upgrade-modified", .init(environment: DesktopAppUX.upgradeSkippedModified), .disabled, .hidden),
            ("legacy-upgrade-modified-paths", .init(environment: DesktopAppUX.upgradeSkippedModified,
                                                    upgradeModifiedPaths: ["/home/claude/.bash_profile"]), .disabled, .hidden),
            ("legacy-upgrade-failed", .init(environment: DesktopAppUX.upgradeSkippedFailed), .disabled, .hidden),
            ("legacy", .init(environment: DesktopAppUX.legacy), .disabled, .hidden),
            ("keyring", .init(environment: "登录钥匙环不可用"), .disabled, .hidden),
            ("keyring-wait", .init(installed: true, work: .opening, progressText: DesktopAppUX.opening,
                                   environment: DesktopAppUX.keyringUnavailable), .progress, .hidden),
            ("keyring-guest-start", .init(installed: true, work: .opening, environment: DesktopAppUX.keyringUnavailable), .disabled, .hidden),
            ("keyring-timeout", .init(installed: true, failure: .keyringTimeout, environment: DesktopAppUX.keyringUnavailable), .disabled, .hidden),
            ("keyring-late-ready", .init(installed: true, failure: .keyringTimeout), .current, .hidden),
            ("opening-unverified", .init(installed: true, work: .opening, progressText: DesktopAppUX.opening,
                                          environment: "应用暂不可用"), .disabled, .hidden),
            ("resource-unverified", .init(environment: "应用暂不可用"), .disabled, .hidden),
            ("reconnect", .init(reconnect: true, installed: true), .reconnect, .hidden),
            ("reconnect-unknown", .init(reconnect: true, knownActive: true, failure: .stopUnverified), .reconnect, .disabled),
            ("reconnect-busy", .init(reconnect: true, operation: "正在导出备份"), .disabled, .hidden),
            ("control-disconnected", .init(knownActive: true, waiting: "正在连接…"), .disabled, .disabled),
            ("checking-capability", .init(waiting: "正在准备…"), .disabled, .hidden),
            ("space-mac-install", .init(failure: .space(.mac(requiredBytes: 2_100_000_000))), .disabled, .hidden),
            ("space-account-bytes-upgrade", .init(installed: true, knownActive: true, canExit: true,
                                                  failure: .space(.accountBytes(requiredBytes: 3_200_000_000)),
                                                  update: true), .current, .available),
            ("space-account-inodes-install", .init(failure: .space(.accountInodes(requiredInodes: 5_120))), .disabled, .hidden),
            ("space-check-failed-mac", .init(failure: .space(.checkFailed(.mac))), .disabled, .hidden),
            ("space-check-failed-account", .init(installed: true, failure: .space(.checkFailed(.account))), .current, .hidden),
            ("opening", .init(work: .opening), .progress, .hidden),
            ("opening-instance", .init(knownActive: true, canExit: true, work: .opening), .progress, .available),
            ("open-failed", .init(installed: true, failure: .open), .current, .hidden),
            ("delisted-installed", .init(installed: true, authorization: "已下架"), .current, .hidden),
            ("expired-cache", .init(authorization: "应用列表已过期"), .disabled, .hidden),
            ("unknown-authorization", .init(authorization: "暂时无法验证应用列表"), .disabled, .hidden),
            ("unsupported-recheck", .init(authorization: DesktopAppUX.unsupported), .disabled, .hidden),
            ("rechecking-catalog", .init(recheckingCatalog: true), .progress, .hidden),
            ("one-click-upgrade-stopped", .init(upgradeInstall: true, stopped: true), .firstInstall, .hidden),
            ("one-click-upgrade-running", .init(upgradeInstall: true), .firstInstall, .hidden),
            ("window", .init(installed: true, knownActive: true, hasWindow: true, canExit: true), .current, .available),
            ("window-update", .init(installed: true, knownActive: true, hasWindow: true, canExit: true, update: true), .current, .available),
            ("windowless-update", .init(installed: true, knownActive: true, canExit: true, update: true), .current, .available),
            ("update", .init(installed: true, update: true), .current, .hidden),
            ("shutdown-update", .init(installed: true, update: true, stopped: true), .current, .hidden),
            ("shutdown-open", .init(installed: true, stopped: true), .current, .hidden),
            ("cached", .init(), .firstInstall, .hidden),
            ("reinstall", .init(reinstall: true), .firstInstall, .hidden),
            ("not-running", .init(installed: true), .current, .hidden)
        ]
        let rows = states.map { id, facts, open, exit in
            let spec = DesktopAppRowSpec.derive(facts)
            XCTAssertEqual(spec.open, open, id)
            let choice = ["update", "shutdown-update"].contains(id)
            XCTAssertEqual(spec.canUpdate, choice, id)
            XCTAssertEqual(spec.shouldAutoOpen, open == .current && !choice, id)
            XCTAssertEqual(spec.updateTiming == .afterExit, ["window-update", "windowless-update"].contains(id), id)
            XCTAssertEqual(spec.exit, exit, id)
            // Views show the secondary remedy only beside a primary one.
            XCTAssertTrue(spec.secondaryRemedy == nil || spec.remedy != nil, id)
            let visible = facts.installed || facts.knownActive || facts.diskMismatch || facts.recordUnreadable
                || facts.work != nil || facts.failure != nil || facts.reinstall
            return Row(id: id, overviewVisible: visible, spec: spec)
        }
        XCTAssertEqual(rows.first(where: { $0.id == "cached" })?.overviewVisible, false,
                       "host-only cache without account state hides the overview desktop row")
        XCTAssertEqual(rows.first(where: { $0.id == "installing" })?.overviewVisible, true,
                       "active desktop action shows the overview desktop row")
        XCTAssertEqual(rows.first(where: { $0.id == "reinstall" })?.overviewVisible, true,
                       "reinstall pending shows the overview desktop row")
        try assertSheetMatrix("desktop-app-row", title: "概览 · 桌面应用", rows: rows,
                              headers: ["条件", "概览显示", "状态", "补充说明", "操作", "悬停", "打开", "退出", "红字", "无窗时侧栏自动打开"]) { row in
            let remedies = [row.spec.secondaryRemedy?.title, row.spec.remedy?.title, row.spec.canUpdate ? "更新…" : nil].compactMap { $0 }.joined(separator: " / ")
            return [row.id, bit(row.overviewVisible), row.spec.text, row.spec.note ?? "—", remedies.isEmpty ? "—" : remedies,
                    row.spec.help ?? "—", row.spec.open.rawValue, row.spec.exit.rawValue, bit(row.spec.red), bit(row.spec.shouldAutoOpen)]
        }
    }

    @MainActor func testDesktopExtensionGroupsMatrix() throws {
        struct Row {
            let id: String
            let applicationVisible: Bool
            let application: [ExtensionsSheetSpec.Row]
            let service: [ExtensionsSheetSpec.Row]
            let applicationStatus: String?
            let applicationStatusIsError: Bool
            let serviceStatus: String?
            let applicationRetry: Bool
            let serviceRetry: Bool
        }
        let app = ExtensionsSheetSpec.IndexItem(id: DesktopGuest.appID, name: DesktopAppUX.name,
                                               version: "1.0.0", description: nil)
        var unsupported = app
        unsupported.block = .unsupported(DesktopAppUX.unsupported)
        var outdated = app
        outdated.block = .unsupported(ExtensionsSheetSpec.updateRequired)
        let service = ExtensionsSheetSpec.IndexItem(id: "hello-http", name: "Hello HTTP",
                                                   version: "0.1.0", description: nil)
        let cached = ExtensionsSheetSpec.InstalledItem(id: app.id, name: app.name, version: app.version,
                                                       description: nil, local: false)
        func removal(_ state: ExtensionsSheetSpec.InstalledItem.Removal) -> ExtensionsSheetSpec {
            var item = cached
            item.removal = state
            return DesktopExtensionsCatalog.spec(listing: .loaded([]), library: [item])
        }
        typealias Listing = ExtensionsSheetSpec.Listing
        let download = DesktopArtifactStore.DownloadProgress(receivedBytes: 47_200_000, totalBytes: 121_000_000)
        let available = ExtensionsSheetSpec.derive(listing: .loaded([service]), library: [])
        func row(_ id: String, _ a: ExtensionsSheetSpec, _ s: ExtensionsSheetSpec,
                 installing: Bool = false, notice: String? = nil, afterRemoval: Bool = false) -> Row {
            let visible = a.showsApplications(installing: installing, notice: notice, afterRemoval: afterRemoval)
            return Row(id: id, applicationVisible: visible, application: visible ? a.rows : [], service: s.rows,
                       applicationStatus: visible ? a.status : nil, applicationStatusIsError: visible && a.statusIsError,
                       serviceStatus: s.status, applicationRetry: visible && a.retry, serviceRetry: s.retry)
        }
        let cases: [(String, Listing, Listing)] = [
            ("service-failed", .loaded([app]), .failed("无法连接")),
            ("apps-failed-cached", .failed("无法连接"), .loaded([service])),
            ("service-loading", .loaded([app]), .loading),
            ("application-loading", .loading, .loaded([service])),
            ("both-loaded", .loaded([app]), .loaded([service]))
        ]
        let rows = cases.map { id, applications, services in
            let a = DesktopExtensionsCatalog.spec(listing: applications, library: [cached])
            let s = ExtensionsSheetSpec.derive(listing: services, library: [])
            XCTAssertEqual(a.rows.first?.action, .remove, id)
            XCTAssertEqual(s.retry, id == "service-failed", id)
            return row(id, a, s)
        } + [
            row("apps-failed-service-ready", DesktopExtensionsCatalog.spec(listing: .failed("无法连接"), library: []), available),
            row("apps-empty-none-installed", DesktopExtensionsCatalog.spec(listing: .loaded([]), library: []), available),
            row("apps-failed-none-installed", DesktopExtensionsCatalog.spec(listing: .failed("无法连接"), library: []),
                ExtensionsSheetSpec.derive(listing: .failed("无法连接"), library: [])),
            row("apps-loading-none-installed", DesktopExtensionsCatalog.spec(listing: .loading, library: []),
                ExtensionsSheetSpec.derive(listing: .loading, library: [])),
            row("apps-unreadable", DesktopExtensionsCatalog.spec(listing: .loading, library: nil), available),
            row("apps-unsupported", DesktopExtensionsCatalog.spec(listing: .loaded([unsupported]), library: []), available),
            row("apps-outdated", DesktopExtensionsCatalog.spec(listing: .loaded([outdated]), library: []), available),
            row("apps-listed", DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: []), available),
            row("apps-delisted", DesktopExtensionsCatalog.spec(listing: .loaded([]), library: [cached]), available),
            row("apps-removing", removal(.active), available),
            row("apps-resume-accounts", removal(.pendingAccounts(["工作环境"])), available),
            row("apps-resume-uninstall", removal(.pendingUninstall), available),
            row("apps-removed-loading", DesktopExtensionsCatalog.spec(listing: .loading, library: []), available,
                afterRemoval: true),
            row("apps-resume-cleanup", removal(.pendingCleanup), available),
            row("apps-installing", DesktopExtensionsCatalog.spec(listing: .loading, library: [], progress: download),
                available, installing: true),
            row("apps-notice", DesktopExtensionsCatalog.spec(listing: .loaded([]), library: []), available,
                notice: "应用列表已更新"),
            row("account-app-update",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [cached],
                                              account: .init(state: .update(current: "0.9.0", target: app.version, timing: .now))),
                available),
            row("account-app-update-after-exit",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [cached],
                                              account: .init(state: .update(current: "0.9.0", target: app.version, timing: .afterExit))),
                available),
            row("account-app-uncached-update",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [],
                                              account: .init(state: .update(current: "0.9.0", target: app.version, timing: .now))),
                available),
            row("account-app-uncached-after-exit",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [],
                                              account: .init(state: .update(current: "0.9.0", target: app.version, timing: .afterExit))),
                available),
            row("account-app-uncached-blocked",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [],
                                              account: .init(state: .blocked(reason: DesktopAppUX.binding, help: DesktopAppUX.binding, isError: false))),
                available),
            row("account-app-installed",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [cached],
                                              account: .init(state: .hasRecord(detail: "版本 1.0.0 · 已装入此环境", isError: false))),
                available),
            row("account-app-mismatch",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [cached],
                                              account: .init(state: .hasRecord(detail: DesktopAppUX.diskMismatch, isError: true))),
                available),
            row("account-app-record-uncached",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [],
                                              account: .init(state: .hasRecord(detail: DesktopAppUX.diskMismatch, isError: true))),
                available),
            row("account-app-cached-ready",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [cached],
                                              account: .init(state: .readyToInstall)),
                available),
            row("account-app-cached-blocked",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [cached],
                                              account: .init(state: .blocked(reason: DesktopAppUX.binding, help: DesktopAppUX.binding, isError: false))),
                available),
            row("account-app-not-cached",
                DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [],
                                              account: .init(state: .notCached)),
                available)
        ]
        let hidden = ["apps-empty-none-installed", "apps-loading-none-installed"]
        let failed = ["apps-failed-cached", "apps-failed-none-installed", "apps-failed-service-ready"]
        for row in rows {
            XCTAssertEqual(row.applicationVisible, !hidden.contains(row.id), row.id)
            XCTAssertEqual(row.applicationRetry, failed.contains(row.id) || row.id == "apps-unreadable", row.id)
            XCTAssertEqual(row.applicationStatusIsError, failed.contains(row.id) || row.id == "apps-unreadable", row.id)
            if hidden.contains(row.id) { XCTAssertNil(row.applicationStatus, row.id) }
        }
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        XCTAssertEqual(byID["apps-failed-service-ready"]?.service.first?.action, .install)
        XCTAssertEqual(byID["apps-failed-none-installed"]?.serviceRetry, true)
        XCTAssertEqual(byID["apps-failed-none-installed"]?.applicationStatus, "无法连接")
        XCTAssertEqual(byID["apps-failed-cached"]?.applicationStatus, "无法连接")
        XCTAssertEqual(byID["apps-unreadable"]?.applicationStatus, "无法读取已安装的应用，请检查数据目录和上级目录的权限")
        for id in ["apps-unsupported", "apps-outdated"] {
            let item = try XCTUnwrap(byID[id]?.application.first)
            XCTAssertTrue(item.actionTitle.isEmpty)
            XCTAssertFalse(item.actionEnabled)
            XCTAssertEqual(item.detail, id == "apps-unsupported" ? "暂无兼容版本" : "需要更新 cchouse")
        }
        XCTAssertEqual(byID["apps-listed"]?.application.first?.action, .install)
        let active = try XCTUnwrap(byID["account-app-update-after-exit"]?.application.first)
        XCTAssertEqual(active.detail, "版本 0.9.0 → 1.0.0 · 退出后可更新")
        XCTAssertEqual(active.action, .remove)
        XCTAssertNil(active.secondaryActionTitle)
        XCTAssertEqual(byID["account-app-installed"]?.application.first?.action, .remove)
        XCTAssertEqual(byID["account-app-installed"]?.application.first?.detail, "版本 1.0.0 · 已装入此环境")
        XCTAssertEqual(byID["account-app-mismatch"]?.application.first?.action, .remove)
        XCTAssertEqual(byID["account-app-mismatch"]?.application.first?.detailIsError, true)
        XCTAssertEqual(byID["account-app-record-uncached"]?.application.first?.action, .install)
        XCTAssertEqual(byID["account-app-record-uncached"]?.application.first?.detail, DesktopAppUX.diskMismatch)
        XCTAssertEqual(byID["account-app-record-uncached"]?.application.first?.detailIsError, true)
        XCTAssertEqual(byID["account-app-cached-ready"]?.application.first?.action, .install)
        XCTAssertEqual(byID["account-app-cached-blocked"]?.application.first?.action, .installDisabled(DesktopAppUX.binding))
        XCTAssertEqual(byID["account-app-cached-blocked"]?.application.first?.detail, DesktopAppUX.binding)
        XCTAssertEqual(byID["account-app-not-cached"]?.application.first?.action, .install)
        XCTAssertEqual(byID["apps-delisted"]?.application.first?.badge, ExtensionsSheetSpec.delisted)
        XCTAssertEqual(byID["apps-removing"]?.application.first?.action, .removing)
        XCTAssertEqual(byID["apps-removed-loading"]?.applicationStatus, ExtensionsSheetSpec.loading)
        for id in ["apps-resume-accounts", "apps-resume-uninstall", "apps-resume-cleanup"] {
            let item = try XCTUnwrap(byID[id]?.application.first)
            XCTAssertEqual(item.detail.contains("退出 Claude Desktop"), id == "apps-resume-accounts")
            XCTAssertEqual(item.action, .resumeRemoval)
            XCTAssertTrue(item.actionEnabled)
        }
        let progress = DesktopExtensionsCatalog.spec(listing: .loaded([app]), library: [],
                                                     progress: download)
        XCTAssertEqual(progress.rows.first?.action, .installing("47.2 / 121.0 MB"))
        try assertSheetMatrix("desktop-extension-groups", title: "扩展 · 应用与服务", rows: rows,
                              headers: ["条件", "应用组显示", "应用行", "应用状态", "应用红字", "应用重试", "服务行", "服务状态", "服务重试"]) { row in
            [row.id, bit(row.applicationVisible), extensionRows(row.application),
             row.applicationStatus ?? "—", bit(row.applicationStatusIsError), bit(row.applicationRetry),
             extensionRows(row.service), row.serviceStatus ?? "—", bit(row.serviceRetry)]
        }
    }

    @MainActor func testDesktopWorkspaceMatrix() throws {
        struct Row {
            let id: String
            let tabs: [String]
            let visible: String
            let hostCommandFour: Bool
        }
        let cases: [(String, Bool, String?)] = [
            ("none", false, nil), ("cached", false, nil), ("installed", true, nil), ("other-account", false, nil),
            ("last-removed", false, nil), ("restored", false, nil), ("reset", true, "正在重置…")
        ]
        let rows = cases.map { id, installed, refusal in
            let tabs = AppModel.workspaceTabs(hasInstalledApplication: installed)
            let host = GuestDisplayView.isHostShortcut(key: "4", modifiers: [.command], tabs: tabs)
            XCTAssertEqual(host, installed, id)
            let selected = AppModel.visibleTab(.application, lifecycleRefusal: refusal, tabs: tabs)
            XCTAssertEqual(selected, installed && refusal == nil ? .application : .overview, id)
            return Row(id: id, tabs: tabs.map(\.title), visible: selected.title, hostCommandFour: host)
        }
        try assertSheetMatrix("desktop-workspace", title: "应用工作区 · 可见项与快捷键", rows: rows,
                              headers: ["条件", "页签", "可见页", "宿主 ⌘4"]) { row in
            [row.id, row.tabs.joined(separator: "／"), row.visible, bit(row.hostCommandFour)]
        }
        XCTAssertEqual(DesktopAppUX.exportRefusal(runningVM: true, installed: true, active: true, canExit: true,
                                                 hasControl: true, stopUnverified: false), "请先退出桌面应用，再导出备份。")
        XCTAssertEqual(DesktopAppUX.exportRefusal(runningVM: true, installed: true, active: true, canExit: false,
                                                 hasControl: false, stopUnverified: true), "无法确认桌面应用已退出，请先将此环境关机再导出。")
        XCTAssertEqual(DesktopAppUX.exportRefusal(runningVM: true, installed: false, active: false, canExit: false,
                                                 hasControl: false, stopUnverified: false, diskMismatch: true),
                       DesktopAppUX.diskMismatchOnlineExportRefusal)
        XCTAssertNil(DesktopAppUX.exportRefusal(runningVM: false, installed: false, active: false, canExit: false,
                                              hasControl: false, stopUnverified: false, diskMismatch: true))
        XCTAssertNil(DesktopAppUX.exportRefusal(runningVM: false, installed: true, active: false, canExit: false,
                                              hasControl: false, stopUnverified: false))
        let request = DesktopFocusRequest()
        XCTAssertTrue(request.isCurrent)
        request.cancel()
        XCTAssertFalse(request.isCurrent)
    }

    /// One line per row: id · name〔badge〕 · detail · button. A disabled button is bracketed, with its hover reason if any.
    private func extensionRows(_ rows: [ExtensionsSheetSpec.Row]) -> String {
        let lines = rows.map { item -> String in
            let badge = item.badge.map { "〔\($0)〕" } ?? ""
            let detail = item.detailIsError ? "\(item.detail)（红字）" : item.detail
            let reason = item.actionHelp.map { "：\($0)" } ?? ""
            let primary = item.actionTitle.isEmpty ? "—" : (item.actionEnabled ? item.actionTitle : "[\(item.actionTitle)\(reason)]")
            let button = item.secondaryActionTitle.map { "\($0) / \(primary)" } ?? primary
            return "\(item.id) · \(item.name)\(badge) · \(detail) · \(button)"
        }
        return lines.isEmpty ? "—" : lines.joined(separator: "<br>")
    }

    private func assertSheetMatrix<Row>(
        _ name: String, title: String, rows: [Row], headers: [String], values: (Row) -> [String]
    ) throws {
        func line(_ columns: [String]) -> String { "| " + columns.joined(separator: " | ") + " |\n" }
        let header = "# \(title)\n\n由 UXMatrixTests 生成。\n\n"
        let table = line(headers) + line(headers.map { _ in "---" }) + rows.map { line(values($0)) }.joined()
        try assertGolden(name + ".md", header + table)
    }

    private func bit(_ value: Bool) -> String { value ? "1" : "0" }

    private func assertGolden(_ name: String, _ contents: String) throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../docs/ux/matrix").standardizedFileURL
        let url = directory.appendingPathComponent(name)
        let generated = Data(contents.utf8)
        if ProcessInfo.processInfo.environment["CCH_UPDATE_GOLDEN"] == "1" {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try generated.write(to: url, options: .atomic)
        } else {
            let expected = try XCTUnwrap(try? Data(contentsOf: url), "缺少 \(name)，请使用 CCH_UPDATE_GOLDEN=1 生成")
            XCTAssertTrue(expected == generated, "\(name) 与当前规格不同，请检查后使用 CCH_UPDATE_GOLDEN=1 更新")
        }
    }
}

final class UXInvariantTests: XCTestCase {
    func testSetupInvariantsAcrossMatrix() {
        for row in UXMatrix.setup {
            let input = row.snapshot
            let spec = row.spec
            XCTAssertEqual(spec.newAccountEnabled, AppModel.canCreateAccount(baseNeedsSetup: input.needsSetup,
                                                                           baseWorking: input.working), row.id)
            if input.surface == .sheet || input.updating || input.working || input.failed || input.paused {
                XCTAssertFalse(spec.autoStart, row.id)
            }
            if input.hasPartial { XCTAssertEqual(spec.primaryTitle, "继续下载", row.id) }
            XCTAssertFalse(spec.title.contains("关闭此窗口"), row.id)
            XCTAssertEqual(spec.stopTitle, input.downloading ? "暂停下载" : "取消", row.id)
            XCTAssertEqual(spec.failureNote, input.failed && input.downloading && input.hasPartial ? "已保留未完成的下载。" : nil, row.id)
        }
    }

    func testSetupButtonsUseShortLabels() {
        XCTAssertEqual(SetupScreenSpec.derive(.init(surface: .page, needsSetup: true)).primaryTitle, "下载")
        XCTAssertEqual(SetupScreenSpec.derive(.init(surface: .sheet, needsSetup: false, updating: true)).primaryTitle, "更新")
        XCTAssertEqual(SetupScreenSpec.derive(.init(surface: .page, needsSetup: true, failed: true)).primaryTitle, "重试")
    }

    func testNodeSheetCopyAcrossMatrix() throws {
        let titles = ["new": "新建环境", "replace": "更换网络", "replace-swap-relay": "更换网络",
                      "upgrade": "绑定独立网络", "configure": "绑定独立网络", "pending-fixed-node": "绑定独立网络"]
        let lockWarning = "以后仅经此网络上网，无法改回本机网络。"
        let configureWarning = "以后仅经此网络上网，无法改回离线或本机网络。"
        let warnings = ["replace": "切换地区后，可能需要重新验证登录", "upgrade": lockWarning,
                        "configure": configureWarning, "pending-fixed-node": configureWarning]
        for row in UXMatrix.node {
            let spec = row.spec
            let id = "\(row.flavor)/\(row.netMode.rawValue)/\(row.phase)"
            XCTAssertEqual(spec.title, titles[row.flavor], id)
            let bindsExisting = ["upgrade", "configure", "pending-fixed-node"].contains(row.flavor)
            let warns = (row.phase == "edit" && row.flavor == "replace") || (row.phase == "passed" && bindsExisting)
            XCTAssertEqual(spec.warning, warns ? warnings[row.flavor] : nil, id)
            let apply = ["new": "创建", "replace": "更换", "replace-swap-relay": "更换",
                         "configure": "绑定", "pending-fixed-node": "绑定",
                         "upgrade": row.willRestart ? "重启并绑定" : "绑定"]
            XCTAssertEqual(spec.applyTitle, row.phase == "passed" ? apply[row.flavor] : nil, id)
            if row.exitIPVerificationCase == "unchanged" {
                XCTAssertEqual(spec.exitIPVerification?.tone, .unchanged, id)
            } else if row.exitIPVerificationCase == "drifted" {
                XCTAssertEqual(spec.exitIPVerification?.tone, .drifted, id)
            } else if row.exitIPVerificationCase == "unverified" {
                XCTAssertEqual(spec.exitIPVerification?.tone, .unverified, id)
            } else {
                XCTAssertNil(spec.exitIPVerification, id)
            }
            XCTAssertEqual(spec.showModePicker, row.flavor == "new" && row.phase == "edit", id)
            XCTAssertEqual(spec.modeDescription,
                           spec.showModePicker ? NodeSheetSpec.modeDescription(for: row.netMode) : nil, id)
            XCTAssertEqual(spec.secondaryTitle, ["checking": "取消", "passed": "返回"][row.phase], id)
            XCTAssertEqual(spec.duplicateNote, row.duplicateIP ? "与「已有环境」IP 相同" : nil, id)
            if row.phase == "ready" {
                let copy = try encodedSpec(spec)
                XCTAssertNil(copy["readyBody"], id)
                XCTAssertNil(copy["readyLoginGuide"], id)
                XCTAssertEqual(spec.readyPrimaryTitle, row.netMode == .offline ? "完成" : "登录 Claude", id)
                XCTAssertEqual(spec.readySecondaryTitle, "添加文件夹…", id)
                if row.netMode == .offline {
                    for text in copy.values.compactMap({ $0 as? String }) {
                        XCTAssertFalse(text.contains("登录"), id)
                    }
                }
            } else {
                XCTAssertNil(spec.readyPrimaryTitle, id)
                XCTAssertNil(spec.readySecondaryTitle, id)
            }
        }
    }

    private func encodedSpec(_ spec: some Encodable) throws -> [String: Any] {
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec))
        return try XCTUnwrap(json as? [String: Any])
    }

    func testNodeSheetGetNodeLinkVisibility() {
        let flavors: [NodeWizard.Flavor] = [.new, .replace, .upgrade, .configure]
        let phases: [NodeWizard.Phase] = [
            .edit, .checking, .failed("失败"), .passed, .building(0.5, ""), .ready(AccountID("a")!),
        ]
        for flavor in flavors {
            for netMode in NetworkMode.allCases {
                for hasExitText in [false, true] {
                    for phase in phases {
                        let spec = NodeSheetSpec.derive(.init(flavor: flavor, netMode: netMode, phase: phase,
                                                              hasExitText: hasExitText))
                        let expectsLink = phase == .edit && (flavor != .new || netMode == .fixedNode) && !hasExitText
                        XCTAssertEqual(spec.getNodeLinkTitle, expectsLink ? "了解独立网络" : nil,
                                       "\(flavor)/\(netMode.rawValue)/\(phase)/hasExitText=\(hasExitText)")
                    }
                }
            }
        }
        let url = NodeSheetSpec.networkGuideURL
        XCTAssertEqual(url.absoluteString, "https://cchouse.app/docs/network")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "cchouse.app")
        XCTAssertEqual(url.path, "/docs/network")
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
    }

    func testNodeSheetHighLatencyNoteIsLimitedToPassedState() {
        let rows = UXMatrix.node.filter { $0.latencyMs != nil }
        XCTAssertEqual(rows.compactMap(\.latencyMs), [2499, 2500])
        XCTAssertNil(rows.first?.spec.latencyNote)
        XCTAssertEqual(rows.last?.spec.latencyNote,
                       "延迟较高（2500ms），使用中可能容易断线。")
        for phase: NodeWizard.Phase in [.edit, .checking, .failed("检查失败")] {
            XCTAssertNil(NodeSheetSpec.derive(.init(flavor: .new, netMode: .fixedNode, phase: phase,
                                                   latencyMs: 2500)).latencyNote)
        }
    }

    func testNodeSheetExitRiskAdvisoriesAreLimitedToPassedState() {
        let rows = UXMatrix.node.filter { $0.exitRiskCase != nil }
        XCTAssertEqual(rows.compactMap(\.exitRiskCase), ["datacenter-isp", "flagged-and-region"])
        XCTAssertEqual(rows.first?.spec.exitRisks?.map(\.kind), [.datacenterISP])
        XCTAssertEqual(rows.last?.spec.exitRisks?.map(\.kind), [.flaggedIP, .unsupportedRegion, .datacenterISP])
        XCTAssertEqual(rows.last?.spec.applyTitle, "创建")
        let sample = [ExitRiskAdvisor.unsupportedRegionAdvisory(countryCode: "CN")!]
        for phase: NodeWizard.Phase in [.edit, .checking, .failed("检查失败")] {
            XCTAssertNil(NodeSheetSpec.derive(.init(flavor: .new, netMode: .fixedNode, phase: phase,
                                                   exitRisks: sample)).exitRisks)
        }
    }

    @MainActor func testFrozenDefaults() async throws {
        let root = URL(fileURLWithPath: "/tmp/cch-ux-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try AppModel(paths: CCHPaths(root: root))
        defer { model.shutdownControl() }
        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)

        XCTAssertEqual(wizard.netMode, .fixedNode)
        XCTAssertEqual(NodeSheetSpec.defaultNetMode, .fixedNode)
        XCTAssertEqual(NodeSheetSpec.modeOrder, [.fixedNode, .hostDirect, .offline])
        XCTAssertEqual(NodeSheetSpec.modeOptions.map(\.title), ["独立网络", "本机网络", "离线"])
        XCTAssertEqual(model.onboardingSlide, .isolation)
        let fresh = SetupScreenSpec.derive(.init(surface: .page, needsSetup: true))
        XCTAssertTrue(fresh.autoStart)
        XCTAssertFalse(fresh.newAccountEnabled)
        // Wording lives in the L2 matrix goldens; only pause behavior is frozen here.
        for surface in Surface.allCases {
            for hasPartial in [false, true] {
                var facts = SetupSnapshot(surface: surface, needsSetup: true, paused: true)
                facts.hasPartial = hasPartial
                let paused = SetupScreenSpec.derive(facts)
                XCTAssertFalse(paused.autoStart)
                XCTAssertFalse(paused.newAccountEnabled)
            }
        }
    }
}

/// The only extension fixture name in previews and tests.
enum ExtensionsUXFixture {
    static func entry(source: PluginLibrary.Entry.Source = .official) throws -> PluginLibrary.Entry {
        let manifest = try PluginManifest.decode(Data(#"""
        {"schema":0,"id":"hello-http","name":"Hello HTTP","version":"0.1.0","arch":"linux-arm64",
         "entry":"bin/hello-http","health":{"path":"/healthz"},"capabilities":["http"],
         "http":{"methods":["GET"],"path_prefixes":["/v1/"],"response_types":["text/plain"]}}
        """#.utf8))
        let digest = String(repeating: "a", count: 64)
        return .init(manifest: manifest, sha256: digest, treeSHA256: digest, source: source, now: Date(timeIntervalSince1970: 0))
    }

    static func installHostManifest(for entry: PluginLibrary.Entry, in paths: CCHPaths) throws -> URL {
        let path = try XCTUnwrap(paths.pluginArtifact(entry.sha256))
        let directory = try XCTUnwrap(PluginDirectory.openRoot(paths.root, prepare: false))
            .ensureDirectory(paths.pluginsDir.lastPathComponent, mode: 0o700)
            .ensureDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755)
        _ = try directory.ensureDirectory(entry.sha256, mode: 0o700)
        let data = Data(#"""
        {"schema":0,"id":"hello-http","name":"Hello HTTP","version":"0.1.0","arch":"linux-arm64",
         "entry":"bin/hello-http","health":{"path":"/healthz"},"capabilities":["http","sse"],
         "http":{"methods":["POST"],"path_prefixes":["/v1/"],"response_types":["text/event-stream"],
                 "extra_request_headers":["anthropic-version"]}}
        """#.utf8)
        try FileOps.writeAtomically(data, to: path.appendingPathComponent("plugin.json"), mode: 0o444)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path.path)
        return path
    }
}

enum BackupUXFixture {
    static let id = AccountID("audit")!
    static let probe = AccountConfig.Probe(ip: "198.51.100.42", location: "Boston", isp: "Example",
                                           latencyMs: 148, checkedAt: .distantPast)

    static func inspected(root: URL = URL(fileURLWithPath: "/tmp"), browser: Bool = true,
                          claude: Bool? = nil, chromiumMajor: Int = 156) -> AccountBackupCoordinator.InspectedBackup {
        let hasClaude = claude ?? browser
        let staging = root.appendingPathComponent("backup-stage-restore-example")
        return .init(manifest: .init(source: .init(appVersion: "0.1.11", chromiumMajor: chromiumMajor),
                                     account: .init(suggestedID: id, displayName: "恢复示例", cpus: 2, memoryMiB: 2048,
                                                    network: .fixedNode, fixedNodeLocked: true, clipboardSync: false,
                                                    sharedFolderNames: ["notes", "workspace"]),
                                     contents: .init(hasProxySecret: true, hasClaudeState: hasClaude, hasBrowserState: browser)),
                     createdAt: Date(timeIntervalSince1970: 1_765_000_000),
                     secret: .init(exit: "socks5://preview-user:preview-password@192.0.2.10:1080"),
                     stagingDir: staging, claudeArchiveURL: hasClaude ? staging.appendingPathComponent("claude-home.tgz") : nil,
                     browserArchiveURL: browser ? staging.appendingPathComponent("chromium-profile.tgz") : nil)
    }
}
