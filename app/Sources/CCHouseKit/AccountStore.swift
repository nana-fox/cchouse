import CCHCore
import Foundation
import Virtualization

/// Owns the on-disk layout (storage-layout.md). All methods are synchronous file operations.
final class AccountStore {
    let paths: CCHPaths
    /// Node secrets: `$CCHOUSE_HOME/secrets/` (0600 files); memory under tests.
    let secrets: SecretStore

    enum StoreError: Error, CustomStringConvertible {
        case baseMissing, exists(AccountID), notFound(AccountID)
        case illegalTransition(from: NetworkMode, to: NetworkMode), missingNode
        case lockViolation(AccountID, NetworkMode), baseTooOld, upgradePending(AccountID)
        case rollbackFailed(AccountID, cause: String, rollback: String)
        case idMismatch(dir: AccountID, config: AccountID)
        var description: String {
            switch self {
            case .idMismatch(let d, let c): return "accounts/\(d)/config.json 声明的账号是 \(c)：目录与配置不一致，已拒绝加载"
            case .lockViolation(let id, let m):
                return "账号 \(id) 已锁定为固定节点（零直连），但 config.json 被改成了 \(m.rawValue)：已拒绝加载/保存，请恢复为 fixed_node"
            case .baseTooOld: return "当前运行环境版本过旧，请先在 cchouse 偏好设置中更新运行环境以支持本机网络模式"
            case .illegalTransition(let a, let b): return "不允许从 \(a.rawValue) 切换到 \(b.rawValue)（固定节点为单向锁定）"
            case .missingNode: return "固定节点模式必须提供节点"
            case .baseMissing: return "未找到运行环境，请先在 cchouse 中获取运行环境（首页或偏好设置 → 运行环境）"
            case .exists(let id): return "账号 \(id) 已存在"
            case .upgradePending(let id): return "账号 \(id) 有一次未完成的环境升级（账号目录 .upgrade-old），请重启 cchouse 让它自动回滚"
            case .rollbackFailed(let id, let cause, let rb):
                return "账号 \(id) 升级失败（\(cause)），且回滚失败（\(rb)）。升级前的磁盘保留在账号目录 .upgrade-old 中，账号已停用，重启 cchouse 会再次尝试回滚"
            case .notFound(let id): return "账号 \(id) 不存在"
            }
        }
    }

    /// Called on *every* refused write (AppModel shows it to the user); the write itself is blocked.
    var onLayoutRefusal: ((DataLayout.Refusal) -> Void)?

    init(paths: CCHPaths, secrets: SecretStore? = nil) {
        self.paths = paths
        self.secrets = secrets ?? SecretStorePolicy.make(root: paths.root)
    }

    /// Refuses old cchouse-cli / unmarked roots before creating anything (DataLayout).
    func prepareDirectories() throws {
        do { try DataLayout.prepare(paths.root) } catch let r as DataLayout.Refusal { onLayoutRefusal?(r); throw r }
        let fm = FileManager.default
        for d in [paths.root, paths.baseDir, paths.accountsDir, paths.runDir] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        chmod(paths.runDir.path, 0o700)
        linkConvenienceRun()
    }

