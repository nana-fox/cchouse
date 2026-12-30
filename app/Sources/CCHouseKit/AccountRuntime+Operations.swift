import CCHCore
import Foundation

// Account operation permits and admission: quit sealing, operation and extension-edit permits, the
// permits held until VZ confirms a stop, and the lifecycle refusal shared by every entry point.

extension AccountRuntime {
    func closeAdmission() {
        admissionClosed = true
        deferredDesktopGrant = nil
        exitOwnerSnapshot = stopClaimOwner
        // account-txn: quit revokes every write permit now, including one held for an unconfirmed stop.
        permitReleaseAwaitsStop = false
        releaseAfterStop = nil
        if let held = pluginPermitAfterStop { store.release(held) }
        pluginPermitAfterStop = nil
        cancelWakeClockSync()
        cancelPendingStartYield(error: RuntimeError("cchouse 正在退出"))
        plugins.configurationChanged()
        desktopApps.permissionChanged()
        onExternalSessionsRevoked?()
        cancelActiveOperation()
        if let operation { finishOperation(operation) }
        if let pluginEdit { finishPluginEdit(pluginEdit.permit) }
        netGate.close()
        cancelAllProbes()
        pauseNetwork()
        guest.setInteractionsAllowed(false)
        terminal.close()
        applyIMEState(.inactive)
        vmView?.setGuestMachine(nil)
    }

    func registerOperationCancel(_ cancel: (() -> Void)?) {
        operationCancel = cancel
    }

    func cancelActiveOperation() {
        let cancel = operationCancel
        operationCancel = nil
        cancel?()
    }

    var isResetting: Bool { operation?.kind == .reset }

    func beginOperation(_ kind: OperationKind) -> OperationPermit? {
        guard kind != .configurePlugin, lifecycleRefusal == nil else { return nil }
        guard let permit = store.reserve(kind, for: id) else { return nil }
        operation = permit
        plugins.permissionChanged()
        desktopApps.permissionChanged()
        // A live gateway binding changes network admission only. NAT must stop below.
        if kind != .desktopApps && (kind != .bind || vmState != .running || bootedMode == .hostDirect) {
            onExternalSessionsRevoked?()
        }
        return permit
    }

    /// Share the store's write exclusion with lifecycle operations, while gating only the edited
    /// extension. An extension edit leaves VM, terminal, browser and SSH admission alone.
    func beginPluginEdit(_ id: String) -> OperationPermit? {
        reservePluginChange(suspending: id)
    }

    func beginPluginTrial() -> OperationPermit? {
        reservePluginChange(suspending: nil)
    }

    private func reservePluginChange(suspending id: String?) -> OperationPermit? {
        guard !admissionClosed, !stopWedged, vmState != .stopping, pluginPermitAfterStop == nil,
              !MediaOccupancy.shared.occupies(paths.accountDir(self.id)),
              let permit = store.reserve(.configurePlugin, for: self.id) else { return nil }
        pluginEdit = (id, permit)
        if id != nil { plugins.pluginEditBegan() }
        return permit
    }

    /// Ends the edit logically at once. Outside quit, while VZ has not confirmed a stop, the store
    /// reservation stays held so no new edit can write settings or credentials until teardown.
    func finishPluginEdit(_ permit: OperationPermit) {
        guard let edit = pluginEdit, edit.permit == permit else { return }
        if !admissionClosed, stopWedged || vmState == .stopping || permitReleaseAwaitsStop {
            pluginPermitAfterStop = permit
        } else {
            store.release(permit)
        }
        pluginEdit = nil
        if edit.id != nil { plugins.configurationChanged() }
        applyDeferredDesktopGrant()
    }

    func ownsPluginStopPermit(_ permit: OperationPermit) -> Bool {
        switch permit.kind {
        case .configurePlugin: return pluginBeingEdited != nil && pluginEdit?.permit == permit
        case .exportBackup: return operation == permit
        default: return false
        }
    }

    func finishOperation(_ permit: OperationPermit) {
        guard operation == permit else { return }
        operationCancel = nil
        if !admissionClosed, stopWedged || vmState == .stopping || permitReleaseAwaitsStop {
            releaseAfterStop = permit
            return
        }
        releaseAfterStop = nil
        store.release(permit)
        operation = nil
        plugins.permissionChanged()
        desktopApps.permissionChanged()
        desktopApps.operationFinished()
        applyDeferredDesktopGrant()
    }

