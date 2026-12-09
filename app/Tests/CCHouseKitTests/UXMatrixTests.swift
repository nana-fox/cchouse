import CCHCore
import Darwin
import SwiftUI
import XCTest
@testable import CCHouseKit

private struct SetupRow: Encodable {
    let id: String
    let snapshot: SetupSnapshot
    var spec: SetupScreenSpec { .derive(snapshot) }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Fields.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(snapshot, forKey: .snapshot)
        try fields.encode(spec, forKey: .spec)
    }
    private enum Fields: String, CodingKey { case id, snapshot, spec }
}

private struct NodeRow: Encodable {
    let flavor: String
    let netMode: NetworkMode
    let accountMode: NetworkMode?
    let phase: String
    let willRestart: Bool
    let hasExitText: Bool
    let duplicateIP: Bool
    let latencyMs: Int?
    let spec: NodeSheetSpec
}

private enum UXMatrix {
    static var setup: [SetupRow] {
        Surface.allCases.flatMap { surface in
            // Visit every combination, including overlapping work and transient model updates.
            (0..<64).map { flags in
                func has(_ bit: Int) -> Bool { flags & (1 << bit) != 0 }
                return SetupRow(id: "\(surface.rawValue)-\(flags)", snapshot: .init(
                    surface: surface, needsSetup: has(0), updating: has(1), working: has(2),
                    failed: has(3), paused: has(4), hasPartial: has(5)
                ))
            }
        }
    }