    /// `~/.cchouse/run` → `run/` for the default root only (never clobbers a user file).
    private func linkConvenienceRun() {
        guard ProcessInfo.processInfo.environment["CCHOUSE_HOME"] == nil else { return }
        let link = CCHPaths.convenienceRunLink
        let fm = FileManager.default
        if let dest = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            if dest == paths.runDir.path { return }
            try? fm.removeItem(at: link)
        } else if fm.fileExists(atPath: link.path) {
            return
        }
        try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.createSymbolicLink(at: link, withDestinationURL: paths.runDir)
    }

    /// Re-checked before every write: the root must still be ours (marker present, no cchouse-cli traces).
    /// A refusal is reported each time (never swallowed) and the write does not happen.
    func ensureLayout() throws {
        var refusal = DataLayout.check(paths.root)
        if refusal == nil, !FileManager.default.fileExists(atPath: DataLayout.marker(in: paths.root).path) {
            refusal = .unmarked(root: paths.root.path)
        }
        guard let refusal else { return }
        NSLog("cchouse: data_root_refused")
        onLayoutRefusal?(refusal)
        throw refusal
    }

    var baseAvailable: Bool {
        FileManager.default.fileExists(atPath: paths.baseDisk.path) && FileManager.default.fileExists(atPath: paths.baseEFI.path)
    }

    func loadAll() -> [AccountConfig] { loadAllReporting().configs }

    struct LoadedAccounts {
        var configs: [AccountConfig]
        var failures: [(AccountID, Error)] = []
        var enumerationError: Error?
    }

    /// Accounts that fail to load (unreadable config, one-way lock violated) are left out *and* reported.
    func loadAllReporting() -> LoadedAccounts {
        if let refusal = DataLayout.check(paths.root) { return LoadedAccounts(configs: [], enumerationError: refusal) }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path) }
        catch { return LoadedAccounts(configs: [], enumerationError: error) }
        var configs: [AccountConfig] = [], failures: [(AccountID, Error)] = []
        for id in names.compactMap(AccountID.init) {
            do { configs.append(try load(id)) } catch {
                // config.json never holds secrets, so its load error is safe to log.
                NSLog("cchouse: account \(id.rawValue) not loaded: \(error)")
                failures.append((id, error))
            }
        }
        return LoadedAccounts(configs: configs.sorted { $0.createdAt < $1.createdAt }, failures: failures)
    }

    /// A legacy global opt-out is the fail-closed marker until every saved account carries it.
    /// A partial write is safe to retry: accounts already written as off need no further change.
    func migrateClipboardOptOut(_ state: GlobalState, accounts: inout LoadedAccounts) throws -> GlobalState {
        guard !state.clipboardSync, accounts.enumerationError == nil, accounts.failures.isEmpty else { return state }
        for i in accounts.configs.indices where accounts.configs[i].clipboardSync {
            var config = accounts.configs[i]
            config.clipboardSync = false
            try save(config)
            accounts.configs[i] = config
        }
        var migrated = state
        migrated.clipboardSync = true
        try writeState(migrated)
        return migrated
    }

    var baseCapabilities: Set<GuestCapability> { BaseManifest.capabilities(at: paths.baseManifest) }

    /// Installed base identity (version, build time, capabilities) for BaseUpgradePolicy.
    var baseInfo: BaseUpgradePolicy.Base { .init(manifest: try? Data(contentsOf: paths.baseManifest)) }

    /// SHA-256 of the published archive the installed base came from (written by `BaseInstaller`).
    var baseArchiveSHA256: String? {
        (try? String(contentsOf: paths.baseDir.appendingPathComponent(BaseInstaller.archiveSHAName), encoding: .utf8))
            .flatMap(BaseManifest.normalizeSHA256)
    }

    func isFixedNodeLocked(_ id: AccountID) -> Bool { FileManager.default.fileExists(atPath: paths.fixedNodeLock(id).path) }

    /// config.json is user-editable, so the one-way lock is *not* proven by it: a separate lock file,
    /// written whenever the account is saved as `fixed_node` and never removed (except by delete, or when
    /// the very save that created it fails), wins.
    /// An account with an unfinished upgrade (`.upgrade-old/` mark) is refused unless `allowPendingUpgrade`
    /// (the upgrade itself): a half-swapped disk is never booted by a normal load.
    func load(_ id: AccountID, allowPendingUpgrade: Bool = false) throws -> AccountConfig {
        if !allowPendingUpgrade, upgradeState(id) != nil { throw StoreError.upgradePending(id) }
        let config = try AccountConfig.decode(Data(contentsOf: paths.configFile(id)))
        // The directory (disk, EFI, lock file) and the config must name the same account: no borrowing
        // another account's locked disk through a copied / renamed config.json.
        guard config.id == id else { throw StoreError.idMismatch(dir: id, config: config.id) }
        if isFixedNodeLocked(id) {
            guard config.network == .fixedNode else { throw StoreError.lockViolation(id, config.network) }
        } else if config.network == .fixedNode, DataLayout.check(paths.root) == nil {
            // Pre-lock configs, or a crash between config and lock write. Still loadable if this fails.
            do { try writeFixedNodeLock(id) } catch { NSLog("cchouse: account \(id.rawValue) fixed_node lock not written: \(error)") }
        }
        return config
    }

    private func writeFixedNodeLock(_ id: AccountID) throws {
        try FileOps.writeAtomically(Data("fixed_node\n".utf8), to: paths.fixedNodeLock(id), mode: 0o600)
    }

    /// Every write re-checks the one-way network lock (lock file first, then what is on disk): once an
    /// account is `fixed_node` it can never go back to `host_direct` / `offline`, whoever calls `save`.
    func save(_ config: AccountConfig) throws {
        try ensureLayout()
        if config.network == .fixedNode && config.proxy == nil { throw StoreError.missingNode }
        if config.network != .fixedNode && isFixedNodeLocked(config.id) {
            throw StoreError.lockViolation(config.id, config.network)
        }
        if let current = try? load(config.id, allowPendingUpgrade: true), !NetworkMode.canTransition(from: current.network, to: config.network) {
            throw StoreError.illegalTransition(from: current.network, to: config.network)
        }
        // Lock first: if it cannot be written, the fixed_node config is not written either.
        // (Checked after `load` above, which heals the lock of an on-disk fixed_node config.)
        let newLock = config.network == .fixedNode && !isFixedNodeLocked(config.id)
        if config.network == .fixedNode { try writeFixedNodeLock(config.id) }
        do {
            try FileOps.writeAtomically(config.encoded(), to: paths.configFile(config.id), mode: 0o600)
        } catch {
            // The upgrade did not happen: a lock this call just created must not pin the old mode.
            if newLock { try? FileManager.default.removeItem(at: paths.fixedNodeLock(config.id)) }
            throw error
        }
    }

    func loadState() -> GlobalState {
        (try? JSONDecoder().decode(GlobalState.self, from: Data(contentsOf: paths.stateFile))) ?? GlobalState()
    }

    /// Best-effort for UI state (selection, window); a refusal is already reported via onLayoutRefusal.
    func saveState(_ s: GlobalState) { try? writeState(s) }

    /// Writes state.json or throws (callers whose result is reported, e.g. `cch use`, must not claim success).
    func writeState(_ s: GlobalState) throws {
        try ensureLayout()
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileOps.writeAtomically(try e.encode(s), to: paths.stateFile, mode: 0o600)
    }

    /// clonefile the golden disk + EFI store, mint MAC + machine identifier, persist config and secret.
    /// `node`/`secret` are required for `fixed_node` and must be nil otherwise (offline / host_direct
    /// accounts hold no secret at all).
    func create(id: AccountID, displayName: String, tier: SizeTier, network: NetworkMode = .fixedNode,
                node: NodeSpec?, secret: ProxySecret?, probe: AccountConfig.Probe?) throws -> AccountConfig {
        try ensureLayout()
        let proxy: AccountConfig.Proxy?
        switch (network, node, secret) {
        case (.fixedNode, let n?, let s?): proxy = Self.proxyBlock(id: id, node: n, secret: s)
        case (.fixedNode, _, _): throw StoreError.missingNode
        default: proxy = nil
        }
        guard baseAvailable else { throw StoreError.baseMissing }
        let caps = baseCapabilities
        if network == .hostDirect && !caps.contains(.netmodeDHCP) { throw StoreError.baseTooOld }
        let dir = paths.accountDir(id)
        guard !FileManager.default.fileExists(atPath: dir.path) else { throw StoreError.exists(id) }
        try FileManager.default.createDirectory(at: paths.logsDir(id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try cloneDisks(id)
            if network == .fixedNode, let secret { try secrets.save(secret, for: id) }
            let config = AccountConfig(
                id: id, displayName: displayName,
                macAddress: VZMACAddress.randomLocallyAdministered().string,
                cpus: tier.cpus, memoryMiB: tier.memoryMiB,
                network: network, proxy: proxy,
                lastProbe: network == .fixedNode ? probe : nil, sharedFolders: [], clipboardSync: true, createdAt: Date(),
                machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString(),
                guestCapabilities: caps, baseVersion: baseInfo.version)
            try save(config)
            return config
        } catch {
            try? FileManager.default.removeItem(at: dir)
            secrets.delete(id)
            throw error
        }
    }

    /// Non-secret `proxy` block for config.json (the link itself lives only in secrets/<id>.json).
    static func proxyBlock(id: AccountID, node: NodeSpec, secret: ProxySecret) -> AccountConfig.Proxy {
        .init(mode: secret.isTwoHop ? "two_hop" : "single", proto: node.proto.rawValue,
              endpointLabel: node.preview, keychainRef: AccountConfig.keychainRef(for: id))
    }

    private func cloneDisks(_ id: AccountID) throws {
        try FileOps.clone(paths.baseDisk, to: paths.disk(id))
        try FileOps.clone(paths.baseEFI, to: paths.efi(id))
        chmod(paths.disk(id).path, 0o600)
        chmod(paths.efi(id).path, 0o600)
    }

    /// 重置环境: fresh disk + EFI from the golden image; config (node, folders, MAC, identity) kept, and
    /// re-tagged with the current base's capabilities (folders move to that image's share root).
    @discardableResult
    func reset(_ id: AccountID) throws -> AccountConfig {
        try ensureLayout()
        guard baseAvailable else { throw StoreError.baseMissing }
        var config = try load(id)
        let caps = baseCapabilities
        if config.network == .hostDirect && !caps.contains(.netmodeDHCP) { throw StoreError.baseTooOld }
        let fm = FileManager.default
        let stash = paths.accountDir(id).appendingPathComponent(".reset-old", isDirectory: true)
        try? fm.removeItem(at: stash)
        try fm.createDirectory(at: stash, withIntermediateDirectories: true)
        try fm.moveItem(at: paths.disk(id), to: stash.appendingPathComponent("disk.raw"))
        try? fm.moveItem(at: paths.efi(id), to: stash.appendingPathComponent("efi.nvram"))
        do {
            try cloneDisks(id)
            try? fm.removeItem(at: stash)
        } catch {
            try? fm.removeItem(at: paths.disk(id)); try? fm.removeItem(at: paths.efi(id))
            try? fm.moveItem(at: stash.appendingPathComponent("disk.raw"), to: paths.disk(id))
            try? fm.moveItem(at: stash.appendingPathComponent("efi.nvram"), to: paths.efi(id))
            throw error
        }
        config.guestCapabilities = caps
        config.baseVersion = baseInfo.version
        config.sharedFolders = config.sharedFolders.map { $0.rooted(at: config.shareRoot) }
        try save(config)
        return config
    }

    // MARK: 升级环境（保留登录态）

    /// Host side of the guest's login-state backup (`claude-home.tgz`), shared into the VM while it runs.
    func upgradeStaging(_ id: AccountID) -> URL { paths.accountDir(id).appendingPathComponent(".upgrade", isDirectory: true) }
    /// The pre-upgrade disk, EFI store and config, kept until the restored login is confirmed.
    func upgradeOld(_ id: AccountID) -> URL { paths.accountDir(id).appendingPathComponent(".upgrade-old", isDirectory: true) }

    /// Fresh 0700 staging directory (any earlier leftover removed).
    @discardableResult
    func prepareUpgradeStaging(_ id: AccountID) throws -> URL {
        try ensureLayout()
        let dir = upgradeStaging(id)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// Persisted phase of an upgrade (`.upgrade-old/state`): what a crash recovery must do.
    enum UpgradeState: String {
        /// Old disk being moved aside / new one cloned: roll back.
        case swapping
        /// New disk in place, login not yet confirmed: roll back.
        case swapped
        /// Restored login verified, old disk being deleted: finish the delete, never roll back.
        case committing
    }

    private func upgradeStateFile(_ id: AccountID) -> URL { upgradeOld(id).appendingPathComponent("state") }

    func upgradeState(_ id: AccountID) -> UpgradeState? {
        guard FileManager.default.fileExists(atPath: upgradeOld(id).path) else { return nil }
        let raw = (try? String(contentsOf: upgradeStateFile(id), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.flatMap(UpgradeState.init) ?? .swapping // dir without a readable state: treat as unfinished
    }

    private func setUpgradeState(_ id: AccountID, _ state: UpgradeState) throws {
        try FileOps.writeAtomically(Data((state.rawValue + "\n").utf8), to: upgradeStateFile(id), mode: 0o600)
    }

    /// Swaps in a fresh clone of the current base (VM must be stopped). The old disk / EFI / config stay
    /// in `.upgrade-old/` (with a persisted `state`) until `commitUpgrade` or `rollbackUpgrade`; node,
    /// folders, MAC and identity are kept. A failed swap is rolled back here; if that fails too, both
    /// errors are reported and the account stays marked (it is not loaded again until recovered).
    @discardableResult
    func beginUpgrade(_ id: AccountID) throws -> AccountConfig {
        try ensureLayout()
        guard baseAvailable else { throw StoreError.baseMissing }
        var config = try load(id)
        let base = baseInfo
        if config.network == .hostDirect && !base.capabilities.contains(.netmodeDHCP) { throw StoreError.baseTooOld }
        let fm = FileManager.default
        let old = upgradeOld(id)
        guard !fm.fileExists(atPath: old.path) else { throw StoreError.upgradePending(id) }
        try fm.createDirectory(at: old, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try FileOps.writeAtomically(try config.encoded(), to: old.appendingPathComponent("config.json"), mode: 0o600)
            try setUpgradeState(id, .swapping)
        } catch {
            try? fm.removeItem(at: old) // nothing moved yet
            throw error
        }
        do {
            try fm.moveItem(at: paths.disk(id), to: old.appendingPathComponent("disk.raw"))
            if fm.fileExists(atPath: paths.efi(id).path) { try fm.moveItem(at: paths.efi(id), to: old.appendingPathComponent("efi.nvram")) }
            try cloneDisks(id)
            config.guestCapabilities = base.capabilities
            config.baseVersion = base.version
            config.sharedFolders = config.sharedFolders.map { $0.rooted(at: config.shareRoot) }
            try save(config)
            try setUpgradeState(id, .swapped)
            return config
        } catch {
            do { try rollbackUpgrade(id) } catch let rb {
                NSLog("cchouse: account \(id.rawValue) upgrade rollback failed: \(rb)")
                throw StoreError.rollbackFailed(id, cause: "\(error)", rollback: "\(rb)")
            }
            throw error
        }
    }

    /// The restored login was verified on the new disk: drop the old disk and the backup. The
    /// `committing` mark goes first, so a crash half-way finishes the delete instead of rolling back.
    func commitUpgrade(_ id: AccountID) throws {
        try setUpgradeState(id, .committing)
        try FileManager.default.removeItem(at: upgradeOld(id))
        try? FileManager.default.removeItem(at: upgradeStaging(id))
    }

    /// Puts the pre-upgrade disk / EFI back and restores the disk-related config fields (capabilities,
    /// base version, share root). Node, folders and other settings changed meanwhile are kept.
    /// Throws (and keeps `.upgrade-old/` and its mark) when the account cannot be put back as it was.
    @discardableResult
    func rollbackUpgrade(_ id: AccountID) throws -> AccountConfig? {
        let fm = FileManager.default
        let old = upgradeOld(id)
        guard let state = upgradeState(id) else { return nil }
        guard state != .committing else {
            // The new disk was already verified: finishing the commit is the only consistent outcome.
            try fm.removeItem(at: old)
            try? fm.removeItem(at: upgradeStaging(id))
            return try load(id)
        }
        let oldDisk = old.appendingPathComponent("disk.raw"), oldEFI = old.appendingPathComponent("efi.nvram")
        let beforeData = try? Data(contentsOf: old.appendingPathComponent("config.json"))
        if beforeData == nil, !fm.fileExists(atPath: oldDisk.path), !fm.fileExists(atPath: oldEFI.path),
           fm.fileExists(atPath: paths.disk(id).path) {
            // Cut short before anything moved: the account is untouched.
            try fm.removeItem(at: old)
            try? fm.removeItem(at: upgradeStaging(id))
            return try load(id)
        }
        if fm.fileExists(atPath: oldDisk.path) {
            try? fm.removeItem(at: paths.disk(id))
            try fm.moveItem(at: oldDisk, to: paths.disk(id))
        } else if state == .swapped || !fm.fileExists(atPath: paths.disk(id).path) {
            throw StoreError.rollbackFailed(id, cause: "升级中断", rollback: "找不到升级前的磁盘")
        } // else `swapping` before the move: the original disk never left
        if fm.fileExists(atPath: oldEFI.path) {
            try? fm.removeItem(at: paths.efi(id))
            try fm.moveItem(at: oldEFI, to: paths.efi(id))
        }
        guard let beforeData else { throw StoreError.rollbackFailed(id, cause: "升级中断", rollback: "找不到升级前的配置") }
        let before = try AccountConfig.decode(beforeData)
        var config = try load(id, allowPendingUpgrade: true)
        config.guestCapabilities = before.guestCapabilities
        config.baseVersion = before.baseVersion
        config.sharedFolders = config.sharedFolders.map { $0.rooted(at: config.shareRoot) }
        try save(config)
        try fm.removeItem(at: old)
        try? fm.removeItem(at: upgradeStaging(id))
        return config
    }

    struct UpgradeRecovery {
        var rolledBack: [AccountID] = []
        var completed: [AccountID] = []
        /// Still marked: these accounts are not loaded (load throws `upgradePending`) until fixed.
        var failed: [(AccountID, Error)] = []
    }

    /// At launch: an upgrade cut short goes back to the old disk (it still has the login), or — when the
    /// restored login had already been verified — finishes its commit.
    func recoverInterruptedUpgrades() -> UpgradeRecovery {
        var out = UpgradeRecovery()
        guard DataLayout.check(paths.root) == nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path) else { return out }
        for id in names.compactMap(AccountID.init) {
            guard let state = upgradeState(id) else {
                try? FileManager.default.removeItem(at: upgradeStaging(id))
                continue
            }
            do {
                try rollbackUpgrade(id)
                if state == .committing { out.completed.append(id) } else { out.rolledBack.append(id) }
            } catch {
                NSLog("cchouse: account \(id.rawValue) upgrade recovery failed: \(error)")
                out.failed.append((id, error))
            }
        }
        return out
    }

    func delete(_ id: AccountID) throws {
        try ensureLayout()
        secrets.delete(id)
        try FileManager.default.removeItem(at: paths.accountDir(id))
    }
}