    /// An alert can outlive a concurrent CLI start. Never change the binding of a live VM.
    func authorizeDesktop(_ grant: DesktopAppRegistration.Grant) throws {
        desktopApps.refreshRegistration()
        guard !admissionClosed, lifecycleRefusal == nil, pluginEdit == nil,
              grant == desktopApps.presentation.grant else { throw DesktopAppError.busy }
        if vmState == .running || vmState == .starting {
            desktopGrantFailed = false
            deferredDesktopGrant = grant
            return
        }
        guard vmState == .stopped, let permit = beginOperation(.desktopApps) else { throw DesktopAppError.busy }
        defer {
            desktopApps.refreshRegistration()
            finishOperation(permit)
        }
        try requireStopped(permit)
        deferredDesktopGrant = nil
        try store.authorizeDesktop(grant, owner: permit)
        desktopGrantFailed = false
    }

    func applyDeferredDesktopGrant(afterBinding binding: OperationPermit? = nil) {
        guard let grant = deferredDesktopGrant, !admissionClosed, vmState == .stopped, vm == nil,
              operation == binding, pluginEdit == nil, !stopWedged, !permitReleaseAwaitsStop,
              !MediaOccupancy.shared.occupies(paths.accountDir(id)) else { return }
        deferredDesktopGrant = nil
        do {
            if let binding {
                try requireStopped(binding)
                defer { desktopApps.refreshRegistration() }
                try store.authorizeDesktopAfterBinding(grant, binding: binding)
            } else {
                try authorizeDesktop(grant)
            }
        } catch {
            // The next start clears ordinary VM errors, including during a binding restart.
            desktopGrantFailed = true
        }
    }

    func requireStopped(_ permit: OperationPermit) throws {
        guard !stopWedged, operation == permit, vm == nil, vmState == .stopped,
              !MediaOccupancy.shared.occupies(paths.accountDir(id)) else {
            throw RuntimeError("环境尚未停止，磁盘未更改")
        }
    }

    /// Holds the account from the stop request through the caller's final start callback or error.
    /// A callback cancelled by app quit or force-stop fires `onFailure(CancellationError())` once
    /// so async callers awaiting this operation never leak a continuation.
    @discardableResult
    func runStoppedOperation(_ kind: OperationKind, requestStop: ((@escaping () -> Void) -> Void)? = nil,
                             onFailure: @escaping (Error) -> Void,
                             perform: @escaping (OperationPermit) throws -> Void) -> Bool {
        guard let permit = beginOperation(kind) else { return false }
        var settled = false
        registerOperationCancel { [weak self] in
            guard !settled else { return }
            settled = true
            self?.finishOperation(permit)
            onFailure(CancellationError())
        }
        let stopped = { [weak self] in
            guard let self, !settled else { return }
            guard self.operation == permit else {
                settled = true
                onFailure(CancellationError())
                return
            }
            settled = true
            self.registerOperationCancel(nil)
            do {
                try self.requireStopped(permit)
                if kind == .restart { self.finishOperation(permit) }
                try perform(permit)
            } catch {
                self.finishOperation(permit)
                onFailure(error)
            }
        }
        if let requestStop { requestStop(stopped) }
        else { stop(owner: permit, completion: stopped) }
        return true
    }

    var lifecycleRefusal: String? { lifecycleRefusal(for: nil) }

    func lifecycleRefusal(for owner: OperationPermit?) -> String? {
        if admissionClosed { return "cchouse 正在退出" }
        if stopWedged || MediaOccupancy.shared.occupies(paths.accountDir(id)) { return "环境未能停止，请重启 cchouse" }
        if upgradeTask != nil, owner != operation { return operationStatus }
        switch store.state(of: id, owner: owner) {
        case .absent: return "环境不存在"
        case .idle: return owner == nil ? nil : "环境操作已取消"
        case .operating(let permit):
            return owner == permit || (owner == nil && pluginEdit?.permit == permit) ? nil : permit.kind.status
        case .recovering: return "正在恢复环境"
        case .blocked(.bind): return "网络绑定尚未恢复，请重启 cchouse"
        case .blocked(.reset): return "正在恢复环境，请重启 cchouse"
        case .blocked: return "环境有未完成的操作，暂不可用"
        }
    }
}