    static var node: [NodeRow] {
        let flows: [(String, NodeWizard.Flavor, NetworkMode)] = [
            ("new", .new, .fixedNode), ("new", .new, .hostDirect), ("new", .new, .offline),
            ("replace", .replace, .fixedNode), ("upgrade", .upgrade, .hostDirect),
            ("configure", .configure, .offline), ("pending-fixed-node", .configure, .fixedNode),
        ]
        let entry: [(String, NodeWizard.Phase)] = [("edit", .edit)]
        let check: [(String, NodeWizard.Phase)] = [
            ("checking", .checking), ("failed", .failed("检查失败")), ("passed", .passed),
        ]
        let create: [(String, NodeWizard.Phase)] = [
            ("building", .building(0.5, "正在创建")), ("ready", .ready(AccountID("example")!)),
        ]
        return flows.flatMap { name, flavor, mode in
            let wizardMode = flavor == .new ? mode : .fixedNode
            let checksNode = flavor != .new || mode == .fixedNode
            let phases = entry + (checksNode ? check : [("failed", .failed("创建失败"))]) + (flavor == .new ? create : [])
            return phases.flatMap { phaseName, phase in
                let restartStates = flavor == .upgrade && phase == .passed ? [false, true] : [false]
                // Keep (hasExitText: false, duplicateIP: false) first so preview matching hits the empty-input state.
                let combos: [(hasExitText: Bool, duplicateIP: Bool)]
                if checksNode && phase == .edit {
                    combos = [(false, false), (true, false), (true, true)]
                } else if checksNode && phase == .passed {
                    combos = [(false, false), (false, true)]
                } else {
                    combos = [(false, false)]
                }
                return restartStates.flatMap { willRestart in
                    combos.flatMap { hasExitText, duplicateIP in
                        let samples: [Int?] = flavor == .new && phase == .passed && !duplicateIP ? [2499, 2500] : [nil]
                        return samples.map { latencyMs in
                            NodeRow(flavor: name, netMode: wizardMode, accountMode: flavor == .new ? nil : mode,
                                    phase: phaseName, willRestart: willRestart, hasExitText: hasExitText,
                                    duplicateIP: duplicateIP, latencyMs: latencyMs,
                                    spec: .derive(.init(flavor: flavor, netMode: wizardMode, phase: phase,
                                                        willRestart: willRestart, duplicateName: duplicateIP ? "已有账号" : nil,
                                                        hasExitText: hasExitText, latencyMs: latencyMs)))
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
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Keep one line per state so a golden diff identifies the exact input that changed.
        let json = try rows.map { "  " + String(decoding: try encoder.encode($0), as: UTF8.self) }
        try assertGolden("setup.json", "[\n" + json.joined(separator: ",\n") + "\n]\n")

        var markdown = """
        # 运行环境准备矩阵

        由 UXMatrixTests 生成。以 1 表示开启，0 表示关闭。完整输入与页面文案见同目录的 setup.json。

        | 状态 | 需要准备 | 有新版 | 工作中 | 失败 | 暂停 | 有断点 | 标题 | 主按钮 | 首次助理可返回 | 自动开始 | 可新建账号 |
        | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |

        """
        for row in rows {
            let s = row.snapshot
            let spec = row.spec
            let input = [s.needsSetup, s.updating, s.working, s.failed, s.paused, s.hasPartial].map(bit)
            let output = [spec.title, spec.primaryTitle, bit(spec.allowsReturnToReview), bit(spec.autoStart), bit(spec.newAccountEnabled)]
            markdown += "| " + ([row.id] + input + output).joined(separator: " | ") + " |\n"
        }
        try assertGolden("setup.md", markdown)
    }

    func testNodeSheetMatrix() throws {
        struct Matrix: Encodable {
            let defaultNetMode = NodeSheetSpec.defaultNetMode
            let modeOptions = NodeSheetSpec.modeOptions
            let rows: [NodeRow]
        }
        let rows = UXMatrix.node
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = try encoder.encode(Matrix(rows: rows))
        try assertGolden("node-sheet.json", String(decoding: json, as: UTF8.self) + "\n")

        let options = NodeSheetSpec.modeOptions.map(\.title).joined(separator: " → ")
        var markdown = """
        # 代理与账号向导矩阵

        由 UXMatrixTests 生成。默认网络模式为 `\(NodeSheetSpec.defaultNetMode.rawValue)`。选项顺序为 \(options)。

        | 用途 | 向导网络模式 | 已有账号网络 | 阶段 | 会重启 | 已填代理 | 标题 | 显示模式选择 | 模式说明 | 提示 | 同 IP 提示 | 延迟（ms） | 高延迟提示 | 获取代理 | 检测 | 确认 | 次按钮 | 完成页主按钮 | 完成页次按钮 |
        | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |

        """
        for row in rows {
            let spec = row.spec
            let inputs: [String] = [row.flavor, row.netMode.rawValue, row.accountMode?.rawValue ?? "—",
                                    row.phase, bit(row.willRestart), bit(row.hasExitText)]
            let latency = row.latencyMs.map { String($0) } ?? "—"
            let labels: [String] = [spec.title, bit(spec.showModePicker), spec.modeDescription ?? "—",
                                    spec.warning ?? "—", spec.duplicateNote ?? "—", latency, spec.latencyNote ?? "—"]
            let actions: [String] = [spec.getNodeLinkTitle ?? "—", spec.checkTitle ?? "—",
                                     spec.applyTitle ?? "—", spec.secondaryTitle ?? "—",
                                     spec.readyPrimaryTitle ?? "—", spec.readySecondaryTitle ?? "—"]
            markdown += "| " + (inputs + labels + actions).joined(separator: " | ") + " |\n"
        }
        try assertGolden("node-sheet.md", markdown)
    }

    @MainActor func testAccountOperationMatrix() throws {
        struct Row: Encodable {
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
        let config = AccountConfig(id: id, displayName: "示例账号", macAddress: "02:11:22:33:44:55",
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
        XCTAssertEqual(checking.disabledReason(.probe), "正在检测代理")
        XCTAssertTrue(checking.isEnabled(.network))
        XCTAssertEqual(refusing.disabledReason(.probe), runtime.lifecycleRefusal)
        overview.append(("检测中", checking))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try assertGolden("account-operation.json", String(decoding: try encoder.encode(rows), as: UTF8.self) + "\n")
        let header = "# 账号操作互斥\n\n| 状态 | 界面状态 | 可开始其他账号操作 | 可进入客机或修改共享 |\n| --- | --- | --- | --- |\n"
        try assertGolden("account-operation.md", header + rows.map {
            "| \($0.operation) | \($0.status) | \(bit($0.canBeginAnotherOperation)) | \(bit($0.canEnterGuest)) |\n"
        }.joined())
        let controls = OverviewSpec.Control.allCases
        let json = overview.map { name, spec in
            ["state": name, "refusal": spec.refusal ?? "—"].merging(controls.map { ($0.rawValue, bit(spec.isEnabled($0))) }) { $1 }
        }
        try assertGolden("overview.json", String(decoding: try encoder.encode(json), as: UTF8.self) + "\n")
        let controlTitles = controls.map(\.rawValue).joined(separator: " | ")
        let overviewHeader = "# 概览控件\n\n| 状态 | 账号拒绝原因 | \(controlTitles) |\n"
        let separator = "| --- | --- |" + String(repeating: " --- |", count: controls.count) + "\n"
        let overviewRows = overview.map { name, spec in
            let states = controls.map { bit(spec.isEnabled($0)) }.joined(separator: " | ")
            return "| \(name) | \(spec.refusal ?? "—") | \(states) |\n"
        }
        try assertGolden("overview.md", overviewHeader + separator + overviewRows.joined())
    }

    @MainActor func testNodeBindingTransitionMatrix() throws {
        struct Row: Encodable {
            let state: String
            let status: String
            let fixedNodePublished: Bool
        }
        let switching = AccountRuntime.fixedNodeBindingStatus
        let rows = [
            Row(state: "拆除 NAT 网卡", status: switching, fixedNodePublished: false),
            Row(state: "等待旧环境硬停确认", status: switching, fixedNodePublished: false),
            Row(state: "旧环境已停止，保存后启动", status: switching, fixedNodePublished: true),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try assertGolden("node-binding.json", String(decoding: try encoder.encode(rows), as: UTF8.self) + "\n")
        let header = "# 本机网络切换到固定节点\n\n| 状态 | 界面状态 | 已发布固定节点 |\n| --- | --- | --- |\n"
        try assertGolden("node-binding.md", header + rows.map {
            "| \($0.state) | \($0.status) | \(bit($0.fixedNodePublished)) |\n"
        }.joined())
    }

    @MainActor func testWorkspaceStartupMatrix() throws {
        struct Row: Encodable {
            let id: String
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
        let config = AccountConfig(id: AccountID("startup")!, displayName: "示例账号", macAddress: "02:11:22:33:44:55",
                                   cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA")
        try store.save(config)
        let runtime = AccountRuntime(config: config, store: store)
        defer { runtime.teardown(error: nil) }
        var rows: [Row] = []
        func record(_ id: String, _ state: String) {
            var start = "等待"
            runtime.start { result in
                switch result {
                case .success: start = "成功"
                case .failure: start = "start_failed"
                }
            }
            let banner: String
            switch WorkspaceBanner.pick(disconnected: runtime.showsDisconnect, error: runtime.lastError,
                                        oauthPending: false, startupError: runtime.guestStartupError) {
            case .startupError(let error), .error(let error): banner = error
            case .disconnect: banner = DisconnectBanner.title
            case .oauth: banner = "登录中"
            case nil: banner = "—"
            }
            let color = runtime.workspaceStatusDot
            let dot = color == Palette.grayDot ? "灰" : (color == Palette.red ? "红" : "绿")
            rows.append(.init(id: id, state: state, sidebar: runtime.workspaceSidebarStatus,
                              toolbar: runtime.workspaceToolbarStatus, dot: dot, halo: runtime.workspaceStatusHalo,
                              banner: banner, desktopOverlay: runtime.workspaceBootOverlay(for: .browser) != nil,
                              start: start))
            XCTAssertEqual(runtime.workspaceBootOverlay(for: .terminal), runtime.workspaceBootOverlay(for: .browser))
            XCTAssertNil(runtime.workspaceBootOverlay(for: .overview))
        }

        var deadline: (@MainActor () -> Void)?
        let normal = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        record("starting", "虚拟机正在开机")
        runtime.didStartMachine(for: normal, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        record("waiting", "已开机，等待服务应答")
        runtime.confirmGuestStartup(for: normal, desktopReady: false)
        record("desktop-loading", "服务已应答，桌面加载中")
        runtime.guest.onEvent?(.guiReady(width: 1280, height: 800))
        record("desktop-ready", "桌面已就绪")
        try XCTUnwrap(deadline)()
        runtime.teardown(error: nil)

        let slow = runtime.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        runtime.didStartMachine(for: slow, scheduleDeadline: { deadline = $0 }, connectGuest: {})
        try XCTUnwrap(deadline)()
        record("timeout", "服务应答超时")
        runtime.guest.onEvent?(.guiReady(width: 1280, height: 800))
        record("late-recovery", "同一实例迟到恢复")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try assertGolden("workspace-startup.json", String(decoding: try encoder.encode(rows), as: UTF8.self) + "\n")
        let header = """
            # 账号启动状态

            由 UXMatrixTests 生成。示例为离线账号，固定节点断开时横幅为「\(DisconnectBanner.title)」。横幅优先级由 UXSnapshotTests 校验。

            | 启动状态 | 侧栏 | 工具栏 | 状态点 | 横幅 | 浏览器与终端遮罩 | 新的 cch start 请求 |
            | --- | --- | --- | --- | --- | --- | --- |

            """
        let lines = rows.map {
            "| \($0.state) | \($0.sidebar) | \($0.toolbar) | \($0.dot) | \($0.banner) | \($0.desktopOverlay ? "显示" : "—") | \($0.start) |"
        }
        try assertGolden("workspace-startup.md", header + lines.joined(separator: "\n") + "\n")
    }

    @MainActor func testAccountEntryMatrix() throws {
        struct Row: Encodable {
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
        try assertSheetMatrix("account-entry", title: "新建与恢复账号顶栏", rows: rows,
                              headers: ["阶段", "标题", "右侧入口", "左侧返回"]) {
            [$0.id, $0.spec.title, $0.spec.restoreLink ?? "—", $0.spec.backLabel ?? "—"]
        }
    }

    private struct RestoreRow: Encodable {
        let id: String
        let spec: RestoreSheetSpec
        var nodeLine: String? = nil
        var duplicateNote: String? = nil
        var failedNodeNote: String? = nil
    }

    private var restoreRows: [RestoreRow] {
        let inspected = BackupUXFixture.inspected()
        let preview = RestoreSheetSpec.derive(phase: .preview(inspected))
        let probes: [(String, RestoreFlow.ProbeState)] = [
            ("preview-checking", .checking), ("preview-ok", .passed(BackupUXFixture.probe)),
            ("preview-failed", .failed("检测失败：代理用户名或密码错误")),
        ]
        return [
            .init(id: "pick-file", spec: .derive(phase: .pickFile)),
            .init(id: "inspecting", spec: .derive(phase: .inspecting(.init(stage: .decrypting(completedBytes: 10, totalBytes: 20))))),
            .init(id: "preview-no-secret", spec: preview),
        ] + probes.map { id, state in
            .init(id: id, spec: preview, nodeLine: state.nodeLine(endpoint: inspected.endpointPreview),
                  failedNodeNote: state.failed ? RestoreSheetSpec.failedNodeNote : nil)
        } + [
            .init(id: "preview-duplicate", spec: preview,
                  nodeLine: RestoreFlow.ProbeState.passed(BackupUXFixture.probe).nodeLine(endpoint: inspected.endpointPreview),
                  duplicateNote: NodeSheetSpec.duplicateNote("已有账号")),
            .init(id: "restoring", spec: .derive(phase: .restoring(inspected, .init(stage: .creatingAccount)))),
            .init(id: "failed-inspect", spec: .derive(phase: .failed("口令错误或备份文件已损坏", nil))),
            .init(id: "failed-before-create", spec: .derive(phase: .failed("账号名称不能为空", inspected))),
            .init(id: "failed-after-create", spec: .derive(phase: .createdIncomplete(BackupUXFixture.id, "恢复未完成"))),
            .init(id: "done-pending", spec: .derive(phase: .ready(BackupUXFixture.id, restoredBrowser: true), pendingNode: true)),
            .init(id: "done-browser", spec: .derive(phase: .ready(BackupUXFixture.id, restoredBrowser: true))),
            .init(id: "done-claude-only", spec: .derive(phase: .ready(BackupUXFixture.id, restoredBrowser: false))),
        ]
    }

    func testRestoreMatrix() throws {
        try assertSheetMatrix("restore", title: "恢复备份", rows: restoreRows,
                              headers: ["阶段", "主动作", "次动作", "取消", "节点行", "同 IP 提示", "失效处理", "浏览器提示"]) {
            [$0.id, $0.spec.primaryTitle ?? "—", $0.spec.secondaryTitle ?? "—", bit($0.spec.hasCancel), $0.nodeLine ?? "—",
             $0.duplicateNote ?? "—", $0.failedNodeNote != nil ? "恢复后重绑" : "—", $0.spec.browserNote ?? "—"]
        }
    }

    func testExportMatrix() throws {
        struct Row: Encodable {
            let id: String
            let mode: NetworkMode
            let needsBinding: Bool
            let spec: ExportSheetSpec
        }
        let states: [(String, ExportBackupSheet.Phase, String?, Bool)] = [
            ("form", .form, nil, false), ("busy", .form, "正在重置", false), ("stopping", .form, nil, true),
            ("working", .working(.init(stage: .preparingVM)), nil, false),
            ("failed", .failed("导出失败"), nil, false),
            ("done", .done(URL(fileURLWithPath: "/tmp/example.cchbackup")), nil, false),
        ]
        let networks: [(String, NetworkMode, Bool)] = [
            ("fixedNode", .fixedNode, false), ("pendingFixedNode", .fixedNode, true),
            ("hostDirect", .hostDirect, false), ("offline", .offline, false),
        ]
        var rows: [Row] = []
        for (net, mode, needsBinding) in networks {
            for (name, phase, refusal, stopping) in states {
                let spec = ExportSheetSpec.derive(phase: phase, mode: mode, needsBinding: needsBinding,
                                                  lifecycleRefusal: refusal, stopping: stopping)
                // Issue #176: only a bound fixed node carries connection details into the backup, and only the form says so.
                let carriesNode = mode == .fixedNode && !needsBinding
                XCTAssertEqual(ExportSheetSpec.includesNodeSecret(mode: mode, needsBinding: needsBinding), carriesNode, net)
                if case .form = phase, carriesNode {
                    XCTAssertEqual(spec.nodeNote, ExportSheetSpec.nodeSecretNote, "\(net)-\(name)")
                } else {
                    XCTAssertNil(spec.nodeNote, "\(net)-\(name)")
                }
                rows.append(Row(id: "\(net)-\(name)", mode: mode, needsBinding: needsBinding, spec: spec))
            }
        }
        try assertSheetMatrix("export", title: "导出备份", rows: rows,
                              headers: ["状态", "主动作", "次动作", "取消", "禁用原因", "备份内容提示"]) {
            [$0.id, $0.spec.primaryTitle ?? "—", $0.spec.secondaryTitle ?? "—", bit($0.spec.hasCancel), $0.spec.refusal ?? "—",
             $0.spec.nodeNote ?? "—"]
        }
    }

    @MainActor func testConfirmationCopyMatrix() throws {
        struct Row: Encodable {
            let surface: String
            let title: String?
            let message: String
            let action: String?
            let secondaryAction: String?
        }
        let rows = [
            Row(surface: "关机", title: DialogsModifier.shutdownTitle("示例账号"), message: DialogsModifier.shutdownMessage,
                action: DialogsModifier.shutdownAction, secondaryAction: nil),
            Row(surface: "重置环境", title: nil, message: DialogsModifier.resetMessage,
                action: "重置", secondaryAction: DialogsModifier.resetBackupAction),
            Row(surface: "选择共享文件夹", title: nil, message: AppModel.folderChooserAccessMessage,
                action: nil, secondaryAction: nil),
            Row(surface: "通用错误", title: DialogsModifier.errorTitle, message: "重启失败：…",
                action: "好", secondaryAction: nil),
        ]
        try assertSheetMatrix("confirmations", title: "操作确认文案", rows: rows,
                              headers: ["界面", "标题", "文案", "主动作", "次动作"]) {
            [$0.surface, $0.title ?? "—", $0.message, $0.action ?? "—", $0.secondaryAction ?? "—"]
        }
    }

    /// 账号「…」菜单: every state keeps the same rows, disables what cannot run with a reason, and never
    /// starts, ends or doubles a separator (Issue #150 n: the dangling line under 删除…).
    func testMoreMenuMatrix() throws {
        struct Row: Encodable {
            let id: String
            let vmState: String
            let lifecycleRefusal: String?
            let cliInstalled: Bool
            let isDefault: Bool
            let spec: MoreMenuSpec
        }
        let states: [(String, AccountRuntime.VMState)] = [("stopped", .stopped), ("starting", .starting),
                                                          ("running", .running), ("stopping", .stopping)]
        let refusal = "正在重启账号环境"
        var rows: [Row] = []
        for (stateName, vmState) in states {
            for lifecycleRefusal in [nil, refusal] {
                for cliInstalled in [false, true] {
                    for isDefault in [false, true] {
                        // 设为默认 needs the cch command (and 2+ accounts, assumed here).
                        let spec = MoreMenuSpec.derive(vmState: vmState, lifecycleRefusal: lifecycleRefusal,
                                                       operationStatus: lifecycleRefusal, cliInstalled: cliInstalled,
                                                       attachCommand: "cch attach claude", showsDefaultControls: cliInstalled,
                                                       isDefault: isDefault)
                        let id = [stateName, lifecycleRefusal == nil ? "idle" : "busy", cliInstalled ? "cli" : "nocli",
                                  isDefault ? "default" : "other"].joined(separator: "-")
                        rows.append(Row(id: id, vmState: stateName, lifecycleRefusal: lifecycleRefusal,
                                        cliInstalled: cliInstalled, isDefault: isDefault, spec: spec))
                    }
                }
            }
        }
        for row in rows {
            let spec = row.spec
            XCTAssertTrue(spec.separatorsAreWellFormed, row.id)
            let kinds = spec.entries.filter { if case .status = $0 { return false }; return true }
            XCTAssertNotEqual(kinds.first, .separator, row.id)
            XCTAssertNotEqual(kinds.last, .separator, row.id)
            for (a, b) in zip(kinds, kinds.dropFirst()) {
                XCTAssertFalse(a == .separator && b == .separator, "\(row.id): two separators in a row")
            }
            let actions = spec.items.map(\.action)
            XCTAssertEqual(actions.last, .delete, row.id)
            for always in [MoreMenuSpec.Action.restart, .exportBackup, .reset, .delete] {
                XCTAssertTrue(actions.contains(always), "\(row.id): \(always) is disabled, never hidden")
            }
            XCTAssertEqual(actions.contains(.copyCommand), row.cliInstalled, row.id)
            XCTAssertEqual(actions.contains(.setDefault), row.cliInstalled && !row.isDefault, row.id)
            for item in spec.items where !item.isEnabled {
                XCTAssertFalse(item.disabledReason?.isEmpty ?? true, "\(row.id): \(item.title) says why")
            }
            if let refusal = row.lifecycleRefusal {
                XCTAssertEqual(spec.entries.first, .status(refusal), row.id)
                for item in spec.items where [.restart, .exportBackup, .reset, .delete].contains(item.action) {
                    XCTAssertEqual(item.disabledReason, refusal, "\(row.id): \(item.title)")
                }
            }
            let restart = try XCTUnwrap(spec.items.first { $0.action == .restart })
            XCTAssertEqual(restart.isEnabled, row.vmState == "running" && row.lifecycleRefusal == nil, row.id)
        }
        XCTAssertEqual(MoreMenuSpec.width, 248)
        XCTAssertEqual(MoreMenuSpec.join([[], [], []]), [])
        let one = MoreMenuSpec.Item(action: .delete, title: "删除…")
        XCTAssertEqual(MoreMenuSpec.join([[], [one], [], [one], []]), [.item(one), .separator, .item(one)])

        try assertSheetMatrix("more-menu", title: "账号菜单", rows: rows,
                              headers: ["状态", "顶部状态", "菜单项（[ ] 为禁用及原因，— 为分割线）"]) { row in
            let status = row.spec.entries.compactMap { if case .status(let s) = $0 { return s }; return nil }.first ?? "—"
            let items = row.spec.entries.compactMap { entry -> String? in
                switch entry {
                case .status: return nil
                case .separator: return "—"
                case .item(let item): return item.disabledReason.map { "[\(item.title)：\($0)]" } ?? item.title
                }
            }
            return [row.id, status, items.joined(separator: " · ")]
        }
    }

    /// 概览's 网络 card: the button and the wizard it opens for every network state.
    @MainActor func testOverviewActionsMatrix() throws {
        struct Row: Encodable {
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
            AccountConfig(id: id, displayName: "示例账号", macAddress: "02:11:22:33:44:55",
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
                       claudeCard: { spec in spec.login ? "登录" : spec.text }(
                           ClaudeCardSpec.derive(status: nil, vmState: .stopped, mode: config.network,
                                                 needsBinding: needsBinding, loadError: nil)),
                       stoppedPage: "\(StoppedPage.title(needsBinding: needsBinding)) · \(StoppedPage.button(needsBinding: needsBinding))")
        }
        for row in rows {
            // §9: wherever a proxy is still missing the button reads 绑定代理 and opens 绑定代理.
            let binds = row.id != "fixedNode"
            XCTAssertEqual(row.action.title, binds ? "绑定代理" : "更换", row.id)
            XCTAssertEqual(row.wizardTitle, binds ? "绑定代理" : "更换代理", row.id)
            XCTAssertEqual(row.action.primary, row.id.hasPrefix("pendingFixedNode"), row.id)
            // A pending proxy account cannot start or log in: every page points at 绑定代理 instead.
            let pending = row.id.hasPrefix("pendingFixedNode")
            XCTAssertEqual(row.stoppedPage, pending ? "待绑定代理 · 绑定代理" : "环境已关机 · 启动", row.id)
            XCTAssertEqual(row.claudeCard == "登录", !(pending || row.mode == .offline), row.id)
            // 未联网 is said once, on the 网络 card.
            XCTAssertFalse(row.claudeCard.contains("未联网"), row.id)
        }
        try assertSheetMatrix("overview-actions", title: "概览 · 网络卡片按钮", rows: rows,
                              headers: ["状态", "网络模式", "按钮", "主按钮", "向导", "向导标题", "Claude 卡片提示"]) {
            [$0.id, $0.mode.rawValue, $0.action.title, bit($0.action.primary), $0.wizardFlavor, $0.wizardTitle, $0.claudeCard]
        }
    }

    /// 概览「Claude 账号」card (docs/ux/README.md「概览 Claude 卡片」, Issues #161 / #169): Claude Code wins, a
    /// browser session (with its email and plan when guestd could verify them) shows only while running, and
    /// neither a stopped nor an offline account loses its gate.
    func testClaudeCardMatrix() throws {
        struct Row: Encodable {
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
        ]
        let gates: [(String, NetworkMode, Bool)] = [
            ("fixedNode", .fixedNode, false), ("hostDirect", .hostDirect, false),
            ("offline", .offline, false), ("pendingFixedNode", .fixedNode, true),
        ]
        let states: [(String, AccountRuntime.VMState)] = [
            ("stopped", .stopped), ("starting", .starting), ("running", .running), ("stopping", .stopping),
        ]
        var rows: [Row] = []
        for (gate, mode, needsBinding) in gates {
            for (state, vmState) in states {
                for (name, status) in statuses {
                    let spec = ClaudeCardSpec.derive(status: status, vmState: vmState, mode: mode,
                                                     needsBinding: needsBinding, loadError: nil)
                    rows.append(Row(id: "\(gate)-\(state)-\(name)", gate: gate, vmState: state,
                                    loggedIn: status.map { $0.loggedIn ? "1" : "0" } ?? "—",
                                    browserLoggedIn: status.map { $0.browserLoggedIn ? "1" : "0" } ?? "—",
                                    header: spec.header ?? "—", text: spec.text, badge: spec.badge ?? "—",
                                    login: spec.login))
                    let gated = mode == .offline || needsBinding
                    if gated {
                        XCTAssertEqual(spec, .init(body: .note(ClaudeCardSpec.offlineHint), login: false))
                    } else if status?.loggedIn == true {
                        XCTAssertEqual(spec, .init(body: .account, login: false))
                    } else if vmState == .stopped {
                        // A cached browser session must never hide the button that boots a stopped account.
                        XCTAssertEqual(spec, .init(body: .note(ClaudeCardSpec.stopped), login: true))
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
        let fixed = { (status: ClaudeStatus?, error: String?) in
            ClaudeCardSpec.derive(status: status, vmState: .running, mode: .fixedNode, needsBinding: false, loadError: error)
        }
        XCTAssertEqual(fixed(nil, nil), .init(body: .note("正在读取…"), login: false))
        XCTAssertEqual(fixed(nil, "读取失败"), .init(body: .note("读取失败"), login: false))
        XCTAssertEqual(fixed(statuses[3].1, nil), .init(body: .browserSession, login: false))
        XCTAssertEqual(fixed(statuses[4].1, nil), .init(body: .browserSession, login: false,
                                                        browserEmail: alice, browserPlan: "Max"))
        XCTAssertEqual(fixed(statuses[8].1, nil), .init(body: .note("未登录"), login: true))
        XCTAssertEqual(fixed(statuses[9].1, nil), .init(body: .note("未登录"), login: true))
        try assertSheetMatrix("claude-card", title: "概览 · Claude 卡片", rows: rows,
                              headers: ["状态", "门控", "虚拟机", "CC 登录", "浏览器登录", "右上角", "卡片主体", "档位胶囊",
                                        "登录按钮"]) {
            [$0.id, $0.gate, $0.vmState, $0.loggedIn, $0.browserLoggedIn, $0.header, $0.text, $0.badge, bit($0.login)]
        }
    }

    /// One word per thing across the sidebar, toolbar, banners, scrims, menus and alerts (docs/ux/README.md §9).
    func testTerminologyMatrix() throws {
        struct Row: Encodable {
            let concept: String
            let surface: String
            let text: String
        }
        let paused = AccountPhase.pausedDisconnected.label
        let rows = [
            Row(concept: "独立代理失联", surface: "侧栏 / 工具栏 / 菜单栏", text: paused),
            Row(concept: "独立代理失联", surface: "浏览器遮罩", text: paused),
            Row(concept: "独立代理失联", surface: "工作区横幅", text: DisconnectBanner.title),
            Row(concept: "关闭账号环境", surface: "工具栏开关 / 侧栏右键", text: PowerControlSpec.title(.running)),
            Row(concept: "关闭账号环境", surface: "未响应横幅", text: PowerControlSpec.title(.running)),
            Row(concept: "关闭账号环境", surface: "确认框", text: DialogsModifier.shutdownAction),
            Row(concept: "账号环境已关机", surface: "浏览器 / 终端", text: StoppedPage.title),
            Row(concept: "给账号加代理", surface: "概览网络卡片", text: OverviewSpec.networkAction(mode: .offline, needsBinding: false).title),
            Row(concept: "给账号加代理", surface: "恢复完成页", text: RestoreSheetSpec.derive(phase: .ready(BackupUXFixture.id, restoredBrowser: false), pendingNode: true).primaryTitle ?? "—"),
            Row(concept: "通用错误", surface: "错误弹窗标题", text: DialogsModifier.errorTitle),
        ]
        XCTAssertEqual(paused, "已暂停联网")
        XCTAssertTrue(DisconnectBanner.title.hasSuffix(paused))
        XCTAssertEqual(Set(rows.filter { $0.concept == "关闭账号环境" }.map(\.text)), ["关机"])
        XCTAssertEqual(Set(rows.filter { $0.concept == "给账号加代理" }.map(\.text)), ["绑定代理"])
        try assertSheetMatrix("terminology", title: "术语一致性", rows: rows, headers: ["概念", "界面", "用语"]) {
            [$0.concept, $0.surface, $0.text]
        }
    }

    func testProxySheetLanguageMatrix() throws {
        struct Row: Encodable {
            let language: String
            let context: String
            let relay: Bool
            let title: String
            let modes: [String]
            let description: String?
            let warning: String?
            let fields: [String]
        }
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/en.lproj")
        let english = try XCTUnwrap(Bundle(url: resources))
        let contexts: [(String, NodeWizard.Flavor, NetworkMode)] = [
            ("new-proxy", .new, .fixedNode), ("new-mac", .new, .hostDirect), ("new-offline", .new, .offline),
            ("bind-mac", .upgrade, .fixedNode), ("bind-offline", .configure, .fixedNode), ("change-proxy", .replace, .fixedNode)
        ]
        var rows: [Row] = []
        for language in ["zh", "en"] {
            func text(_ key: String) -> String {
                language == "en" ? english.localizedString(forKey: key, value: key, table: nil) : key
            }
            for (context, flavor, mode) in contexts {
                let spec = NodeSheetSpec.derive(.init(flavor: flavor, netMode: mode, phase: .edit))
                for relay in mode == .fixedNode ? [false, true] : [false] {
                    var fields = flavor == .new ? [text("名称")] : []
                    if mode == .fixedNode {
                        fields += [text("代理链接"), text("粘贴代理链接，或 IP:端口:用户名:密码"), text("高级：经中转连接")]
                        if relay { fields += [text("中转代理"), text("粘贴中转代理链接（如 vless://、trojan://）"), text("连接顺序：本机 → 中转代理 → 代理链接（最终 IP）")] }
                    }
                    let row = Row(language: language, context: context, relay: relay, title: text(spec.title),
                                  modes: spec.showModePicker ? NodeSheetSpec.modeOptions.map { text($0.title) } : [],
                                  description: spec.modeDescription.map(text), warning: spec.warning.map(text), fields: fields)
                    if language == "en" {
                        let copy = [row.title] + row.modes + row.fields + [row.description, row.warning].compactMap { $0 }
                        XCTAssertTrue(copy.allSatisfy { $0.range(of: "[\\p{Han}]", options: .regularExpression) == nil }, "Untranslated English UI: \(context)")
                    }
                    rows.append(row)
                }
            }
        }
        try assertSheetMatrix("proxy-sheet-language", title: "代理弹窗语言（仅侧栏底部切换）", rows: rows,
                              headers: ["语言", "入口", "中转展开", "标题", "网络选项", "说明", "安全警示", "字段与提示"]) {
            [$0.language, $0.context, $0.relay ? "是" : "否", $0.title, $0.modes.joined(separator: " / "),
             $0.description ?? "—", $0.warning ?? "—", $0.fields.joined(separator: " / ")]
        }
    }

    func testWorkspaceSchemeAMatrix() throws {
        struct Row: Encodable {
            let state: String
            let pending: Bool
            let busy: Bool
            let screen: WorkspaceScreenSpec
        }
        let states: [(String, AccountRuntime.VMState)] = [("stopped", .stopped), ("starting", .starting), ("running", .running), ("stopping", .stopping)]
        let rows = states.flatMap { name, state in
            (0..<4).map { flags in
                let pending = flags & 1 != 0, busy = flags & 2 != 0
                return Row(state: name, pending: pending, busy: busy,
                           screen: .derive(vmState: state, needsBinding: pending, lifecycleRefusal: busy ? "正在重置…" : nil))
            }
        }
        XCTAssertTrue(rows.filter(\.busy).allSatisfy { $0.screen.powerDisabledReason != nil })
        XCTAssertTrue(rows.filter { $0.state == "stopping" }.allSatisfy { $0.screen.powerDisabledReason != nil })
        XCTAssertTrue(rows.filter { $0.pending && $0.state == "stopped" }.allSatisfy { $0.screen.powerDisabledReason != nil })
        XCTAssertEqual(WorkspaceScreenSpec.derive(vmState: .running, needsBinding: false, lifecycleRefusal: nil).status, "运行中")
        XCTAssertFalse(WorkspaceScreenSpec.usesTwoColumns(width: 579))
        XCTAssertTrue(WorkspaceScreenSpec.usesTwoColumns(width: 580))
        let timeout = WorkspaceScreenSpec.derive(vmState: .running, needsBinding: false, lifecycleRefusal: nil, startupStatus: "未响应")
        XCTAssertEqual(timeout.status, "未响应")
        XCTAssertEqual(timeout.englishStatus, "Not responding")
        XCTAssertFalse(timeout.isRunning)
        let waiting = WorkspaceScreenSpec.derive(vmState: .running, needsBinding: false, lifecycleRefusal: nil,
                                                startupStatus: "正在启动…", awaitingGuestStartup: true)
        XCTAssertEqual(waiting.englishStatus, "Starting…")
        XCTAssertFalse(waiting.isRunning)
        let disconnected = WorkspaceScreenSpec.derive(vmState: .running, needsBinding: false, lifecycleRefusal: nil, disconnected: true)
        XCTAssertEqual(disconnected.status, AccountPhase.pausedDisconnected.label)
        try assertSheetMatrix("workspace-scheme-a", title: "方案 A 工作区标题与电源门控", rows: rows + [
            Row(state: "waiting-for-guest", pending: false, busy: false, screen: waiting),
            Row(state: "guest-timeout", pending: false, busy: false, screen: timeout)
        ],
                              headers: ["电源状态", "待绑定", "账号操作中", "状态标签", "电源动作", "禁用原因"]) {
            [$0.state, $0.pending ? "是" : "否", $0.busy ? "是" : "否", $0.screen.status, $0.screen.powerTitle, $0.screen.powerDisabledReason ?? "—"]
        }
    }

    func testFirstUseCompletionMatrix() throws {
        struct Row: Encodable {
            let hasAccounts: Bool
            let runtimeReady: Bool
            let hasDraft: Bool
            let screen: FirstUseScreenSpec
        }
        let rows = (0..<8).map { flags in
            let accounts = flags & 1 != 0, ready = flags & 2 != 0, draft = flags & 4 != 0
            return Row(hasAccounts: accounts, runtimeReady: ready, hasDraft: draft,
                       screen: .derive(hasAccounts: accounts, hasDraft: draft))
        }
        XCTAssertTrue(rows.filter(\.hasAccounts).allSatisfy { !$0.screen.showsGuide })
        XCTAssertTrue(rows.filter { !$0.hasAccounts }.allSatisfy { $0.screen.showsGuide })
        XCTAssertTrue(rows.filter { !$0.hasAccounts && !$0.hasDraft }.allSatisfy { !$0.screen.startsAtConfiguration })
        try assertSheetMatrix("first-use-completion", title: "无账号引导与运行环境复用", rows: rows,
                              headers: ["已有账号", "环境就绪", "保留草稿", "显示引导", "继续环境设置"]) {
            [$0.hasAccounts, $0.runtimeReady, $0.hasDraft, $0.screen.showsGuide, $0.screen.startsAtConfiguration].map { $0 ? "是" : "否" }
        }
    }

    func testAccountNameLanguageMatrix() throws {
        struct Row: Encodable {
            let language: String
            let typed: String
            let existing: [String]
            let placeholder: String
            let displayName: String
            let error: String?
        }
        let cases: [(String, String, [String])] = [
            ("zh", "", []), ("en", "", []), ("en", "", ["account 2"]),
            ("en", "自定义工作", []), ("zh", "My Work", []),
            ("en", String(repeating: "x", count: 41), []),
            ("en", "Work", ["Work"]), ("zh", "工作", ["工作"])
        ]
        let rows = cases.map { language, typed, existing in
            let prefix = language == "en" ? "Account" : "账号"
            return Row(language: language, typed: typed, existing: existing,
                       placeholder: NodeWizard.displayName(typed: "", existing: existing, defaultPrefix: prefix),
                       displayName: NodeWizard.displayName(typed: typed, existing: existing, defaultPrefix: prefix),
                       error: NodeWizard.nameError(typed: typed, existing: existing, english: language == "en"))
        }
        try assertSheetMatrix("account-name-language", title: "账号名称本地化", rows: rows,
                              headers: ["语言", "输入", "占位提示", "实际名称", "校验提示"]) {
            [$0.language, $0.typed.isEmpty ? "（空）" : $0.typed, $0.placeholder, $0.displayName, $0.error ?? "—"]
        }
    }

    func testOnboardingMatrix() throws {
        let rows = OnboardingSpec.Surface.allCases.flatMap { surface in
            OnboardingSpec.Slide.allCases.map { slide in
                OnboardingSpec.derive(surface: surface, slide: slide)
            }
        }
        XCTAssertEqual(OnboardingSpec.Slide.allCases.map(\.tabTitle), ["多开不串号", "网络怎么选", "怎么开始用"])
        for row in rows {
            switch row.surface {
            case .setup:
                XCTAssertNil(row.primaryActionTitle)
                XCTAssertNil(row.secondaryActionTitle)
                XCTAssertNil(row.docsLinkTitle)
            case .welcome:
                XCTAssertEqual(row.primaryActionTitle, "新建账号")
                XCTAssertEqual(row.secondaryActionTitle, "从备份恢复…")
                XCTAssertNil(row.docsLinkTitle)
            case .guideSheet:
                XCTAssertEqual(row.primaryActionTitle, "好")
                XCTAssertNil(row.secondaryActionTitle)
                XCTAssertEqual(row.docsLinkTitle, "完整说明")
            }
            if row.slide == .network {
                XCTAssertEqual(row.networkCards.map(\.title), ["独立代理", "本机网络"])
                XCTAssertNotNil(row.footnote)
            } else {
                XCTAssertEqual(row.bullets.count, 3)
            }
        }
        try assertSheetMatrix("onboarding", title: "三页新手引导与使用说明", rows: rows,
                              headers: ["容器", "页签", "主标题", "左入口", "次动作", "主动作"]) { row in
            [row.surface.rawValue, row.slide.tabTitle, row.headline,
             row.docsLinkTitle ?? "—", row.secondaryActionTitle ?? "—", row.primaryActionTitle ?? "—"]
        }
    }

    private func assertSheetMatrix<Row: Encodable>(
        _ name: String, title: String, rows: [Row], headers: [String], values: (Row) -> [String]
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try assertGolden(name + ".json", String(decoding: try encoder.encode(rows), as: UTF8.self) + "\n")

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
        }
    }

    func testSetupButtonsUseShortLabels() {
        XCTAssertEqual(SetupScreenSpec.derive(.init(surface: .page, needsSetup: true)).primaryTitle, "下载")
        XCTAssertEqual(SetupScreenSpec.derive(.init(surface: .sheet, needsSetup: false, updating: true)).primaryTitle, "更新")
        XCTAssertEqual(SetupScreenSpec.derive(.init(surface: .page, needsSetup: true, failed: true)).primaryTitle, "重试")
        XCTAssertEqual(SetupScreenSpec.cancelTitle, "取消")
    }

    func testNodeSheetCopyAcrossMatrix() throws {
        let titles = ["new": "新建账号", "replace": "更换代理", "upgrade": "绑定代理",
                      "configure": "绑定代理", "pending-fixed-node": "绑定代理"]
        let lockWarning = "绑定后只通过代理上网：代理断开就暂停联网，也不能再改回本机网络。"
        let configureWarning = "绑定后只通过代理上网：代理断开就暂停联网，也不能再改回离线或本机网络。"
        let warnings = ["replace": "更换地区可能触发风控", "upgrade": lockWarning,
                        "configure": configureWarning, "pending-fixed-node": configureWarning]
        for row in UXMatrix.node {
            let spec = row.spec
            let id = "\(row.flavor)/\(row.netMode.rawValue)/\(row.phase)"
            XCTAssertEqual(spec.title, titles[row.flavor], id)
            let bindsExisting = ["upgrade", "configure", "pending-fixed-node"].contains(row.flavor)
            let warns = row.phase == "edit" || (row.phase == "passed" && bindsExisting)
            XCTAssertEqual(spec.warning, warns ? warnings[row.flavor] : nil, id)
            let apply = ["new": "创建", "replace": "应用", "configure": "绑定", "pending-fixed-node": "绑定",
                         "upgrade": row.willRestart ? "重启并绑定" : "绑定"]
            XCTAssertEqual(spec.applyTitle, row.phase == "passed" ? apply[row.flavor] : nil, id)
            XCTAssertEqual(spec.showModePicker, row.flavor == "new" && row.phase == "edit", id)
            XCTAssertEqual(spec.modeDescription,
                           spec.showModePicker ? NodeSheetSpec.modeDescription(for: row.netMode) : nil, id)
            XCTAssertEqual(spec.secondaryTitle, ["checking": "取消", "passed": "返回"][row.phase], id)
            XCTAssertEqual(spec.duplicateNote, row.duplicateIP ? "与「已有账号」IP 相同" : nil, id)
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
                        XCTAssertEqual(spec.getNodeLinkTitle, expectsLink ? "获取独享代理" : nil,
                                       "\(flavor)/\(netMode.rawValue)/\(phase)/hasExitText=\(hasExitText)")
                    }
                }
            }
        }
        let url = NodeSheetSpec.cloudNodesURL
        XCTAssertEqual(url.absoluteString, "https://cchouse.app/cloud")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "cchouse.app")
        XCTAssertEqual(url.path, "/cloud")
        XCTAssertNil(url.query)
        XCTAssertNil(url.fragment)
    }

    func testNodeSheetHighLatencyNoteIsLimitedToPassedState() {
        let rows = UXMatrix.node.filter { $0.latencyMs != nil }
        XCTAssertEqual(rows.compactMap(\.latencyMs), [2499, 2500])
        XCTAssertNil(rows.first?.spec.latencyNote)
        XCTAssertEqual(rows.last?.spec.latencyNote,
                       "延迟较高（2500ms），运行中易触发断线保护；经中转连接时建议换用更近的中转代理。")
        for phase: NodeWizard.Phase in [.edit, .checking, .failed("检查失败")] {
            XCTAssertNil(NodeSheetSpec.derive(.init(flavor: .new, netMode: .fixedNode, phase: phase,
                                                   latencyMs: 2500)).latencyNote)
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
        XCTAssertEqual(NodeSheetSpec.modeOptions.map(\.title), ["独立代理", "本机网络", "离线"])
        XCTAssertEqual(model.onboardingSlide, .isolation)
        let fresh = SetupScreenSpec.derive(.init(surface: .page, needsSetup: true))
        XCTAssertFalse(fresh.autoStart, "A fresh install must wait for explicit download consent")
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

enum BackupUXFixture {
    static let id = AccountID("audit")!
    static let probe = AccountConfig.Probe(ip: "198.51.100.42", location: "Boston", isp: "Example",
                                           latencyMs: 148, checkedAt: .distantPast)

    static func inspected(root: URL = URL(fileURLWithPath: "/tmp"), browser: Bool = true) -> AccountBackupCoordinator.InspectedBackup {
        let staging = root.appendingPathComponent("backup-stage-restore-example")
        return .init(manifest: .init(source: .init(appVersion: "0.1.11", chromiumMajor: 156),
                                     account: .init(suggestedID: id, displayName: "恢复示例", cpus: 2, memoryMiB: 2048,
                                                    network: .fixedNode, fixedNodeLocked: true, clipboardSync: false,
                                                    sharedFolderNames: ["notes", "workspace"]),
                                     contents: .init(hasProxySecret: true, hasClaudeState: browser, hasBrowserState: browser)),
                     createdAt: Date(timeIntervalSinceNow: -3 * 86_400),
                     secret: .init(exit: "socks5://preview-user:preview-password@192.0.2.10:1080"),
                     stagingDir: staging, claudeArchiveURL: browser ? staging.appendingPathComponent("claude-home.tgz") : nil,
                     browserArchiveURL: browser ? staging.appendingPathComponent("chromium-profile.tgz") : nil)
    }
}
