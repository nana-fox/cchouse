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
    let phase: String
    let willRestart: Bool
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
        let flavors: [(String, NodeWizard.Flavor)] = [
            ("new", .new), ("replace", .replace), ("upgrade", .upgrade), ("configure", .configure),
        ]
        let phases: [(String, NodeWizard.Phase)] = [
            ("edit", .edit), ("checking", .checking), ("failed", .failed("检查失败")),
            ("passed", .passed), ("building", .building(0.5, "正在创建")),
            ("ready", .ready(AccountID("example")!)),
        ]
        return flavors.flatMap { flavorName, flavor in
            NodeSheetSpec.modeOrder.flatMap { mode in
                phases.flatMap { phaseName, phase in
                    let restartStates = flavor == .upgrade && phase == .passed ? [false, true] : [false]
                    return restartStates.map { willRestart in
                        NodeRow(flavor: flavorName, netMode: mode, phase: phaseName, willRestart: willRestart,
                                spec: .derive(.init(flavor: flavor, netMode: mode, phase: phase, willRestart: willRestart)))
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

        | 状态 | 需要准备 | 有新版 | 工作中 | 失败 | 暂停 | 有断点 | 标题 | 主按钮 | 自动开始 | 可新建账号 |
        | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |

        """
        for row in rows {
            let s = row.snapshot
            let spec = row.spec
            let input = [s.needsSetup, s.updating, s.working, s.failed, s.paused, s.hasPartial].map(bit)
            let output = [spec.title, spec.primaryTitle, bit(spec.autoStart), bit(spec.newAccountEnabled)]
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
        # 节点向导矩阵

        由 UXMatrixTests 生成。默认网络模式为 `\(NodeSheetSpec.defaultNetMode.rawValue)`。选项顺序为 \(options)。

        | 用途 | 网络模式 | 阶段 | 会重启 | 标题 | 显示模式选择 | 提示 | 确认按钮 | 完成页主按钮 | 完成页次按钮 |
        | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |

        """
        for row in rows {
            let spec = row.spec
            let columns = [row.flavor, row.netMode.rawValue, row.phase, bit(row.willRestart), spec.title, bit(spec.showModePicker),
                           spec.warning ?? "—", spec.applyTitle ?? "—", spec.readyPrimaryTitle ?? "—", spec.readySecondaryTitle ?? "—"]
            markdown += "| " + columns.joined(separator: " | ") + " |\n"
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
        XCTAssertEqual(checking.disabledReason(.probe), "正在检测节点")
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
            case .disconnect: banner = "节点已断开"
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

            由 UXMatrixTests 生成。示例为离线账号。横幅优先级由 UXSnapshotTests 校验。

            | 启动状态 | 侧栏 | 工具栏 | 状态点 | 横幅 | 浏览器与终端遮罩 | 新的 cch start 请求 |
            | --- | --- | --- | --- | --- | --- | --- |

            """
        let lines = rows.map {
            "| \($0.state) | \($0.sidebar) | \($0.toolbar) | \($0.dot) | \($0.banner) | \($0.desktopOverlay ? "显示" : "—") | \($0.start) |"
        }
        try assertGolden("workspace-startup.md", header + lines.joined(separator: "\n") + "\n")
    }

    @MainActor func testConfirmationCopyMatrix() throws {
        struct Row: Encodable {
            let surface: String
            let message: String
        }
        let rows = [
            Row(surface: "重置环境", message: DialogsModifier.resetMessage),
            Row(surface: "选择共享文件夹", message: AppModel.folderChooserAccessMessage),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try assertGolden("confirmations.json", String(decoding: try encoder.encode(rows), as: UTF8.self) + "\n")

        let header = "# 操作确认文案\n\n由 UXMatrixTests 生成。\n\n| 界面 | 文案 |\n| --- | --- |\n"
        let lines = rows.map { "| \($0.surface) | \($0.message) |" }
        try assertGolden("confirmations.md", header + lines.joined(separator: "\n") + "\n")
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
        let titles = ["new": "新建账号", "replace": "更换节点", "upgrade": "绑定固定节点", "configure": "绑定固定节点"]
        let lockWarning = "绑定后单向锁定，无法切回本机网络。"
        let warnings = ["replace": "更换地区可能触发风控", "upgrade": lockWarning,
                        "configure": "绑定后单向锁定，无法切回离线或本机网络。"]
        for row in UXMatrix.node {
            let spec = row.spec
            let id = "\(row.flavor)/\(row.netMode.rawValue)/\(row.phase)"
            XCTAssertEqual(spec.title, titles[row.flavor], id)
            let bindsExisting = row.flavor == "upgrade" || row.flavor == "configure"
            let warns = row.phase == "edit" || (row.phase == "passed" && bindsExisting)
            XCTAssertEqual(spec.warning, warns ? warnings[row.flavor] : nil, id)
            let apply = ["new": "创建", "replace": "应用", "configure": "绑定",
                         "upgrade": row.willRestart ? "重启并绑定" : "绑定"]
            XCTAssertEqual(spec.applyTitle, row.phase == "passed" ? apply[row.flavor] : nil, id)
            XCTAssertEqual(spec.showModePicker, row.flavor == "new" && row.phase == "edit", id)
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

    @MainActor func testFrozenDefaults() async throws {
        let root = URL(fileURLWithPath: "/tmp/cch-ux-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try AppModel(paths: CCHPaths(root: root))
        defer { model.shutdownControl() }
        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)

        XCTAssertEqual(wizard.netMode, .fixedNode)
        XCTAssertEqual(NodeSheetSpec.defaultNetMode, .fixedNode)
        XCTAssertEqual(NodeSheetSpec.modeOrder, [.fixedNode, .hostDirect, .offline])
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
