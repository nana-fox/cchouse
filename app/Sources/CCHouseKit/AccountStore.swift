import CCHCore
import Darwin
import Foundation
import Virtualization

/// Owns the on-disk layout (storage-layout.md). All methods are synchronous file operations.
final class AccountStore {
    let paths: CCHPaths
    // A verified base swap must not interleave with inspecting and cloning the installed image.
    let baseLock = NSLock()
    private let convenienceRunLink: () -> URL
    /// Node secrets: `$CCHOUSE_HOME/secrets/` (0600 files); memory under tests.
    let secrets: SecretStore

    enum StoreError: Error, CustomStringConvertible {
        case baseMissing, exists(AccountID), notFound(AccountID)
        case illegalTransition(from: NetworkMode, to: NetworkMode), missingNode
        case lockViolation(AccountID, NetworkMode), baseTooOld, upgradePending(AccountID)
        case resetPending(AccountID), bindingPending(AccountID), bindingRequired
        case upgradeTargetChanged, noUpgradeTarget, uncertainLegacyRollback(AccountID)
        case rollbackFailed(AccountID, cause: String, rollback: String)
        case idMismatch(dir: AccountID, config: AccountID)
        var description: String {
            switch self {
            case .idMismatch(let d, let c): return "accounts/\(d)/config.json 声明的账号是 \(c)：目录与配置不一致，已拒绝加载"
            case .lockViolation(let id, let m):
                return "账号 \(id) 已锁定为固定节点（零直连），但 config.json 被改成了 \(m.rawValue)：已拒绝加载/保存，请恢复为 fixed_node"
            case .resetPending(let id): return "账号 \(id) 有未完成的重置，请重启 cchouse 让它恢复"
            case .bindingPending(let id): return "账号 \(id) 有未完成的节点绑定，请重启 cchouse 让它恢复"
            case .bindingRequired: return "请通过绑定固定节点完成这次网络切换"
            case .upgradeTargetChanged: return "运行环境在备份期间已更换或与弹框时不同，请重新打开升级确认"
            case .uncertainLegacyRollback(let id):
                return "无法确认账号 \(id) 当前磁盘属于升级前的环境。请先复制整个账号目录保留原件，再从升级前的备份恢复或联系支持。"
            case .noUpgradeTarget: return "当前运行环境不能作为这个账号的升级目标"
            case .baseTooOld: return "当前运行环境版本过旧，请先选择「更新运行环境」"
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

    init(paths: CCHPaths, secrets: SecretStore? = nil,
         convenienceRunLink: @escaping () -> URL = { CCHPaths.convenienceRunLink }) {
        self.paths = paths
        self.convenienceRunLink = convenienceRunLink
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
        guard !SecretStorePolicy.isUnderTest,
              ProcessInfo.processInfo.environment["CCHOUSE_HOME"] == nil,
              paths.root.path == CCHPaths.resolve(environment: [:]).root.path else { return }
        Self.installConvenienceRunLink(at: convenienceRunLink(), target: paths.runDir)
    }

    /// The fixed destination never needs replacing. Pin the real, user-owned parent with a dirfd and
    /// let symlinkat fail if an entry appears after the check.
    static func installConvenienceRunLink(at link: URL, target: URL) {
        let parent = link.deletingLastPathComponent()
        if mkdir(parent.path, 0o700) != 0 && errno != EEXIST { return }
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), (st.st_mode & 0o022) == 0,
              fstatat(fd, link.lastPathComponent, &st, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return }
        _ = symlinkat(target.path, fd, link.lastPathComponent)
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

    @discardableResult
    func requireCloneBase(matching confirmed: UpgradeTarget? = nil) throws -> BaseUpgradePolicy.Base {
        let base = baseInfo
        if let confirmed, !baseAvailable || UpgradeTarget(base: base) != confirmed {
            throw StoreError.upgradeTargetChanged
        }
        guard baseAvailable else { throw StoreError.baseMissing }
        guard base.capabilities.isSuperset(of: BaseManifest.required) else { throw StoreError.baseTooOld }
        return base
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
    func load(_ id: AccountID, allowPendingUpgrade: Bool = false, allowPendingReset: Bool = false) throws -> AccountConfig {
        if bindingPending(id) { throw StoreError.bindingPending(id) }
        if !allowPendingReset, resetPending(id) { throw StoreError.resetPending(id) }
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
    func save(_ config: AccountConfig, allowPendingReset: Bool = false) throws {
        try ensureLayout()
        if bindingPending(config.id) { throw StoreError.bindingPending(config.id) }
        if !allowPendingReset, resetPending(config.id) { throw StoreError.resetPending(config.id) }
        if config.network == .fixedNode && config.proxy == nil { throw StoreError.missingNode }
        if config.network != .fixedNode && isFixedNodeLocked(config.id) {
            throw StoreError.lockViolation(config.id, config.network)
        }
        if let current = try? load(config.id, allowPendingUpgrade: true, allowPendingReset: allowPendingReset) {
            guard NetworkMode.canTransition(from: current.network, to: config.network) else {
                throw StoreError.illegalTransition(from: current.network, to: config.network)
            }
            if current.network != .fixedNode, config.network == .fixedNode { throw StoreError.bindingRequired }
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

    private struct BindingIntent: Codable {
        let original: Data
        let target: Data
        var ready = false
    }

    enum BindingCheckpoint: CaseIterable {
        case intentWritten, secretWritten, readyWritten, lockWritten, configWritten
    }

    private func bindingIntentURL(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent(".fixed-node-binding.json")
    }

    func bindingPending(_ id: AccountID) -> Bool {
        FileManager.default.fileExists(atPath: bindingIntentURL(id).path)
    }

    /// The intent contains only the two non-secret config records. The credential stays in SecretStore.
    /// No lock is written before the intent confirms its credential was stored.
    func bindFixedNode(_ target: AccountConfig, secret: ProxySecret,
                       checkpoint: (BindingCheckpoint) throws -> Void = { _ in }) throws {
        try ensureLayout()
        let id = target.id
        let current = try load(id)
        guard current.network != .fixedNode, target.network == .fixedNode, target.proxy != nil,
              NetworkMode.canTransition(from: current.network, to: target.network) else {
            throw StoreError.illegalTransition(from: current.network, to: target.network)
        }
        let url = bindingIntentURL(id)
        var intent = try BindingIntent(original: current.encoded(), target: target.encoded())
        try FileOps.writeAtomically(JSONEncoder().encode(intent), to: url, mode: 0o600)
        try checkpoint(.intentWritten)
        try secrets.save(secret, for: id)
        try checkpoint(.secretWritten)
        intent.ready = true
        try FileOps.writeAtomically(JSONEncoder().encode(intent), to: url, mode: 0o600)
        try checkpoint(.readyWritten)
        try finishBinding(intent, id: id, checkpoint: checkpoint)
    }

    private func finishBinding(_ intent: BindingIntent, id: AccountID,
                               checkpoint: (BindingCheckpoint) throws -> Void = { _ in }) throws {
        let url = bindingIntentURL(id)
        let configURL = paths.configFile(id)
        let original = try AccountConfig.decode(intent.original)
        let target = try AccountConfig.decode(intent.target)
        let current = try AccountConfig.decode(Data(contentsOf: configURL))
        guard original.id == id, target.id == id, original.network != .fixedNode, target.network == .fixedNode,
              target.proxy != nil, NetworkMode.canTransition(from: original.network, to: target.network),
              current == original || current == target else { throw StoreError.bindingPending(id) }
        if !intent.ready {
            guard current == original, !isFixedNodeLocked(id) else { throw StoreError.bindingPending(id) }
            secrets.delete(id)
        } else {
            // A ready intent is irreversible. Even a missing credential must not enable NAT.
            try writeFixedNodeLock(id)
            try checkpoint(.lockWritten)
            if current != target { try FileOps.writeAtomically(intent.target, to: configURL, mode: 0o600) }
            try checkpoint(.configWritten)
        }
        try FileManager.default.removeItem(at: url)
    }

    private func recoverBinding(_ id: AccountID) throws {
        try ensureLayout()
        guard !resetPending(id), upgradeState(id) == nil else { throw StoreError.bindingPending(id) }
        let intent = try JSONDecoder().decode(BindingIntent.self, from: Data(contentsOf: bindingIntentURL(id)))
        try finishBinding(intent, id: id)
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
        try baseLock.withLock {
            try ensureLayout()
            let proxy: AccountConfig.Proxy?
            switch (network, node, secret) {
            case (.fixedNode, let n?, let s?): proxy = Self.proxyBlock(id: id, node: n, secret: s)
            case (.fixedNode, _, _): throw StoreError.missingNode
            default: proxy = nil
            }
            let base = try requireCloneBase()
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
                    guestCapabilities: base.capabilities, baseVersion: base.version, baseDiskSHA256: base.diskSHA256)
                try save(config)
                return config
            } catch {
                try? FileManager.default.removeItem(at: dir)
                secrets.delete(id)
                throw error
            }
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

    enum ResetPhase: String {
        case prepared  // The original disks are still installed; restore the original config.
        case installing  // The config is durable; finish installing both staged disks.
    }

    enum ResetCheckpoint { case beforeConfig, afterConfig, afterDisk }

    func resetJournal(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent(".reset-new", isDirectory: true)
    }

    private func legacyReset(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent(".reset-old", isDirectory: true)
    }

    func resetPending(_ id: AccountID) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: resetJournal(id).path) || fm.fileExists(atPath: legacyReset(id).path)
    }

    /// Clone into the journal, persist the config, then atomically replace each disk. Each immutable
    /// staged file and original backup survives until the journal itself is retired.
    @discardableResult
    func reset(_ id: AccountID, checkpoint: (ResetCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        try baseLock.withLock {
            try ensureLayout()
            let base = try requireCloneBase()
            var config = try load(id)
            let journal = resetJournal(id)
            let fm = FileManager.default
            try fm.createDirectory(at: journal, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                try FileOps.writeAtomically(Data(contentsOf: paths.configFile(id)),
                                            to: journal.appendingPathComponent("config.json"), mode: 0o600)
                try fm.linkItem(at: paths.disk(id), to: journal.appendingPathComponent("old-disk.raw"))
                if fm.fileExists(atPath: paths.efi(id).path) {
                    try fm.linkItem(at: paths.efi(id), to: journal.appendingPathComponent("old-efi.nvram"))
                }
                try FileOps.clone(paths.baseDisk, to: journal.appendingPathComponent("disk.raw"))
                try FileOps.clone(paths.baseEFI, to: journal.appendingPathComponent("efi.nvram"))
                try markReset(.prepared, journal: journal)
                try checkpoint(.beforeConfig)
                config.guestCapabilities = base.capabilities
                config.baseVersion = base.version
                config.baseDiskSHA256 = base.diskSHA256
                config.sharedFolders = config.sharedFolders.map { $0.rooted(at: config.shareRoot) }
                try save(config, allowPendingReset: true)
                try checkpoint(.afterConfig)
                try markReset(.installing, journal: journal)
            } catch {
                // In `prepared` the disks have never moved. If restoring config fails, keep the journal
                // intact and make the account non-bootable until recovery can retry.
                do { try recoverInterruptedReset(id) } catch {
                    NSLog("cchouse: account \(id.rawValue) reset recovery deferred: \(error)")
                }
                throw error
            }
            try installResetDisks(id, journal: journal, afterDisk: { try checkpoint(.afterDisk) })
            return config
        }
    }

    private func markReset(_ phase: ResetPhase, journal: URL) throws {
        try FileOps.writeAtomically(Data(phase.rawValue.utf8), to: journal.appendingPathComponent("state"), mode: 0o600)
    }

    private func installResetDisks(_ id: AccountID, journal: URL, afterDisk: () throws -> Void = {}) throws {
        try replaceWithClone(journal.appendingPathComponent("disk.raw"), at: paths.disk(id), journal: journal)
        try afterDisk()
        try replaceWithClone(journal.appendingPathComponent("efi.nvram"), at: paths.efi(id), journal: journal)
        try retireJournal(journal)
    }

    private func recoverInterruptedReset(_ id: AccountID) throws {
        let fm = FileManager.default
        let journal = resetJournal(id)
        let legacy = legacyReset(id)
        let hasJournal = fm.fileExists(atPath: journal.path)
        let hasLegacy = fm.fileExists(atPath: legacy.path)
        guard !(hasJournal && hasLegacy), upgradeState(id) == nil else { throw StoreError.resetPending(id) }
        if hasLegacy {
            // Previous builds could leave the only original disk in this stash.
            let disk = legacy.appendingPathComponent("disk.raw")
            let efi = legacy.appendingPathComponent("efi.nvram")
            if fm.fileExists(atPath: disk.path) {
                try replaceWithClone(disk, at: paths.disk(id), journal: legacy)
            } else if !fm.fileExists(atPath: paths.disk(id).path) {
                throw StoreError.resetPending(id)
            }
            if fm.fileExists(atPath: efi.path) { try replaceWithClone(efi, at: paths.efi(id), journal: legacy) }
            try retireJournal(legacy)
        }
        guard hasJournal else { return }
        let state = journal.appendingPathComponent("state")
        if fm.fileExists(atPath: state.path) {
            switch ResetPhase(rawValue: try String(contentsOf: state, encoding: .utf8)) {
            case .prepared:
                try FileOps.writeAtomically(Data(contentsOf: journal.appendingPathComponent("config.json")),
                                            to: paths.configFile(id), mode: 0o600)
            case .installing:
                return try installResetDisks(id, journal: journal)
            case nil:
                throw StoreError.resetPending(id)
            }
        }
        try retireJournal(journal) // no phase means staging was interrupted before any live write
    }

    private func replaceWithClone(_ original: URL, at destination: URL, journal: URL) throws {
        let scratch = journal.appendingPathComponent("replacement.tmp")
        try? FileManager.default.removeItem(at: scratch)
        try FileOps.clone(original, to: scratch)
        guard chmod(scratch.path, 0o600) == 0, rename(scratch.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func retiredJournal(_ journal: URL) -> URL { journal.appendingPathExtension("retired") }

    /// Rename the whole journal first. A crash during recursive deletion cannot make live recovery
    /// mistake a partially deleted backup for an unfinished transaction.
    private func retireJournal(_ journal: URL) throws {
        let retired = retiredJournal(journal)
        try? FileManager.default.removeItem(at: retired)
        guard rename(journal.path, retired.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try? FileManager.default.removeItem(at: retired)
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
    struct UpgradeTarget: Equatable {
        let diskSHA256: String
        let efiSHA256: String
        let version: String

        init?(base: BaseUpgradePolicy.Base) {
            guard let disk = base.diskSHA256, let efi = base.efiSHA256, let version = base.version,
                  !version.isEmpty else { return nil }
            self.diskSHA256 = disk
            self.efiSHA256 = efi
            self.version = version
        }
    }

    func upgradeTarget(for id: AccountID, matching confirmed: UpgradeTarget? = nil) throws -> UpgradeTarget {
        try baseLock.withLock {
            let base = try requireCloneBase(matching: confirmed)
            let config = try load(id)
            return try checkedUpgradeTarget(base, account: config)
        }
    }

    private func checkedUpgradeTarget(_ base: BaseUpgradePolicy.Base, account: AccountConfig) throws -> UpgradeTarget {
        guard let current = UpgradeTarget(base: base), BaseUpgradePolicy.isAvailable(account: account, base: base) else {
            throw StoreError.noUpgradeTarget
        }
        return current
    }

    @discardableResult
    func beginUpgrade(_ id: AccountID, confirmedTarget: UpgradeTarget) throws -> AccountConfig {
        try baseLock.withLock {
            try ensureLayout()
            let base = try requireCloneBase(matching: confirmedTarget)
            var config = try load(id)
            _ = try checkedUpgradeTarget(base, account: config)
            let fm = FileManager.default
            let old = upgradeOld(id)
            guard !fm.fileExists(atPath: old.path) else { throw StoreError.upgradePending(id) }
            try fm.createDirectory(at: old, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            do {
                try FileOps.writeAtomically(try config.encoded(), to: old.appendingPathComponent("config.json"), mode: 0o600)
                if !fm.fileExists(atPath: paths.efi(id).path) {
                    try FileOps.writeAtomically(Data(), to: old.appendingPathComponent("no-efi"), mode: 0o600)
                }
                try FileOps.writeAtomically(Data(), to: old.appendingPathComponent("retains-backups"), mode: 0o600)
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
                config.baseDiskSHA256 = base.diskSHA256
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
    }

    /// The restored login was verified on the new disk: drop the old disk and the backup. The
    /// `committing` mark goes first, so a crash half-way finishes the delete instead of rolling back.
    func commitUpgrade(_ id: AccountID) throws {
        try setUpgradeState(id, .committing)
        try retireJournal(upgradeOld(id))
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
            try retireJournal(old)
            try? fm.removeItem(at: upgradeStaging(id))
            return try load(id)
        }
        let oldDisk = old.appendingPathComponent("disk.raw"), oldEFI = old.appendingPathComponent("efi.nvram")
        let beforeData = try? Data(contentsOf: old.appendingPathComponent("config.json"))
        if state == .swapping, beforeData == nil, !fm.fileExists(atPath: oldDisk.path), !fm.fileExists(atPath: oldEFI.path),
           fm.fileExists(atPath: paths.disk(id).path) {
            // Cut short before anything moved: the account is untouched.
            try retireJournal(old)
            try? fm.removeItem(at: upgradeStaging(id))
            return try load(id)
        }
        let hasOldDisk = fm.fileExists(atPath: oldDisk.path)
        if state == .swapped, !hasOldDisk {
            guard let beforeData, let snapshot = try? AccountConfig.decode(beforeData),
                  let current = try? load(id, allowPendingUpgrade: true),
                  legacyRollbackAlreadyRestored(id, original: snapshot, current: current) else {
                throw StoreError.uncertainLegacyRollback(id)
            }
            try retireJournal(old)
            try? fm.removeItem(at: upgradeStaging(id))
            return current
        }
        if !hasOldDisk && !fm.fileExists(atPath: paths.disk(id).path) {
            throw StoreError.rollbackFailed(id, cause: "升级中断", rollback: "找不到升级前的磁盘")
        }
        guard let beforeData else { throw StoreError.rollbackFailed(id, cause: "升级中断", rollback: "找不到升级前的配置") }
        let before = try AccountConfig.decode(beforeData)
        var config = try load(id, allowPendingUpgrade: true)
        // Restoring via clones leaves the original backups in place across failure or force quit.
        if hasOldDisk { try replaceWithClone(oldDisk, at: paths.disk(id), journal: old) }
        if fm.fileExists(atPath: oldEFI.path) {
            try replaceWithClone(oldEFI, at: paths.efi(id), journal: old)
        } else if fm.fileExists(atPath: old.appendingPathComponent("no-efi").path),
                  fm.fileExists(atPath: paths.efi(id).path) {
            try fm.removeItem(at: paths.efi(id))
        }
        config.guestCapabilities = before.guestCapabilities
        config.baseVersion = before.baseVersion
        config.baseDiskSHA256 = before.baseDiskSHA256
        config.sharedFolders = config.sharedFolders.map { $0.rooted(at: config.shareRoot) }
        try save(config)
        try retireJournal(old)
        try? fm.removeItem(at: upgradeStaging(id))
        return config
    }

    /// Legacy rollback moved both backups home, then atomically wrote the old source metadata.
    /// A matching config alone cannot prove restoration: it must postdate the swapped marker,
    /// describe a distinguishable source, and have both live media as real, non-empty files.
    private func legacyRollbackAlreadyRestored(_ id: AccountID, original: AccountConfig, current: AccountConfig) -> Bool {
        let old = upgradeOld(id)
        func exists(_ url: URL) -> Bool {
            var st = stat()
            return lstat(url.path, &st) == 0 || errno != ENOENT
        }
        func metadata(_ url: URL) -> stat? {
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0 else { return nil }
            return st
        }
        guard original.id == id, original.guestCapabilities == current.guestCapabilities,
              original.baseVersion == current.baseVersion, original.baseDiskSHA256 == current.baseDiskSHA256,
              original.baseDiskSHA256 != nil || original.baseVersion != nil,
              BaseUpgradePolicy.isAvailable(account: original, base: baseInfo),
              !exists(old.appendingPathComponent("retains-backups")), !exists(old.appendingPathComponent("disk.raw")),
              !exists(old.appendingPathComponent("efi.nvram")), !exists(old.appendingPathComponent("no-efi")),
              metadata(paths.disk(id)) != nil, metadata(paths.efi(id)) != nil,
              let saved = metadata(paths.configFile(id))?.st_mtimespec,
              let swapped = metadata(upgradeStateFile(id))?.st_mtimespec else { return false }
        return (saved.tv_sec, saved.tv_nsec) > (swapped.tv_sec, swapped.tv_nsec)
    }

    struct UpgradeRecovery {
        var rolledBack: [AccountID] = []
        var completed: [AccountID] = []
        var bindingRecovered: [AccountID] = []
        var bindingFailed: [(AccountID, Error)] = []
        var resetRecovered: [AccountID] = []
        var resetFailed: [(AccountID, Error)] = []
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
            if bindingPending(id) {
                do {
                    try recoverBinding(id)
                    out.bindingRecovered.append(id)
                } catch {
                    out.bindingFailed.append((id, error))
                    continue
                }
            }
            for journal in [resetJournal(id), legacyReset(id), upgradeOld(id)] {
                try? FileManager.default.removeItem(at: retiredJournal(journal))
            }
            if resetPending(id) {
                do {
                    try recoverInterruptedReset(id)
                    out.resetRecovered.append(id)
                } catch {
                    out.resetFailed.append((id, error))
                    continue
                }
            }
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
