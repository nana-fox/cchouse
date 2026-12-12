import AppKit
@testable import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class PowerEntryTests: XCTestCase {
    private func fixture(pending: Bool = false) throws -> (AppModel, AccountRuntime) {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/cch-power-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let id = try XCTUnwrap(AccountID("fixture"))
        try store.save(AccountConfig(id: id, displayName: "示例", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: pending ? .fixedNode : .offline,
                                     proxy: pending ? .pendingBinding(for: id) : nil, machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths)
        let rt = try XCTUnwrap(model.selected)
        addTeardownBlock { @MainActor in
            model.shutdownControl()
            rt.teardown(error: nil)
            try? FileManager.default.removeItem(at: root)
        }
        return (model, rt)
    }

    private func boot(_ rt: AccountRuntime) {
        let vm = rt.beginStartAttempt(mode: .offline, bootLabel: nil, completion: nil)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})
        rt.confirmGuestStartup(for: vm, desktopReady: true)
    }

    func testLightAccountOffersTierChangeInsteadOfOpening() {
        XCTAssertEqual(DesktopAppRowSpec.derive(.init(memoryRequired: true, stopped: true)).remedy?.rawValue, "改为标准账号")
        XCTAssertEqual(DesktopAppRowSpec.derive(.init(memoryRequired: true)).text, "关机后可改为标准")
    }

    func testTierChangePersistsOnlyResourcesAndGeneration() throws {
        let (model, rt) = try fixture(pending: true)
        var expected = rt.config
        for tier in [SizeTier.standard, .light] {
            XCTAssertEqual(rt.alternateTier, tier)
            model.performMoreMenuAction(.changeTier, for: rt)
            guard case .changeTier(let target, let next, let generation)? = model.dialog else {
                return XCTFail("Expected confirmation before changing resources")
            }
            XCTAssertTrue(target === rt)
            XCTAssertEqual(next, tier)
            XCTAssertEqual(rt.config, expected)
            model.confirmTierChange(rt, to: next, generation: generation)
            model.dialog = nil
            expected.generation += 1
            expected.cpus = tier.cpus
            expected.memoryMiB = tier.memoryMiB
            XCTAssertEqual(rt.config, expected)
            XCTAssertEqual(try model.store.load(rt.id), expected)
            XCTAssertEqual(rt.vmState, .stopped)
        }
    }

    func testTierChangeRefusesRunningAndBusyAccountsEvenAfterConfirmation() throws {
        let (model, rt) = try fixture()
        let original = rt.config
        model.requestTierChange(rt, to: .standard)
        XCTAssertNotNil(model.dialog)
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        model.confirmTierChange(rt, to: .standard, generation: original.generation)
        XCTAssertThrowsError(try rt.changeTier(to: .standard))
        rt.finishOperation(permit)
        let edit = try XCTUnwrap(rt.beginPluginEdit("fixture"))
        XCTAssertThrowsError(try rt.changeTier(to: .standard))
        rt.finishPluginEdit(edit)
        boot(rt)
        XCTAssertThrowsError(try rt.changeTier(to: .standard))
        XCTAssertEqual(try model.store.load(rt.id), original)
        XCTAssertEqual(rt.config, original)
    }

    func testTierConfirmationRechecksGenerationAndAccount() throws {
        let (model, rt) = try fixture()
        let generation = rt.config.generation
        model.requestTierChange(rt, to: .standard)
        try rt.setSamePath(true)
        let current = rt.config
        XCTAssertNotEqual(current.generation, generation)
        model.confirmTierChange(rt, to: .standard, generation: generation)
        XCTAssertEqual(model.toast?.message, "账号配置已更新，请重试")
        XCTAssertEqual(rt.config, current)
        XCTAssertEqual(try model.store.load(rt.id), current)
        model.selectedID = nil
        model.confirmTierChange(rt, to: .standard, generation: current.generation)
        XCTAssertEqual(try model.store.load(rt.id), current)
    }

    func testTierChangeRejectsConcurrentConfigWrite() throws {
        let (model, rt) = try fixture()
        let original = rt.config
        var newer = original
        newer.displayName = "已修改"
        newer = try model.store.save(newer)
        XCTAssertThrowsError(try rt.changeTier(to: .standard)) { error in
            guard case AccountStore.StoreError.staleConfig(let id) = error else { return XCTFail("Expected staleConfig") }
            XCTAssertEqual(id, rt.id)
        }
        model.confirmTierChange(rt, to: .standard, generation: original.generation)
        XCTAssertEqual(model.toast?.message, "账号配置已更改，请重新打开 cchouse 后再试")
        XCTAssertEqual(try model.store.load(rt.id), newer)
        XCTAssertEqual(rt.config, original)
    }

    func testPendingBindingBlocksPowerWithoutAttemptingToStart() throws {
        let (model, rt) = try fixture(pending: true)
        let delegate = AppDelegate(model: model) { _ in }
        let item = NSMenuItem(title: "", action: NSSelectorFromString("accountPower"), keyEquivalent: "")
        XCTAssertFalse(delegate.validateMenuItem(item))
        XCTAssertEqual(item.toolTip, "需先绑定网络")
        model.powerToggle(rt)
        XCTAssertEqual(model.toast?.message, "需先绑定网络")
        XCTAssertNil(rt.lastError)
        XCTAssertEqual(rt.vmState, .stopped)
    }

    func testPluginEditRefusesPowerButLeavesWorkspacesAvailable() throws {
        let (model, rt) = try fixture()
        boot(rt)
        let permit = try XCTUnwrap(rt.beginPluginEdit("fixture"))
        defer { rt.finishPluginEdit(permit) }
        let reason = AccountTxn.Kind.configurePlugin.status
        XCTAssertNil(rt.lifecycleRefusal)
        XCTAssertTrue(model.canSelectWorkspaceTab(.browser))
        XCTAssertTrue(model.canSelectWorkspaceTab(.terminal))
        let delegate = AppDelegate(model: model) { _ in }
        let item = NSMenuItem(title: "", action: NSSelectorFromString("accountPower"), keyEquivalent: "")
        XCTAssertFalse(delegate.validateMenuItem(item))
        XCTAssertEqual(item.toolTip, reason)
        XCTAssertEqual(model.moreMenuSpec(for: rt).items.first { $0.action == .restart }?.disabledReason, reason)
        model.powerToggle(rt)
        XCTAssertEqual(model.toast?.message, reason)
        model.toast = nil
        model.restart(rt)
        XCTAssertEqual(model.toast?.message, reason)
        XCTAssertNil(model.dialog)
        XCTAssertEqual(rt.vmState, .running)
    }

    func testPowerConfirmationRejectsReplacedVMAndLateEdit() throws {
        for action in [AppModel.ActiveTerminalAction.shutdown, .restart] {
            let (model, rt) = try fixture()
            boot(rt)
            rt.externalSessionOpened()
            if action == .shutdown { model.powerToggle(rt) } else { model.restart(rt) }
            guard case .activeTerminal(let target, let confirmed, let original)? = model.dialog else { return XCTFail() }
            XCTAssertEqual(action, confirmed)
            rt.teardown(error: nil)
            boot(rt)
            var revoked = 0
            rt.onExternalSessionsRevoked = { revoked += 1 }
            model.performPowerAction(confirmed, for: target, vm: original)
            XCTAssertEqual(revoked, 0)
            model.dialog = nil
            model.toast = nil
            if action == .shutdown { model.powerToggle(rt) } else { model.restart(rt) }
            guard case .activeTerminal(let current, let requested, let vm)? = model.dialog else { return XCTFail() }
            let edit = try XCTUnwrap(rt.beginPluginEdit("fixture"))
            var feedback: [String] = []
            let sink = model.$toast.compactMap { $0?.message }.sink { feedback.append($0) }
            model.performPowerAction(requested, for: current, vm: vm)
            XCTAssertEqual(feedback, [AccountTxn.Kind.configurePlugin.status])
            XCTAssertEqual(revoked, 0)
            sink.cancel()
            rt.finishPluginEdit(edit)
        }
    }

    func testConfirmationOnlyReachesCurrentVMWithoutAnotherDialog() throws {
        for action in [AppModel.ActiveTerminalAction.shutdown, .restart] {
            let (model, rt) = try fixture()
            boot(rt)
            rt.externalSessionOpened()
            if action == .shutdown { model.powerToggle(rt) } else { model.restart(rt) }
            let pending = model.dialog
            guard case .activeTerminal(let target, let requested, let vm)? = pending else { return XCTFail() }
            XCTAssertEqual(vm, rt.readyVM)
            var revoked = 0
            rt.onExternalSessionsRevoked = { revoked += 1 }
            model.dialog = .error("其他提示")
            model.performPowerAction(requested, for: target, vm: vm)
            XCTAssertEqual(revoked, 0)
            guard case .error("其他提示")? = model.dialog else { return XCTFail() }
            model.dialog = pending
            model.performPowerAction(requested, for: target, vm: vm)
            // The fixture has no VZ machine. Count entry into the real stop / restart path.
            XCTAssertGreaterThan(revoked, 0)
        }
    }

    func testStoppingKeepsSwitchOnUntilTeardown() {
        var state = AccountRuntime.VMState.running
        XCTAssertEqual(AccountRuntime.beginStopping(&state), .requestGraceful)
        let power = PowerControlSpec(vmState: state)
        let status = AccountStatusSpec.derive(vmState: state, phase: .stopped, mode: .offline)
        XCTAssertTrue(power.isOn)
        XCTAssertEqual(power.toggleRefusal, "正在关机…")
        XCTAssertEqual(power.accessibilityValue, status.short)
        XCTAssertEqual(status.long, status.short)
        XCTAssertFalse(PowerControlSpec(vmState: .stopped).isOn)
    }

    func testReadyFolderActionReselectsCreatedAccountAfterStatusMenuSwitch() throws {
        let (model, created) = try fixture()
        let other = model.added(AccountConfig(id: try XCTUnwrap(AccountID("other")), displayName: "其他",
                                             macAddress: "02:11:22:33:44:66", cpus: 2, memoryMiB: 2048,
                                             network: .offline, proxy: nil, machineIdB64: "AAAA"))
        model.selectedID = created.id
        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
        wizard.phase = .ready(created.id)
        model.sheet = .accountEntry(.new, prefill: nil)
        let delegate = AppDelegate(model: model) { _ in }
        let menu = NSMenu()
        delegate.menuNeedsUpdate(menu)
        let item = try XCTUnwrap(menu.items.first { $0.representedObject as? String == other.id.rawValue })
        let open = try XCTUnwrap(item.action)
        _ = delegate.perform(open, with: item)
        XCTAssertTrue(model.selected === other)
        guard case .accountEntry? = model.sheet else { return XCTFail() }

        var pending: [() -> Void] = []
        var opened: [AccountRuntime] = []
        let page = NodeSheetPage(wizard: wizard, afterDismiss: Binding(
            get: { pending.first }, set: { if let action = $0 { pending.append(action) } }
        ), pickFolder: { _, rt in opened.append(rt) })
        let add = try XCTUnwrap(page.footer().leading)
        add.perform()
        XCTAssertTrue(model.selected === created)
        XCTAssertNil(model.sheet)
        add.perform()
        XCTAssertEqual(pending.count, 1)
        XCTAssertTrue(opened.isEmpty)
        try XCTUnwrap(pending.first)()
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(opened.first === created)

        model.sheet = .accountEntry(.new, prefill: nil)
        add.perform()
        _ = delegate.perform(open, with: item)
        XCTAssertTrue(model.selected === other)
        XCTAssertEqual(pending.count, 2)
        try XCTUnwrap(pending.last)()
        XCTAssertEqual(opened.count, 1)

        model.sheet = .accountEntry(.new, prefill: nil)
        add.perform()
        model.delete(created)
        XCTAssertNil(model.runtime(created.id))
        let replacement = model.added(created.config)
        XCTAssertTrue(model.selected === replacement)
        XCTAssertEqual(pending.count, 3)
        try XCTUnwrap(pending.last)()
        XCTAssertEqual(opened.count, 1)
    }

    func testFolderChooserWaitsForDismissalAndRechecksSelectionAndModals() throws {
        let (model, rt) = try fixture()
        let wizard = NodeWizard(model: model, kind: .new, prefill: nil)
        wizard.phase = .ready(rt.id)
        var action: (() -> Void)?
        let page = NodeSheetPage(wizard: wizard, afterDismiss: Binding(get: { action }, set: { action = $0 }))
        model.sheet = .accountEntry(.new, prefill: nil)
        try XCTUnwrap(page.footer().leading).perform()
        XCTAssertNil(model.sheet)
        let afterDismiss = try XCTUnwrap(action)
        // Let the existing chooser admission act as a spy without opening a native panel.
        let permit = try XCTUnwrap(rt.beginOperation(.reset))
        defer { rt.finishOperation(permit) }
        model.selectedID = nil
        afterDismiss()
        XCTAssertNil(model.toast)
        model.selectedID = rt.id
        model.sheet = .preferences
        afterDismiss()
        XCTAssertNil(model.toast)
        model.sheet = nil
        model.dialog = .error("示例")
        afterDismiss()
        XCTAssertNil(model.toast)
        model.dialog = nil
        afterDismiss()
        XCTAssertEqual(model.toast?.message, AccountTxn.Kind.reset.status)
    }

    func testUpdateRefusalDistinguishesOperationFromLiveVM() throws {
        let (model, rt) = try fixture()
        model.sheet = .preferences
        let permit = try XCTUnwrap(rt.beginOperation(.exportBackup))
        model.startRuntimePreparation()
        XCTAssertEqual(model.toast?.message, "请等待账号操作完成")
        XCTAssertEqual(model.sheet?.id, AppModel.Sheet.preferences.id)
        rt.finishOperation(permit)
        boot(rt)
        model.startRuntimePreparation()
        XCTAssertEqual(model.toast?.message, "有账号在运行，请先关机")
    }

    func testEarlyTabChangeReleasesDesktopFocusRequest() async throws {
        let (model, rt) = try fixture()
        boot(rt)
        model.desktopPreview = .init(account: rt.id, installed: true, window: true)
        rt.desktopAppProjection.guest = try DesktopGuest.State(.init([
            "policy_generation": .unsigned(0), "device": .string("ready"), "resource": .string("ready"),
            "session": .string("ready"), "entries": .array([])
        ]))
        model.setTab(.application)
        XCTAssertEqual(model.tab, .application)
        model.setTab(.browser, focusGuest: false)
        await Task { @MainActor in }.value
        rt.desktopApps.onFocus?(.app(instance: DesktopGuest.newID()))
        XCTAssertEqual(model.tab, .application)
    }
}
