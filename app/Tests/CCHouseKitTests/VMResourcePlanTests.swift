import AppKit
import CCHCore
@testable import CCHouseKit
import CryptoKit
import Foundation
import Virtualization
import XCTest

@MainActor
final class VMResourcePlanTests: XCTestCase {
    private let generousLimits = VMResourcePlan.FrameworkLimits(
        minCPUCount: 1,
        maxCPUCount: 16,
        minMemoryBytes: 512 * 1024 * 1024,
        maxMemoryBytes: 64 * 1024 * 1024 * 1024
    )

    private func makeConfig(id: String = "acct1", cpus: Int = 2, memoryMiB: Int = 3072,
                            network: NetworkMode = .hostDirect, diskID: String? = String(repeating: "a", count: 64)) -> AccountConfig {
        AccountConfig(id: AccountID(id)!, displayName: "测试账号", macAddress: "02:00:00:00:00:01",
                      cpus: cpus, memoryMiB: memoryMiB, network: network, proxy: nil,
                      machineIdB64: "", baseDiskID: diskID)
    }

    // MARK: 1. Resource plan calculation & legacy preservation

    func testStandardAndDesktopTargets() throws {
        let light = makeConfig(cpus: 2, memoryMiB: 3072)
        let standard = try VMResourcePlan.resolve(config: light, purpose: .standard, limits: generousLimits)
        XCTAssertEqual(standard, VMResourcePlan(cpus: 2, memoryMiB: 3072))
        XCTAssertTrue(standard.satisfies(.standard))
        XCTAssertFalse(standard.satisfies(.desktopApp))

        let desktop = try VMResourcePlan.resolve(config: light, purpose: .desktopApp, limits: generousLimits)
        XCTAssertEqual(desktop, VMResourcePlan(cpus: 4, memoryMiB: 6144))
        XCTAssertTrue(desktop.satisfies(.standard))
        XCTAssertTrue(desktop.satisfies(.desktopApp))
    }

    func testLegacyHighConfigIsPreservedAndNeverDowngraded() throws {
        let oldStandard = makeConfig(cpus: 4, memoryMiB: 6144)
        XCTAssertEqual(try VMResourcePlan.resolve(config: oldStandard, purpose: .standard, limits: generousLimits),
                       VMResourcePlan(cpus: 4, memoryMiB: 6144))

        let customHigh = makeConfig(cpus: 6, memoryMiB: 8192)
        XCTAssertEqual(try VMResourcePlan.resolve(config: customHigh, purpose: .standard, limits: generousLimits),
                       VMResourcePlan(cpus: 6, memoryMiB: 8192))
        XCTAssertEqual(try VMResourcePlan.resolve(config: customHigh, purpose: .desktopApp, limits: generousLimits),
                       VMResourcePlan(cpus: 6, memoryMiB: 8192))

        let mixed = makeConfig(cpus: 2, memoryMiB: 8192)
        XCTAssertEqual(try VMResourcePlan.resolve(config: mixed, purpose: .desktopApp, limits: generousLimits),
                       VMResourcePlan(cpus: 4, memoryMiB: 8192))

        let smallLegacy = makeConfig(cpus: 1, memoryMiB: 2048)
        XCTAssertEqual(try VMResourcePlan.resolve(config: smallLegacy, purpose: .standard, limits: generousLimits),
                       VMResourcePlan(cpus: 2, memoryMiB: 3072))
    }

    // MARK: 2. Framework bounds & invalid config validation

    func testFrameworkBoundsRejectOutOfRangeWithoutSilentClamping() {
        let tightMemory = VMResourcePlan.FrameworkLimits(
            minCPUCount: 1,
            maxCPUCount: 8,
            minMemoryBytes: 512 * 1024 * 1024,
            maxMemoryBytes: 4096 * 1024 * 1024
        )
        let light = makeConfig(cpus: 2, memoryMiB: 3072)
        XCTAssertNoThrow(try VMResourcePlan.resolve(config: light, purpose: .standard, limits: tightMemory))
        XCTAssertThrowsError(try VMResourcePlan.resolve(config: light, purpose: .desktopApp, limits: tightMemory)) { error in
            XCTAssertEqual(error as? VMResourceError,
                           .memoryOutOfBounds(requestedMiB: 6144, minMiB: 512, maxMiB: 4096))
        }

        let tightCPU = VMResourcePlan.FrameworkLimits(
            minCPUCount: 1,
            maxCPUCount: 2,
            minMemoryBytes: 512 * 1024 * 1024,
            maxMemoryBytes: 16 * 1024 * 1024 * 1024
        )
        XCTAssertThrowsError(try VMResourcePlan.resolve(config: light, purpose: .desktopApp, limits: tightCPU)) { error in
            XCTAssertEqual(error as? VMResourceError,
                           .cpuOutOfBounds(requested: 4, min: 1, max: 2))
        }

        let invalid = makeConfig(cpus: 0, memoryMiB: -1024)
        XCTAssertThrowsError(try VMResourcePlan.resolve(config: invalid, purpose: .standard, limits: generousLimits)) { error in
            XCTAssertEqual(error as? VMResourceError, .invalidConfig)
        }
    }

    // MARK: 3. Effective purpose derivation (install / uninstall / reset / mismatch)

    func testEffectivePurposeDerivesFromRegistrationAndResetsAfterUninstallOrReset() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-plan-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let diskURL = root.appendingPathComponent("disk.raw")
        try Data(count: 4096).write(to: diskURL)
        let disk = try DesktopDiskIdentity(disk: diskURL)

        var reg = DesktopAppRegistration(disk: disk, neverAdmitted: true)
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: false,
                                                       bootNetworkOverride: nil, registration: reg, disk: disk), .standard)

        // Installed desktop app -> desktopApp
        reg.neverAdmitted = false
        reg.apps = [.init(version: "1.0.0", digest: String(repeating: "a", count: 64))]
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: false,
                                                       bootNetworkOverride: nil, registration: reg, disk: disk), .desktopApp)

        // Offline maintenance / backup override -> standard
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: true,
                                                       bootNetworkOverride: .offline, registration: reg, disk: disk), .standard)
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: false,
                                                       bootNetworkOverride: .offline, registration: reg, disk: disk), .standard)

        // After uninstall (apps empty, pending nil) -> back to standard
        reg.apps = []
        reg.pending = nil
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: false,
                                                       bootNetworkOverride: nil, registration: reg, disk: disk), .standard)

        // Pending install or upgrade -> desktopApp; pending uninstall alone -> standard
        reg.pending = .init(jobID: DesktopGuest.newID(), kind: .install)
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: false,
                                                       bootNetworkOverride: nil, registration: reg, disk: disk), .desktopApp)
        reg.pending = .init(jobID: DesktopGuest.newID(), kind: .upgrade)
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: false,
                                                       bootNetworkOverride: nil, registration: reg, disk: disk), .desktopApp)
        reg.pending = .init(jobID: DesktopGuest.newID(), kind: .uninstall)
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: false,
                                                       bootNetworkOverride: nil, registration: reg, disk: disk), .standard)

        // After reset (new disk file) -> disk mismatch ignores old registration -> standard
        let newDiskURL = root.appendingPathComponent("disk2.raw")
        try Data(count: 4096).write(to: newDiskURL)
        let newDisk = try DesktopDiskIdentity(disk: newDiskURL)
        reg.apps = [.init(version: "1.0.0", digest: String(repeating: "a", count: 64))]
        reg.pending = nil
        XCTAssertEqual(VMResourcePlan.effectivePurpose(requested: .standard, desktopMaintenance: false,
                                                       bootNetworkOverride: nil, registration: reg, disk: newDisk), .standard)
    }

    // MARK: 4. AccountRuntime start: pressure check, registration auto-boot, yield promotion

    func testCriticalMemoryPressureBlocksStartWhileWarningAndNormalAllow() throws {
        let (store, rt, root) = try makeRuntime(cpus: 2, memoryMiB: 3072)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = store

        var startedPlans: [VMResourcePlan] = []
        rt.onStartVMForTesting = { plan, _, completion in
            startedPlans.append(plan)
            completion?(.success(()))
            return true
        }

        // Critical -> blocked
        rt.hostMemoryPressure = { .critical }
        var criticalResult: Result<Void, Error>?
        rt.start { criticalResult = $0 }
        guard case .failure(let error) = criticalResult else {
            return XCTFail("Expected critical memory pressure to block VM start")
        }
        XCTAssertEqual(error as? VMResourceError, .criticalMemoryPressure)
        XCTAssertEqual(rt.lastError, VMResourceError.criticalMemoryPressure.description)
        XCTAssertTrue(startedPlans.isEmpty)

        // Warning -> allowed
        rt.hostMemoryPressure = { .warning }
        var warningResult: Result<Void, Error>?
        rt.start { warningResult = $0 }
        guard case .success = warningResult else { return XCTFail("Warning pressure should allow start") }
        XCTAssertEqual(startedPlans, [VMResourcePlan(cpus: 2, memoryMiB: 3072)])

        // Normal -> allowed
        rt.hostMemoryPressure = { .normal }
        var normalResult: Result<Void, Error>?
        rt.start(bootPurpose: .desktopApp) { normalResult = $0 }
        guard case .success = normalResult else { return XCTFail("Normal pressure should allow start") }
        XCTAssertEqual(startedPlans, [
            VMResourcePlan(cpus: 2, memoryMiB: 3072),
            VMResourcePlan(cpus: 4, memoryMiB: 6144),
        ])
    }

    func testAccountRuntimeAutoDerivesDesktopPlanFromInstalledRegistrationAndRestoresAfterUninstall() throws {
        let (store, rt, root) = try makeRuntime(cpus: 2, memoryMiB: 3072)
        defer { try? FileManager.default.removeItem(at: root) }

        var started: [(VMResourcePlan, VMBootPurpose)] = []
        rt.hostMemoryPressure = { .normal }
        rt.onStartVMForTesting = { plan, purpose, completion in
            started.append((plan, purpose))
            completion?(.success(()))
            return true
        }

        // Ordinary boot without desktop app -> 3 GiB / 2 cores
        rt.start()
        XCTAssertEqual(started.last?.0, VMResourcePlan(cpus: 2, memoryMiB: 3072))
        XCTAssertEqual(started.last?.1, .standard)

        // Write desktop-apps.json marking app installed -> ordinary start gets 6 GiB / 4 cores
        let disk = try DesktopDiskIdentity(disk: store.paths.disk(rt.id))
        var reg = DesktopAppRegistration(disk: disk, neverAdmitted: false)
        reg.apps = [.init(version: "1.0.0", digest: String(repeating: "a", count: 64))]
        try reg.write(in: store.paths.accountDir(rt.id), root: store.paths.root)

        rt.start()
        XCTAssertEqual(started.last?.0, VMResourcePlan(cpus: 4, memoryMiB: 6144))
        XCTAssertEqual(started.last?.1, .desktopApp)

        // Uninstall clears apps -> next ordinary start restores 3 GiB / 2 cores
        reg.apps = []
        try reg.write(in: store.paths.accountDir(rt.id), root: store.paths.root)

        rt.start()
        XCTAssertEqual(started.last?.0, VMResourcePlan(cpus: 2, memoryMiB: 3072))
        XCTAssertEqual(started.last?.1, .standard)
    }

    func testLegacyHighConfigAccountKeepsHigherConfigAfterUninstall() throws {
        let (store, rt, root) = try makeRuntime(cpus: 4, memoryMiB: 6144)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = try DesktopDiskIdentity(disk: store.paths.disk(rt.id))
        let reg = DesktopAppRegistration(disk: disk, neverAdmitted: true)
        try reg.write(in: store.paths.accountDir(rt.id), root: store.paths.root)

        var started: [VMResourcePlan] = []
        rt.hostMemoryPressure = { .normal }
        rt.onStartVMForTesting = { plan, _, completion in
            started.append(plan)
            completion?(.success(()))
            return true
        }

        rt.start()
        XCTAssertEqual(started, [VMResourcePlan(cpus: 4, memoryMiB: 6144)])
    }

    func testPendingYieldPromotesStandardBootToDesktopApp() async throws {
        let (_, rt, root) = try makeRuntime(cpus: 2, memoryMiB: 3072)
        defer { try? FileManager.default.removeItem(at: root) }

        var yielding = true
        var releaseYield: CheckedContinuation<Void, Never>?
        rt.needsYieldBeforeStartVM = { yielding }
        rt.yieldBeforeStartVM = {
            await withCheckedContinuation { cont in releaseYield = cont }
            yielding = false
            return true
        }
        rt.hostMemoryPressure = { .normal }

        var captured: (VMResourcePlan, VMBootPurpose)?
        rt.onStartVMForTesting = { plan, purpose, completion in
            captured = (plan, purpose)
            completion?(.success(()))
            return true
        }

        var firstDone = false
        var secondDone = false
        rt.start(bootPurpose: .standard) { _ in firstDone = true }
        rt.start(bootPurpose: .desktopApp) { _ in secondDone = true }

        // Yield completes -> single boot promoted to desktopApp
        while releaseYield == nil { await Task.yield() }
        releaseYield?.resume()
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(firstDone)
        XCTAssertTrue(secondDone)
        XCTAssertEqual(captured?.0, VMResourcePlan(cpus: 4, memoryMiB: 6144))
        XCTAssertEqual(captured?.1, .desktopApp)
    }

    // MARK: 5. Full AppModel desktop on-demand flows (stopped & running)

    func testEnvironmentStartsWithoutGrantAndOnlyExplicitOpenPrompts() throws {
        for kind in ["installed", "empty", "new"] {
            let fixture = try makeDesktopAppModelFixture(cpus: 2, memoryMiB: 3072)
            defer { fixture.dispose() }
            let model = fixture.model, rt = fixture.runtime
            let file = rt.paths.accountDesktopAppsFile(rt.id)
            if kind != "new" {
                var old = DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: rt.paths.disk(rt.id)),
                                                 neverAdmitted: kind == "empty")
                if kind == "installed" {
                    old.apps = [.init(version: "1.0", digest: String(repeating: "a", count: 64))]
                }
                try old.writeRenumberedLegacy(to: file)
            }
            rt.desktopApps.refreshRegistration()
            let before = try? Data(contentsOf: file)
            var boots = [VMBootPurpose]()
            rt.hostMemoryPressure = { .normal }
            rt.onStartVMForTesting = { _, purpose, completion in
                boots.append(purpose)
                completion?(.failure(CancellationError()))
                return true
            }
            model.powerSwitch(rt)
            XCTAssertNil(model.dialog, kind)
            model.setTab(.browser)
            XCTAssertNil(model.dialog, kind)
            model.setTab(.terminal)
            XCTAssertNil(model.dialog, kind)
            XCTAssertEqual(boots, [.standard, .standard, .standard], kind)
            model.setTab(.overview)
            if kind == "installed" {
                let action = try XCTUnwrap(model.desktopRow(for: rt)?.spec.remedy)
                XCTAssertEqual(action.title, "打开")
                model.performDesktopRemedy(action, for: rt)
                guard case .desktopGrant = model.dialog else { return XCTFail("Missing explicit grant") }
            } else {
                model.requestDesktopOpen(rt)
                guard case .desktopOpen(let prompt) = model.dialog else { return XCTFail("Missing installation") }
                XCTAssertEqual(prompt.grant != nil, kind == "empty")
            }
            model.dialog = nil // Native Cancel just clears the alert binding.
            XCTAssertEqual(boots.count, 3, kind)
            XCTAssertNil(rt.deferredDesktopGrant, kind)
            XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)], kind)
            XCTAssertEqual(try? Data(contentsOf: file), before, kind)
        }
    }

    func testGrantOpensCurrentVersionOnlyWhenAdmittedEvenIfUpdateExists() async throws {
        for scenario in ["update", "revoked", "offline"] {
            let fixture = try makeDesktopAppModelFixture(cpus: 2, memoryMiB: 3072, revokeOld: scenario == "revoked")
            defer { fixture.dispose() }
            let rt = fixture.runtime, model = fixture.model
            var record = DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: rt.paths.disk(rt.id)),
                                                neverAdmitted: false)
            record.apps = [.init(version: "1.0", digest: String(repeating: "a", count: 64))]
            try record.writeRenumberedLegacy(to: rt.paths.accountDesktopAppsFile(rt.id))
            rt.desktopApps.refreshRegistration()
            if scenario == "offline" { rt.config.network = .offline }
            rt.hostMemoryPressure = { .normal }
            var boots = [VMBootPurpose]()
            rt.onStartVMForTesting = { _, purpose, completion in
                boots.append(purpose)
                completion?(.failure(CancellationError()))
                return true
            }
            model.performDesktopRemedy(.grantDesktop, for: rt)
            guard case .desktopGrant(let prompt) = model.dialog else { return XCTFail("Missing grant") }
            model.acceptDesktopGrant(prompt)
            XCTAssertEqual(model.dialog?.id, prompt.id.uuidString)
            model.dialog = nil
            if scenario == "update" {
                XCTAssertEqual(model.desktopActions[ObjectIdentifier(rt)]?.work, .opening)
                for _ in 0..<100 where boots.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(boots, [.desktopApp])
            } else {
                XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)], scenario)
                XCTAssertTrue(boots.isEmpty)
            }
            XCTAssertNil(model.dialog)
            XCTAssertEqual(rt.desktopApps.presentation.installed, record.apps.first)
        }
    }

    func testLegacyEmptyRegistrationOnlyGrantsOnExplicitInstallation() async throws {
        for running in [false, true] {
            let fixture = try makeDesktopAppModelFixture(cpus: 2, memoryMiB: 3072)
            defer { fixture.dispose() }
            let model = fixture.model, rt = fixture.runtime
            let file = rt.paths.accountDesktopAppsFile(rt.id)
            let old = DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: rt.paths.disk(rt.id)), neverAdmitted: true)
            try old.writeRenumberedLegacy(to: file)
            rt.desktopApps.refreshRegistration()
            let before = try Data(contentsOf: file)
            var purposes = [VMBootPurpose]()
            rt.hostMemoryPressure = { .normal }
            rt.onStartVMForTesting = { _, purpose, completion in
                purposes.append(purpose)
                completion?(.failure(CancellationError()))
                return true
            }
            model.powerToggle(rt)
            XCTAssertNil(model.dialog)
            XCTAssertEqual(purposes, [.standard])
            if running {
                rt.vmState = .running
                rt.readyVM = UUID()
                rt.bootedMode = .hostDirect
                rt.onStopForTesting = { $0() }
            }
            model.requestDesktopOpen(rt)
            guard case .desktopOpen(let prompt) = model.dialog else { return XCTFail("missing installation confirmation") }
            XCTAssertNotNil(prompt.grant)
            XCTAssertEqual(prompt.needsRestart, running)
            XCTAssertTrue(prompt.message.contains(rt.config.displayName))
            model.dialog = nil
            XCTAssertEqual(try Data(contentsOf: file), before)
            model.acceptDesktopOpen(prompt, install: true)
            for _ in 0..<100 where purposes.count == 1 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(purposes, [.standard, .desktopApp])
            let record = try XCTUnwrap(DesktopAppRegistration.read(in: rt.paths.accountDir(rt.id)))
            XCTAssertFalse(record.neverAdmitted)
            XCTAssertNotEqual(record.diskGeneration, old.diskGeneration)
            XCTAssertTrue(record.apps.isEmpty)
        }
    }

    /// `cch start` / `cch stop` can change the environment while the install alert is open.
    func testInstallConfirmationFollowsAnEnvironmentThatChangedWhileItWasOpen() async throws {
        func withPrompt(running: Bool, _ body: (AppModel, AccountRuntime, DesktopOpenPrompt, () -> [VMBootPurpose]) async throws -> Void) async throws {
            let fixture = try makeDesktopAppModelFixture(cpus: 2, memoryMiB: 3072)
            defer { fixture.dispose() }
            let model = fixture.model, rt = fixture.runtime
            let old = DesktopAppRegistration(disk: try DesktopDiskIdentity(disk: rt.paths.disk(rt.id)), neverAdmitted: true)
            try old.writeRenumberedLegacy(to: rt.paths.accountDesktopAppsFile(rt.id))
            rt.desktopApps.refreshRegistration()
            var purposes = [VMBootPurpose]()
            rt.hostMemoryPressure = { .normal }
            rt.onStartVMForTesting = { _, purpose, completion in
                purposes.append(purpose)
                completion?(.failure(CancellationError()))
                return true
            }
            rt.onStopForTesting = { $0() }
            if running { boot(rt) }
            model.requestDesktopOpen(rt)
            guard case .desktopOpen(let prompt)? = model.dialog else { return XCTFail("missing installation confirmation") }
            XCTAssertNotNil(prompt.grant)
            XCTAssertEqual(prompt.needsRestart, running)
            try await body(model, rt, prompt) { purposes }
        }
        func boot(_ rt: AccountRuntime) {
            rt.vmState = .running
            rt.readyVM = UUID()
            rt.bootedMode = .hostDirect
        }
        /// SwiftUI runs the button action first and clears the alert binding afterwards.
        func press(_ prompt: DesktopOpenPrompt, _ model: AppModel) async throws {
            model.acceptDesktopOpen(prompt, install: true)
            model.dialog = nil
            try await Task.sleep(for: .milliseconds(50))
        }

        // Stopped, then started elsewhere: ask again, now mentioning the restart, and install after that.
        try await withPrompt(running: false) { model, rt, prompt, purposes in
            boot(rt)
            try await press(prompt, model)
            XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)]?.failure)
            XCTAssertEqual(purposes(), [], "a restart needs its own consent")
            guard case .desktopOpen(let next)? = model.dialog else { return XCTFail("expected a new confirmation") }
            XCTAssertTrue(next.needsRestart)
            XCTAssertEqual(next.sourceVM, rt.readyVM)
            XCTAssertTrue(next.message.contains("需要重启"), next.message)
            try await press(next, model)
            XCTAssertEqual(purposes(), [.desktopApp])
        }
        // Running, then restarted elsewhere: the consent was for the previous boot.
        try await withPrompt(running: true) { model, rt, prompt, purposes in
            boot(rt)
            try await press(prompt, model)
            XCTAssertEqual(purposes(), [])
            guard case .desktopOpen(let next)? = model.dialog else { return XCTFail("expected a new confirmation") }
            XCTAssertEqual(next.sourceVM, rt.readyVM)
        }
        // Running, then stopped elsewhere: no restart is needed any more.
        try await withPrompt(running: true) { model, rt, prompt, purposes in
            rt.vmState = .stopped
            rt.readyVM = nil
            try await press(prompt, model)
            guard case .desktopOpen(let next)? = model.dialog else { return XCTFail("expected a new confirmation") }
            XCTAssertFalse(next.needsRestart)
            try await press(next, model)
            XCTAssertEqual(purposes(), [.desktopApp])
        }
        // The network paused meanwhile, in the same boot or after one started elsewhere: name the reason.
        for running in [true, false] {
            try await withPrompt(running: running) { model, rt, prompt, purposes in
                if !running { boot(rt) }
                rt.holdForUser = true
                XCTAssertTrue(rt.pluginNetworkPaused)
                try await press(prompt, model)
                XCTAssertNil(model.dialog)
                XCTAssertEqual(model.toast?.message, "暂时不能安装：已暂停联网。请处理后重试")
                XCTAssertEqual(purposes(), [])
            }
        }
        // Still starting or stopping: say what to do instead of closing silently.
        for state in [AccountRuntime.VMState.starting, .stopping] {
            try await withPrompt(running: false) { model, rt, prompt, purposes in
                rt.vmState = state
                try await press(prompt, model)
                XCTAssertNil(model.dialog)
                XCTAssertEqual(model.toast?.message, "环境状态已变化，请等启动或关机完成后重试")
                XCTAssertEqual(purposes(), [])
                rt.vmState = .stopped
            }
        }
    }

    func testStoppedLightAccountFirstInstallBootsDirectlyWithDesktopResources() async throws {
        let fixture = try makeDesktopAppModelFixture(cpus: 2, memoryMiB: 3072)
        defer { fixture.dispose() }
        let model = fixture.model
        let rt = fixture.runtime

        // Stopped light account MUST NOT be blocked by config.memoryMiB < 6144
        let row = try XCTUnwrap(model.desktopRow(for: rt))
        XCTAssertEqual(row.spec.open, .firstInstall)
        XCTAssertEqual(row.spec.text, "环境已关机")

        // Click install -> confirmation does NOT ask for restart
        model.requestDesktopOpen(rt)
        guard case .desktopOpen(let prompt)? = model.dialog else {
            return XCTFail("Expected desktopOpen confirmation dialog")
        }
        XCTAssertFalse(prompt.needsRestartForMemory)
        XCTAssertFalse(prompt.needsRestart)
        XCTAssertFalse(prompt.message.contains("需要重启"))

        var bootPlans: [(VMResourcePlan, VMBootPurpose)] = []
        rt.hostMemoryPressure = { .normal }
        rt.onStartVMForTesting = { plan, purpose, completion in
            bootPlans.append((plan, purpose))
            // Simulate start completing with cancellation after verifying the boot plan was desktopApp
            completion?(.failure(CancellationError()))
            return true
        }

        model.dialog = nil
        model.acceptDesktopOpen(prompt, install: true)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(bootPlans.count, 1, "Stopped account must boot directly once, never boot small then restart")
        XCTAssertEqual(bootPlans[0].0, VMResourcePlan(cpus: 4, memoryMiB: 6144))
        XCTAssertEqual(bootPlans[0].1, .desktopApp)
    }

    func testRunningLightAccountFirstInstallPromptsRestartOnceAndCancelsCleanly() async throws {
        let fixture = try makeDesktopAppModelFixture(cpus: 2, memoryMiB: 3072)
        defer { fixture.dispose() }
        let model = fixture.model
        let rt = fixture.runtime

        // Simulate running with standard 3 GiB / 2 cores
        let initialVM = rt.beginStartAttempt(mode: .hostDirect, bootLabel: nil,
                                             resources: VMResourcePlan(cpus: 2, memoryMiB: 3072),
                                             completion: nil)
        let disk = try DesktopDiskIdentity(disk: fixture.store.paths.disk(rt.id))
        let reg = DesktopAppRegistration(disk: disk, neverAdmitted: false)
        rt.desktopApps.beginVM(initialVM, disk: disk, registration: reg,
                               share: try DesktopArtifactStore.prepareShare(in: fixture.store.paths),
                               metadata: try DesktopAppMetadataShare(paths: fixture.store.paths, diskID: fixture.diskID),
                               cpus: 2, memoryMiB: 3072)
        rt.didStartMachine(for: initialVM, scheduleDeadline: { _ in }, connectGuest: {})
        XCTAssertTrue(rt.needsRestartForDesktopResources)
        XCTAssertEqual(rt.desktopAppProjection.admission, .memoryRequired)

        // Even while running with 3 GiB / 2 cores, first install must remain clickable (wait: hasControl isn't set yet,
        // so simulate control ready via desktopPreview or check waiting behavior).
        // Let's verify the prompt when desktopRow allows firstInstall:
        var facts = DesktopAppRowSpec.Facts()
        facts.installed = false
        let previewRow = DesktopAppRowSpec.derive(facts)
        XCTAssertEqual(previewRow.open, .firstInstall)
        model.desktopPreview = DesktopUXPreview(account: rt.id, installed: false, window: false)

        model.requestDesktopOpen(rt)
        guard case .desktopOpen(let prompt)? = model.dialog else {
            return XCTFail("Expected desktopOpen confirmation dialog for running light account")
        }
        XCTAssertTrue(prompt.needsRestartForMemory)
        XCTAssertTrue(prompt.needsRestart)
        XCTAssertEqual(prompt.sourceVM, initialVM)
        XCTAssertTrue(prompt.message.contains("需要重启 \(rt.config.displayName)（约 1 分钟），请先保存工作。"))
        XCTAssertTrue(prompt.message.contains(DesktopAppUX.permissionNote))

        // Cancel: dismissing dialog leaves VM running untouched, zero restarts
        var stopCount = 0
        var startPlans: [(VMResourcePlan, VMBootPurpose)] = []
        rt.onStopForTesting = { done in
            stopCount += 1
            done()
        }
        rt.hostMemoryPressure = { .normal }
        rt.onStartVMForTesting = { plan, purpose, completion in
            startPlans.append((plan, purpose))
            completion?(.failure(CancellationError()))
            return true
        }
        model.dialog = nil
        XCTAssertEqual(stopCount, 0)
        XCTAssertEqual(rt.vmState, .running)
        XCTAssertEqual(rt.readyVM, initialVM)

        // Confirm "重启并继续": stops once, starts once with 6 GiB / 4 cores
        model.acceptDesktopOpen(prompt, install: true)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(stopCount, 1, "Must stop and restart exactly once")
        XCTAssertEqual(startPlans.count, 1, "Must boot exactly once with desktop resources")
        XCTAssertEqual(startPlans[0].0, VMResourcePlan(cpus: 4, memoryMiB: 6144))
        XCTAssertEqual(startPlans[0].1, .desktopApp)
    }

    func testRunningLightAccountRestartBlockedByCriticalPressureShowsErrorAndDoesNotLoop() async throws {
        let fixture = try makeDesktopAppModelFixture(cpus: 2, memoryMiB: 3072)
        defer { fixture.dispose() }
        let model = fixture.model
        let rt = fixture.runtime

        let initialVM = rt.beginStartAttempt(mode: .hostDirect, bootLabel: nil,
                                             resources: VMResourcePlan(cpus: 2, memoryMiB: 3072),
                                             completion: nil)
        let disk = try DesktopDiskIdentity(disk: fixture.store.paths.disk(rt.id))
        let reg = DesktopAppRegistration(disk: disk, neverAdmitted: false)
        rt.desktopApps.beginVM(initialVM, disk: disk, registration: reg,
                               share: try DesktopArtifactStore.prepareShare(in: fixture.store.paths),
                               metadata: try DesktopAppMetadataShare(paths: fixture.store.paths, diskID: fixture.diskID),
                               cpus: 2, memoryMiB: 3072)
        rt.didStartMachine(for: initialVM, scheduleDeadline: { _ in }, connectGuest: {})
        model.desktopPreview = DesktopUXPreview(account: rt.id, installed: false, window: false)

        model.requestDesktopOpen(rt)
        guard case .desktopOpen(let prompt)? = model.dialog else {
            return XCTFail("Expected desktopOpen dialog")
        }
        model.dialog = nil

        var stopCount = 0
        rt.onStopForTesting = { done in
            stopCount += 1
            done()
        }
        rt.hostMemoryPressure = { .critical }

        model.acceptDesktopOpen(prompt, install: true)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(stopCount, 1)
        XCTAssertNil(model.desktopActions[ObjectIdentifier(rt)])
        guard case .error(let message)? = model.dialog else {
            return XCTFail("Expected error dialog when critical pressure blocks restart")
        }
        XCTAssertTrue(message.contains("内存压力过高"), "Unexpected error message: \(message)")
    }

    func testRunningAccountWithInstalledDesktopAndSmallRuntimePromptsRestart() throws {
        let fixture = try makeDesktopAppModelFixture(cpus: 2, memoryMiB: 3072)
        defer { fixture.dispose() }
        let model = fixture.model
        let rt = fixture.runtime

        let disk = try DesktopDiskIdentity(disk: fixture.store.paths.disk(rt.id))
        var reg = DesktopAppRegistration(disk: disk, neverAdmitted: false)
        reg.apps = [.init(version: "1:2.0~rc1-1", digest: String(repeating: "b", count: 64))]
        try reg.write(in: fixture.store.paths.accountDir(rt.id), root: fixture.store.paths.root)

        let vm = rt.beginStartAttempt(mode: .hostDirect, bootLabel: nil,
                                      resources: VMResourcePlan(cpus: 2, memoryMiB: 3072),
                                      completion: nil)
        rt.desktopApps.beginVM(vm, disk: disk, registration: reg,
                               share: try DesktopArtifactStore.prepareShare(in: fixture.store.paths),
                               metadata: try DesktopAppMetadataShare(paths: fixture.store.paths, diskID: fixture.diskID),
                               cpus: 2, memoryMiB: 3072)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})

        let row = try XCTUnwrap(model.desktopRow(for: rt))
        XCTAssertEqual(row.spec.text, "重启环境后可用")
        XCTAssertEqual(row.spec.remedy, .restart)
    }

    func testRunningAccountLightConfigWithActualDesktopResourcesPassesHostMemoryCheck() throws {
        let (store, rt, root) = try makeRuntime(cpus: 2, memoryMiB: 3072)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = try DesktopDiskIdentity(disk: store.paths.disk(rt.id))
        let reg = DesktopAppRegistration(disk: disk, neverAdmitted: false)
        let vm = rt.beginStartAttempt(mode: .hostDirect, bootLabel: nil,
                                      resources: VMResourcePlan(cpus: 4, memoryMiB: 6144),
                                      completion: nil)
        rt.desktopApps.beginVM(vm, disk: disk, registration: reg,
                               share: try DesktopArtifactStore.prepareShare(in: store.paths),
                               metadata: try DesktopAppMetadataShare(paths: store.paths, diskID: String(repeating: "a", count: 64)),
                               cpus: 4, memoryMiB: 6144)
        rt.didStartMachine(for: vm, scheduleDeadline: { _ in }, connectGuest: {})

        // config.memoryMiB is 3072, but actual VM has 6144 / 4 cores -> NOT memoryRequired
        XCTAssertFalse(rt.needsRestartForDesktopResources)
        XCTAssertNotEqual(rt.desktopAppProjection.admission, .memoryRequired)
    }

    func testResourceErrorMessagesHaveNoForbiddenJargon() {
        let jargon = ["客机", "虚拟机", "宿主机", "底包", "OAuth", "VM"]
        let messages = [
            VMResourceError.invalidConfig.description,
            VMResourceError.cpuOutOfBounds(requested: 4, min: 1, max: 2).description,
            VMResourceError.memoryOutOfBounds(requestedMiB: 6144, minMiB: 512, maxMiB: 4096).description,
            VMResourceError.criticalMemoryPressure.description,
            VMResourceError.restartRequiredForDesktop.description,
            DesktopAppUX.restartForMemoryNote,
            DesktopAppUX.restartNote(account: "工作"),
            DesktopAppUX.stoppedUpgradeNote,
            DesktopAppUX.upgradeInstallStopped,
            DesktopAppUX.upgradeInstallRunning,
            DesktopAppUX.upgradeSkippedModifiedNote(paths: []),
            DesktopAppUX.upgradeSkippedModifiedNote(paths: ["/home/claude/.bash_profile"]),
            PluginRowSpec.HostCheckbox.partialGuidance,
            PluginRowSpec.HostCheckbox.interruptedUseGuidance,
        ]
        for msg in messages {
            for word in jargon {
                XCTAssertFalse(msg.contains(word), "\(msg) contains forbidden jargon \(word)")
            }
        }
    }

    // MARK: - Helpers

    private func makeRuntime(cpus: Int, memoryMiB: Int) throws -> (AccountStore, AccountRuntime, URL) {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-rp-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let config = makeConfig(cpus: cpus, memoryMiB: memoryMiB)
        try FileManager.default.createDirectory(at: paths.accountDir(config.id), withIntermediateDirectories: true)
        let saved = try store.save(config)
        try Data(count: 4096).write(to: paths.disk(config.id))
        let rt = AccountRuntime(config: saved, store: store)
        return (store, rt, root)
    }

    private struct DesktopFixture {
        let model: AppModel
        let store: AccountStore
        let runtime: AccountRuntime
        let root: URL
        let diskID: String

        @MainActor func dispose() {
            model.shutdownControl()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeDesktopAppModelFixture(cpus: Int, memoryMiB: Int, revokeOld: Bool = false) throws -> DesktopFixture {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-df-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore())
        try store.prepareDirectories()
        let diskID = String(repeating: "a", count: 64)
        let config = makeConfig(cpus: cpus, memoryMiB: memoryMiB, network: .hostDirect, diskID: diskID)
        try FileManager.default.createDirectory(at: paths.accountDir(config.id), withIntermediateDirectories: true)
        _ = try store.save(config)
        try Data(count: 4096).write(to: paths.disk(config.id))

        // Write a valid signed desktop app index + cached library entry so desktopRow & desktopSelection succeed.
        let key = Curve25519.Signing.PrivateKey()
        let manifestDigest = String(repeating: "b", count: 64)
        let pkgDigest = String(repeating: "c", count: 64)
        let app: [String: Any] = [
            "id": DesktopGuest.appID,
            "name": DesktopAppUX.name,
            "version": "1:2.0~rc1-1",
            "min_app_version": "0.0.0",
            "variants": [[
                "base_disk_id": diskID,
                "architecture": "arm64",
                "manifest_sha256": manifestDigest,
                "manifest_size": 256,
                "artifacts": [[
                    "sha256": pkgDigest,
                    "size": 1024,
                    "url": "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb",
                ]],
            ]],
        ]
        let iso = ISO8601DateFormatter()
        let now = Date()
        let payload = try JSONSerialization.data(withJSONObject: [
            "format": "cchouse-desktop-app-index",
            "version": 1,
            "serial": 1,
            "issued_at": iso.string(from: now.addingTimeInterval(-60)),
            "expires_at": iso.string(from: now.addingTimeInterval(86_400)),
            "apps": [app],
            "revoked": revokeOld ? [["id": DesktopGuest.appID, "version": "1.0"]] : [],
        ], options: .sortedKeys)
        let sig = try key.signature(for: Data("cchouse-desktop-app-index-v1\0".utf8) + payload)
        let envelopeData = try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(payload),
            "signatures": [["key_id": DesktopAppRules.keyID(key.publicKey), "sig": DesktopAppRules.base64URL(sig)]],
        ])
        let artifactStore = DesktopArtifactStore(paths: paths, keys: [key.publicKey])
        let verified = try artifactStore.accept(envelopeData)

        let library: [String: Any] = [
            "version": 1,
            "entries": [[
                "id": DesktopAppRules.appID,
                "name": DesktopAppUX.name,
                "state": "cached",
                "bundles": [],
            ]],
        ]
        try FileOps.writeAtomically(JSONSerialization.data(withJSONObject: library), to: paths.appLibraryFile, mode: 0o600)

        _ = NSApplication.shared
        let model = try AppModel(paths: paths, secrets: MemorySecretStore())
        model.desktopHostVersion = { "0.1.28" }
        var cachedLibrary = DesktopAppLibrary()
        cachedLibrary.entries = [.init(app: verified.apps[0])]
        model.store.desktopCatalog.setIndexForTesting(verified, library: cachedLibrary)
        let rt = try XCTUnwrap(model.runtime(config.id))
        model.selectedID = rt.id
        return DesktopFixture(model: model, store: store, runtime: rt, root: root, diskID: diskID)
    }
}
