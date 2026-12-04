import CCHCore
import Darwin
import Foundation
import Virtualization

/// Owns the on-disk layout (storage-layout.md). All methods are synchronous file operations.
final class AccountStore {
    private let accountLock = NSRecursiveLock()
    private var owners: [AccountID: AccountTxn.Permit] = [:]
    private var recovering: [AccountID: UUID] = [:]
    private var writesOpen = true
    let paths: CCHPaths
    // A verified base swap must not interleave with inspecting and cloning the installed image.
    let baseLock = NSLock()
    private var verifiedLocalBase: LocalBaseSnapshot? // protected by baseLock
    private let convenienceRunLink: () -> URL
    /// Node secrets: `$CCHOUSE_HOME/secrets/` (0600 files); memory under tests.
    let secrets: SecretStore
    /// Test observer for durable steps. Called after the corresponding file operation returns.
    var diskCheckpoint: (String) -> Void = { _ in }

    enum StoreError: Error, CustomStringConvertible {
        case baseMissing, exists(AccountID), notFound(AccountID)
        case illegalTransition(from: NetworkMode, to: NetworkMode), missingNode
        case lockViolation(AccountID, NetworkMode), baseTooOld, upgradePending(AccountID)
        case resetPending(AccountID), bindingPending(AccountID), bindingRequired
        case accountDirectoryAlias(String, AccountID)
        case accountDirectoryConflict(String, AccountID)
        case upgradeTargetChanged, noUpgradeTarget, uncertainLegacyRollback(AccountID), ambiguousUpgrade(AccountID)
        case deleteCleanup(AccountID, String)
        case mediaBackupPermissionDenied(AccountID, committed: Bool)
        case transactionPending(AccountID), staleConfig(AccountID), quitting
        case rollbackFailed(AccountID, cause: String, rollback: String, oldDisk: OldDisk)
        case idMismatch(dir: AccountID, config: AccountID)
        var description: String {
            switch self {
            case .idMismatch(let d, let c): return "accounts/\(d)/config.json 声明的账号是 \(c)：目录与配置不一致，已拒绝加载"
            case .lockViolation(let id, let m):
                return "账号 \(id) 已锁定为固定节点（零直连），但 config.json 被改成了 \(m.rawValue)：已拒绝加载/保存，请恢复为 fixed_node"
            case .resetPending(let id): return "账号 \(id) 有未完成的重置，暂不可用"
            case .bindingPending(let id): return "账号 \(id) 有未完成的节点绑定，暂不可用"
            case .bindingRequired: return "请通过绑定固定节点完成这次网络切换"
            case .accountDirectoryAlias(let name, let id):
                return "账号目录 \(name) 的大小写与 \(id) 不一致，请在访达中改为 \(id)。"
            case .accountDirectoryConflict(let name, let id):
                return "账号目录 \(name) 与 \(id) 的归属有冲突。请在访达中保留原件，确认后仅保留正确的 \(id) 目录。"
            case .upgradeTargetChanged: return "运行环境在备份期间已更换或与弹框时不同，请重新打开升级确认"
            case .uncertainLegacyRollback(let id):
                return "无法确认账号 \(id) 当前磁盘属于升级前的环境。请先复制整个账号目录保留原件，再从升级前的备份恢复或联系支持。"
            case .ambiguousUpgrade(let id):
                return "账号 \(id) 的升级记录缺失或无法读取。请复制整个账号目录保留原件，再从升级前的备份恢复或联系支持。"
            case .noUpgradeTarget: return "当前运行环境不能作为这个账号的升级目标"
            case .baseTooOld: return "当前运行环境版本过旧，请先选择「更新运行环境」"
            case .illegalTransition(let a, let b): return "不允许从 \(a.rawValue) 切换到 \(b.rawValue)（固定节点为单向锁定）"
            case .missingNode: return "固定节点模式必须提供节点"
            case .baseMissing: return "未找到运行环境，请先在 cchouse 中获取运行环境（首页或偏好设置 → 运行环境）"
            case .exists(let id): return "账号 \(id) 已存在"
            case .upgradePending(let id): return "账号 \(id) 有一次未完成的环境升级，暂不可用"
            case .transactionPending(let id): return "账号 \(id) 有未完成的事务，暂无法操作"
            case .staleConfig(let id): return "账号 \(id) 配置已更新，请按当前配置重试"
            case .quitting: return "cchouse 正在退出"
            case .rollbackFailed(let id, let cause, let rb, let oldDisk):
                return "账号 \(id) 升级失败（\(cause)），且回滚失败（\(rb)）。\(oldDisk.message)账号已停用，请在访达中查看原件。"
            case .deleteCleanup(let id, let reason):
                return "账号 \(id) 已移出列表，清理失败：\(reason)。重启 cchouse 将重试。"
            case .mediaBackupPermissionDenied(let id, let committed):
                let settlement = committed ? "新环境已提交" : "已恢复到事务前的环境"
                return "账号 \(id) 的当前环境已核实，\(settlement)。清理已确认的旧备份时权限不足。请在访达中查看备份目录，解除阻碍后重启 cchouse 重试。账号暂不可用。"
            case .notFound(let id): return "账号 \(id) 不存在"
            }
        }
    }

    enum OldDisk {
        case backup, inPlace, missing, uncertain

        var message: String {
            switch self {
            case .backup: return "升级前的磁盘保留在事务备份目录中。"
            case .inPlace: return "已确认升级前的磁盘仍在原处。"
            case .missing: return "当前无法回滚，事务目录可能只有部分文件。"
            case .uncertain: return "当前无法回滚，尚不能确认原盘位置。"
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
        var refusal = DataLayout.check(paths.root, allowPrevious: false)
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
        let aliases = caseAliases(in: names)
        for id in names.compactMap(AccountID.init) where aliases[id] == nil {
            do { configs.append(try load(id)) } catch {
                // config.json never holds secrets, so its load error is safe to log.
                NSLog("cchouse: account \(id.rawValue) not loaded: \(error)")
                failures.append((id, error))
            }
        }
        let namesOnDisk = Set(names)
        for (id, candidates) in aliases {
            for candidate in candidates {
                let name = candidate.directory.lastPathComponent
                let error: StoreError = namesOnDisk.contains(id.rawValue)
                    ? .accountDirectoryConflict(name, id) : .accountDirectoryAlias(name, id)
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
            accounts.configs[i] = try save(config)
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

    /// Publish only a complete local base. Hash outside both locks, then confirm the same files at
    /// the cutover. The caller still owns unsuccessful staging and may remove it after this returns.
    func commitBaseStaging(_ stagingDir: URL, expectedDiskID: String, isCancelled: () -> Bool) throws {
        try ensureLayout()
        if isCancelled() { throw CancellationError() }
        guard paths.isBaseStagingDirectory(stagingDir) else { throw ProvisioningError.invalidStaging }
        try requirePrivateDirectory(stagingDir)
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path))
        guard files == Set([BaseInstaller.diskName, BaseInstaller.efiName, BaseInstaller.manifestName]),
              let candidate = try LocalBaseSnapshot.read(stagingDir), candidate.diskID == expectedDiskID else {
            throw ProvisioningError.invalidStaging
        }
        try candidate.verify(in: stagingDir, isCancelled: isCancelled)

        let swapped = try accountLock.withLock { try baseLock.withLock {
            try requireWritesOpen()
            try ensureLayout()
            if isCancelled() { throw CancellationError() }
            try requirePrivateDirectory(stagingDir)
            guard paths.isBaseStagingDirectory(stagingDir),
                  Set(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) == files,
                  try LocalBaseSnapshot.read(stagingDir) == candidate else {
                throw ProvisioningError.invalidStaging
            }
            var status = stat()
            let exists = lstat(paths.baseDir.path, &status) == 0
            if exists {
                try requirePrivateDirectory(paths.baseDir, allowGroupAndOther: true)
                guard renamex_np(stagingDir.path, paths.baseDir.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else {
                guard errno == ENOENT, rename(stagingDir.path, paths.baseDir.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            verifiedLocalBase = candidate
            return exists
        } }
        if swapped {
            do { try FileManager.default.removeItem(at: stagingDir) }
            catch { NSLog("cchouse: old base cleanup deferred") } // launch staging cleanup retries removal
        }
    }

    private struct LocalBaseSnapshot: Equatable {
        let diskID: String
        let checksums: BaseManifest.Release
        let manifest: ProvisioningMedia.Fingerprint
        let disk: ProvisioningMedia.Fingerprint
        let efi: ProvisioningMedia.Fingerprint

        static func read(_ directory: URL) throws -> Self? {
            let manifestURL = directory.appendingPathComponent(BaseInstaller.manifestName)
            var status = stat()
            if lstat(manifestURL.path, &status) != 0, errno == ENOENT { return nil }
            let before = try ProvisioningMedia.fingerprint(manifestURL)
            guard before.size <= 1 << 20 else { throw ProvisioningError.invalidComponents }
            let fd = open(manifestURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw ProvisioningError.invalidComponents }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            guard try ProvisioningMedia.fingerprint(fd) == before,
                  let data = try handle.read(upToCount: (1 << 20) + 1), UInt64(data.count) == before.size,
                  try ProvisioningMedia.fingerprint(manifestURL) == before else {
                throw ProvisioningError.invalidComponents
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let diskID = obj["disk_id"] else { return nil } // legacy archive base
            guard let id = diskID as? String, id == BaseManifest.normalizeSHA256(id),
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let version = obj["version"] as? String, !version.isEmpty,
                  let builtAt = obj["built_at"] as? String, !builtAt.isEmpty else {
                throw ProvisioningError.invalidComponents
            }
            let release = try BaseManifest.release(data)
            let disk = try ProvisioningMedia.fingerprint(directory.appendingPathComponent(BaseInstaller.diskName))
            let efi = try ProvisioningMedia.fingerprint(directory.appendingPathComponent(BaseInstaller.efiName))
            guard before.links == 1, disk.links == 1, efi.links == 1,
                  disk.size == release.diskSize, efi.size > 0 else { throw ProvisioningError.invalidComponents }
            return .init(diskID: id, checksums: release, manifest: before, disk: disk, efi: efi)
        }

        func verify(in directory: URL, isCancelled: () -> Bool = { false }) throws {
            let diskURL = directory.appendingPathComponent(BaseInstaller.diskName)
            let efiURL = directory.appendingPathComponent(BaseInstaller.efiName)
            guard try ProvisioningMedia.sha256(diskURL, isCancelled: isCancelled) == checksums.diskSHA256,
                  try ProvisioningMedia.sha256(efiURL, isCancelled: isCancelled) == checksums.efiSHA256 else {
                throw ProvisioningError.invalidComponents
            }
        }
    }

    /// After relaunch, establish the local base fingerprint once, outside the clone's locks.
    private func verifyLocalBaseForClone() throws {
        let candidate = try baseLock.withLock {
            let current = try LocalBaseSnapshot.read(paths.baseDir)
            return current == verifiedLocalBase ? nil : current
        }
        guard let candidate else { return }
        try candidate.verify(in: paths.baseDir)
        try baseLock.withLock {
            guard try LocalBaseSnapshot.read(paths.baseDir) == candidate else { throw ProvisioningError.invalidComponents }
            verifiedLocalBase = candidate
        }
    }

    /// Recheck immediately before the existing clone transaction, while baseLock prevents a swap.
    private func requireVerifiedLocalBase() throws {
        if let current = try LocalBaseSnapshot.read(paths.baseDir), current != verifiedLocalBase {
            throw ProvisioningError.invalidComponents
        }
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
        if transactionPending(id), !(allowPendingUpgrade && transactionKind(id) == .upgrade),
           !(allowPendingReset && transactionKind(id) == .reset) { throw StoreError.transactionPending(id) }
        return try readConfig(id, healLock: true)
    }

    private func readConfig(_ id: AccountID, healLock: Bool = false, checkLock: Bool = true) throws -> AccountConfig {
        try requirePrivateDirectory(paths.accountDir(id), allowGroupAndOther: true)
        guard regularFile(paths.configFile(id)) else { throw StoreError.transactionPending(id) }
        let config = try AccountConfig.decode(Data(contentsOf: paths.configFile(id)))
        // The directory (disk, EFI, lock file) and the config must name the same account: no borrowing
        // another account's locked disk through a copied / renamed config.json.
        guard config.id == id else { throw StoreError.idMismatch(dir: id, config: config.id) }
        if checkLock, isFixedNodeLocked(id) {
            guard config.network == .fixedNode else { throw StoreError.lockViolation(id, config.network) }
        } else if healLock, config.network == .fixedNode, DataLayout.check(paths.root) == nil {
            // Pre-lock configs, or a crash between config and lock write. Still loadable if this fails.
            accountLock.withLock {
                guard writesOpen else { return }
                do { try writeFixedNodeLock(id) } catch { NSLog("cchouse: account \(id.rawValue) fixed_node lock not written: \(error)") }
            }
        }
        return config
    }

    private func writeFixedNodeLock(_ id: AccountID) throws {
        try requireWritesOpen()
        try FileOps.writeAtomically(Data("fixed_node\n".utf8), to: paths.fixedNodeLock(id), mode: 0o600)
    }

    /// Every write re-checks the one-way network lock (lock file first, then what is on disk): once an
    /// account is `fixed_node` it can never go back to `host_direct` / `offline`, whoever calls `save`.
    @discardableResult
    func save(_ config: AccountConfig, owner: AccountTxn.Permit? = nil) throws -> AccountConfig {
        try accountLock.withLock {
            try requireOwner(config.id, owner)
            return try saveConfig(config)
        }
    }

    private func saveConfig(_ config: AccountConfig) throws -> AccountConfig {
        try ensureLayout()
        let id = config.id
        if transactionPending(id) || legacyPending(id) { throw StoreError.transactionPending(id) }
        if config.network == .fixedNode && config.proxy == nil { throw StoreError.missingNode }
        if config.network != .fixedNode && isFixedNodeLocked(config.id) {
            throw StoreError.lockViolation(config.id, config.network)
        }
        var next = config
        if try !isDefinitelyAbsent(paths.configFile(id)) {
            let current = try readConfig(id, healLock: true)
            guard NetworkMode.canTransition(from: current.network, to: config.network) else {
                throw StoreError.illegalTransition(from: current.network, to: config.network)
            }
            if current.network != .fixedNode, config.network == .fixedNode { throw StoreError.bindingRequired }
            guard current.generation == config.generation else { throw StoreError.staleConfig(id) }
            if try current.encoded() == config.encoded() { return current }
            next = try nextGeneration(config)
        }
        // Lock first: if it cannot be written, the fixed_node config is not written either.
        // (Checked after `load` above, which heals the lock of an on-disk fixed_node config.)
        let newLock = config.network == .fixedNode && !isFixedNodeLocked(config.id)
        if config.network == .fixedNode {
            try writeFixedNodeLock(config.id)
            diskCheckpoint("config.fixedNodeLock")
        }
        do {
            try requireWritesOpen()
            let bytes = try next.encoded()
            let committed = try AccountConfig.decode(bytes)
            try FileOps.writeAtomically(bytes, to: paths.configFile(config.id), mode: 0o600)
            return committed
        } catch {
            // The upgrade did not happen: a lock this call just created must not pin the old mode.
            if newLock { try? FileManager.default.removeItem(at: paths.fixedNodeLock(config.id)) }
            throw error
        }
    }

    func reserve(_ kind: AccountTxn.Kind, for id: AccountID) -> AccountTxn.Permit? {
        accountLock.withLock {
            guard writesOpen, state(of: id) == .idle else { return nil }
            let permit = AccountTxn.Permit(account: id, kind: kind)
            owners[id] = permit
            return permit
        }
    }

    func closeAccountWrites() {
        accountLock.withLock {
            writesOpen = false
            owners.removeAll()
        }
    }

    private func requireWritesOpen() throws {
        if !writesOpen { throw StoreError.quitting }
    }

    func state(of id: AccountID, owner: AccountTxn.Permit? = nil) -> AccountTxn.State {
        accountLock.withLock {
            if let replay = recovering[id] { return .recovering(replay) }
            let permit = owners[id]
            if let permit, permit != owner { return .operating(permit) }
            if transactionPending(id) {
                let record = try? journal(id)
                if let permit, permit.kind == .upgrade, record?.id == permit.id,
                   record?.kind == .upgrade, !legacyPending(id) { return .operating(permit) }
                return .blocked(record?.kind)
            }
            if legacyBindingPending(id) { return .blocked(.bind) }
            if resetPending(id) { return .blocked(.reset) }
            if legacyUpgradeState(id) != nil { return .blocked(.upgrade) }
            if let permit { return .operating(permit) }
            guard let aliases = try? accountAliases(), aliases[id] == nil else { return .blocked(nil) }
            if (try? isDefinitelyAbsent(paths.accountDir(id))) == true { return .absent }
            return (try? readConfig(id)) == nil ? .blocked(nil) : .idle
        }
    }

    func release(_ permit: AccountTxn.Permit) {
        accountLock.withLock {
            if owners[permit.account] == permit { owners[permit.account] = nil }
        }
    }

    private func requireOwner(_ id: AccountID, _ owner: AccountTxn.Permit?, kind: AccountTxn.Kind? = nil) throws {
        try requireWritesOpen()
        guard owners[id] == owner,
              owner == nil || kind == nil || owner?.kind == kind else { throw StoreError.transactionPending(id) }
    }

    private var transactionsDir: URL { paths.accountsDir.appendingPathComponent(".txn", isDirectory: true) }

    private func transactionDirectory(_ id: AccountID) -> URL {
        transactionsDir.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    private func deletionDirectory(_ operation: UUID) -> URL {
        transactionsDir.appendingPathComponent(".deleting-\(operation.uuidString)", isDirectory: true)
    }

    private func journalDirectory(_ record: AccountTxn.Journal) -> URL {
        record.kind == .delete ? deletionDirectory(record.id) : transactionDirectory(record.account)
    }

    func transactionPending(_ id: AccountID) -> Bool {
        do {
            if try isDefinitelyAbsent(transactionsDir) { return false }
            try requirePrivateDirectory(transactionsDir)
            return try !isDefinitelyAbsent(transactionDirectory(id))
        } catch { return true }
    }

    private func requirePrivateDirectory(_ url: URL, allowGroupAndOther: Bool = false) throws {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_uid == getuid(),
              allowGroupAndOther || metadata.st_mode & 0o077 == 0 else {
            throw RuntimeError("账号事务目录类型或权限异常")
        }
    }

    private func regularFile(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
    }

    private func journal(_ id: AccountID) throws -> AccountTxn.Journal {
        let record = try readJournal(in: transactionDirectory(id))
        guard record.account == id, record.kind != .delete else { throw StoreError.transactionPending(id) }
        return record
    }

    private func readJournal(in directory: URL) throws -> AccountTxn.Journal {
        try requirePrivateDirectory(transactionsDir)
        try requirePrivateDirectory(directory)
        let file = directory.appendingPathComponent("op.json")
        guard regularFile(file) else { throw RuntimeError("无法读取账号事务日志") }
        let record = try JSONDecoder().decode(AccountTxn.Journal.self, from: Data(contentsOf: file))
        guard record.version == 1 else { throw StoreError.transactionPending(record.account) }
        return record
    }

    private func transactionKind(_ id: AccountID) -> AccountTxn.Kind? {
        guard transactionPending(id) else { return nil }
        return try? journal(id).kind
    }

    private func beginJournal(_ kind: AccountTxn.Kind, id: AccountID, owner: AccountTxn.Permit?,
                              before: AccountConfig?, target: AccountConfig?, hadEFI: Bool? = nil,
                              credential: UUID? = nil) throws -> AccountTxn.Journal {
        try ensureLayout()
        try requireOwner(id, owner, kind: kind)
        guard !transactionPending(id), !legacyPending(id) else { throw StoreError.transactionPending(id) }
        let nonce = owner?.id ?? UUID()
        let credential = kind == .bind || target?.network == .fixedNode && kind == .create ? nonce : credential
        let record = AccountTxn.Journal(account: id, id: nonce, kind: kind, before: try before?.encoded(),
                                        target: try target?.encoded(), artifacts: .init(hadEFI: hadEFI, credential: credential))
        let fm = FileManager.default
        try requirePrivateDirectory(paths.accountsDir, allowGroupAndOther: true)
        if try isDefinitelyAbsent(transactionsDir) {
            try fm.createDirectory(at: transactionsDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try requirePrivateDirectory(transactionsDir)
        let scratch = transactionsDir.appendingPathComponent(".preparing-\(nonce.uuidString)")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try writeJournal(record, in: scratch)
            try renameExclusively(scratch, to: journalDirectory(record))
        } catch {
            try? fm.removeItem(at: scratch)
            throw error
        }
        return record
    }

    private func writeJournal(_ record: AccountTxn.Journal, in directory: URL) throws {
        try requireWritesOpen()
        try FileOps.writeAtomically(JSONEncoder().encode(record), to: directory.appendingPathComponent("op.json"), mode: 0o600)
    }

    private func mark(_ phase: AccountTxn.Phase, in record: inout AccountTxn.Journal) throws {
        record.phase = phase
        try writeJournal(record, in: journalDirectory(record))
    }

    private func retireTxn(_ record: AccountTxn.Journal) throws {
        try requireWritesOpen()
        let retired = transactionsDir.appendingPathComponent(".retired-\(record.id.uuidString)")
        try renameExclusively(journalDirectory(record), to: retired)
        diskCheckpoint("journal.retired")
        do {
            try FileManager.default.removeItem(at: retired)
            diskCheckpoint("journal.cleaned")
        } catch {
            NSLog("cchouse: account \(record.account.rawValue) transaction cleanup deferred")
        }
        _ = rmdir(transactionsDir.path)
    }

    private func nextGeneration(_ config: AccountConfig) throws -> AccountConfig {
        let (generation, overflow) = config.generation.addingReportingOverflow(1)
        guard !overflow else { throw StoreError.staleConfig(config.id) }
        var next = config
        next.generation = generation
        return next
    }

    private func snapshot(_ data: Data?, id: AccountID) throws -> AccountConfig {
        guard let data else { throw StoreError.transactionPending(id) }
        let config = try AccountConfig.decode(data)
        guard config.id == id else { throw StoreError.idMismatch(dir: id, config: config.id) }
        return config
    }

    private func writeSnapshot(_ config: AccountConfig) throws {
        try requireWritesOpen()
        guard !isFixedNodeLocked(config.id) || config.network == .fixedNode else {
            throw StoreError.lockViolation(config.id, config.network)
        }
        try FileOps.writeAtomically(config.encoded(), to: paths.configFile(config.id), mode: 0o600)
    }

    private func legacyPending(_ id: AccountID) -> Bool {
        [bindingIntentURL(id), legacyResetJournal(id), legacyReset(id), legacyUpgradeOld(id)].contains {
            (try? isDefinitelyAbsent($0)) != true
        }
    }

    private struct BindingIntent: Codable {
        let original: Data
        let target: Data
        let replacementID: UUID?
        var ready = false
    }

    enum BindingCheckpoint: CaseIterable {
        case intentWritten, secretWritten, readyWritten, lockWritten, configWritten
    }

    private func bindingIntentURL(_ id: AccountID) -> URL {
        bindingIntentURL(in: paths.accountDir(id))
    }

    private func bindingIntentURL(in directory: URL) -> URL {
        directory.appendingPathComponent(".fixed-node-binding.json")
    }

    /// Only ENOENT proves absence. Permissions and other lookup failures keep the account blocked.
    private func isDefinitelyAbsent(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return false }
        let code = errno
        guard code == ENOENT else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        return true
    }

    func bindingPending(_ id: AccountID) -> Bool {
        transactionKind(id) == .bind || legacyBindingPending(id)
    }

    private func legacyBindingPending(_ id: AccountID) -> Bool {
        (try? isDefinitelyAbsent(bindingIntentURL(id))) != true
    }

    /// The intent contains only the two non-secret config records. The credential stays in SecretStore.
    /// No lock is written before the intent confirms its credential was stored.
    @discardableResult
    func bindFixedNode(_ target: AccountConfig, secret: ProxySecret, owner: AccountTxn.Permit? = nil,
                       checkpoint: (BindingCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        try accountLock.withLock {
            let id = target.id
            let current = try load(id)
            guard target.generation == current.generation else { throw StoreError.staleConfig(id) }
            guard target.network == .fixedNode, target.proxy != nil else {
                throw StoreError.illegalTransition(from: current.network, to: target.network)
            }
            let next = try nextGeneration(target)
            var record = try beginJournal(.bind, id: id, owner: owner, before: current, target: next)
            diskCheckpoint("node.intent")
            try checkpoint(.intentWritten)
            try secrets.stageReplacement(secret, for: id, transaction: record.id)
            diskCheckpoint("node.secret")
            try checkpoint(.secretWritten)
            try mark(.prepared, in: &record)
            diskCheckpoint("node.prepared")
            try mark(.commit, in: &record)
            diskCheckpoint("node.ready")
            try checkpoint(.readyWritten)
            return try settleBinding(record, checkpoint: checkpoint)
        }
    }

    private func settleBinding(_ record: AccountTxn.Journal,
                               checkpoint: (BindingCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        let id = record.account
        let before = try snapshot(record.before, id: id)
        let next = try snapshot(record.target, id: id)
        let current = try readConfig(id, checkLock: false)
        guard next.network == .fixedNode, next.proxy != nil, next.generation == (try nextGeneration(before)).generation,
              record.artifacts.credential == record.id else { throw StoreError.transactionPending(id) }
        if record.phase != .commit {
            guard current == before, before.network == .fixedNode || !isFixedNodeLocked(id) else { throw StoreError.bindingPending(id) }
            try secrets.discardReplacement(id)
            diskCheckpoint("node.rollbackSecret")
            try retireTxn(record)
            return before
        }
        guard current == before || current == next else { throw StoreError.bindingPending(id) }
        try secrets.promoteReplacement(id, transaction: record.id)
        diskCheckpoint("node.promoted")
        try writeFixedNodeLock(id)
        diskCheckpoint("node.lock")
        try checkpoint(.lockWritten)
        if current != next { try writeSnapshot(next) }
        diskCheckpoint("node.config")
        try checkpoint(.configWritten)
        try retireTxn(record)
        diskCheckpoint("node.cleanup")
        return next
    }

    private func finishBinding(_ intent: BindingIntent, id: AccountID,
                               checkpoint: (BindingCheckpoint) throws -> Void = { _ in }) throws {
        let url = bindingIntentURL(id)
        let configURL = paths.configFile(id)
        let original = try AccountConfig.decode(intent.original)
        let target = try AccountConfig.decode(intent.target)
        let current = try AccountConfig.decode(Data(contentsOf: configURL))
        guard original.id == id, target.id == id, target.network == .fixedNode,
              target.proxy != nil, NetworkMode.canTransition(from: original.network, to: target.network),
              current == original || current == target else { throw StoreError.bindingPending(id) }
        if !intent.ready {
            guard current == original else { throw StoreError.bindingPending(id) }
            if original.network == .fixedNode {
                try secrets.discardReplacement(id)
            } else {
                guard !isFixedNodeLocked(id) else { throw StoreError.bindingPending(id) }
                try secrets.delete(id)
            }
            diskCheckpoint("node.rollbackSecret")
        } else {
            // Ready is irreversible. For an existing fixed account replace credentials only now.
            if original.network == .fixedNode {
                // A fixed-to-fixed intent from a development build with no identity cannot prove
                // which active credential survived. Keep both records for manual recovery.
                guard let transaction = intent.replacementID else { throw StoreError.bindingPending(id) }
                try secrets.promoteReplacement(id, transaction: transaction)
                diskCheckpoint("node.promoted")
            }
            guard try secrets.load(id) != nil else { throw StoreError.missingNode }
            try writeFixedNodeLock(id)
            diskCheckpoint("node.lock")
            try checkpoint(.lockWritten)
            if current != target { try FileOps.writeAtomically(intent.target, to: configURL, mode: 0o600) }
            diskCheckpoint("node.config")
            try checkpoint(.configWritten)
        }
        try FileManager.default.removeItem(at: url)
        diskCheckpoint("node.cleanup")
    }

    private func recoverBinding(_ id: AccountID) throws {
        try ensureLayout()
        guard !resetPending(id), upgradeState(id) == nil else { throw StoreError.bindingPending(id) }
        let intent = try JSONDecoder().decode(BindingIntent.self, from: Data(contentsOf: bindingIntentURL(id)))
        try finishBinding(intent, id: id)
    }

    /// Only call after a stopped NAT guest's binding commits, or during startup recovery.
    func cleanupStaleNATMarker(_ id: AccountID) {
        guard DataLayout.check(paths.root) == nil else {
            NSLog("cchouse: account \(id.rawValue) nat-marker cleanup refused by data layout")
            return
        }
        let directory = open(paths.accountDir(id).path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let code: Int32
        if directory >= 0 {
            defer { close(directory) }
            // The marker is empty by design. Leave unexpected contents and symlinks alone.
            if unlinkat(directory, VMFactory.natMarkerDirectoryName, AT_REMOVEDIR) == 0 {
                diskCheckpoint("natMarker.removed")
                return
            }
            code = errno
        } else {
            code = errno
        }
        if code != ENOENT { NSLog("cchouse: account \(id.rawValue) nat-marker cleanup failed (errno \(code))") }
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

    var takenAccountIDs: Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)) ?? []
        let pending = (try? FileManager.default.contentsOfDirectory(atPath: transactionsDir.path)) ?? []
        return Set((names + pending).compactMap { AccountID($0)?.rawValue }).union(caseAliases(in: names).keys.map(\.rawValue))
    }

    private struct AccountAlias {
        let directory: URL
        let verifiedOwner: Bool
    }

    /// Enumerate spellings even when APFS does not resolve them through the canonical path.
    /// Unknown ownership reserves the ID. Only a definite non-owner can be excluded from recovery.
    private func caseAliases(in names: [String]) -> [AccountID: [AccountAlias]] {
        var aliases: [AccountID: [AccountAlias]] = [:]
        for name in names {
            guard let id = AccountID(name.lowercased()), id.rawValue != name else { continue }
            let directory = paths.accountsDir.appendingPathComponent(name)
            var info = stat()
            var owner: AccountID?
            if lstat(directory.path, &info) == 0 {
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    let config = directory.appendingPathComponent("config.json")
                    if lstat(config.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                        owner = (try? AccountConfig.decode(Data(contentsOf: config)))?.id
                    }
                case S_IFLNK: break // Keep uncertain ownership without following the link.
                default: continue
                }
            } else if errno == ENOENT { continue }
            if let owner, owner != id { continue }
            aliases[id, default: []].append(AccountAlias(directory: directory, verifiedOwner: owner == id))
        }
        return aliases
    }

    /// clonefile the golden disk + EFI store, mint MAC + machine identifier, persist config and secret.
    /// `node`/`secret` are required for `fixed_node` and must be nil otherwise (offline / host_direct
    /// accounts hold no secret at all).
    func create(id: AccountID, displayName: String, tier: SizeTier, network: NetworkMode = .fixedNode,
                node: NodeSpec?, secret: ProxySecret?, probe: AccountConfig.Probe?) throws -> AccountConfig {
        try ensureLayout()
        try verifyLocalBaseForClone()
        return try accountLock.withLock { try baseLock.withLock {
            try ensureLayout()
            let proxy: AccountConfig.Proxy?
            switch (network, node, secret) {
            case (.fixedNode, let n?, let s?): proxy = Self.proxyBlock(id: id, node: n, secret: s)
            case (.fixedNode, _, _): throw StoreError.missingNode
            default: proxy = nil
            }
            let base = try requireCloneBase()
            try requireVerifiedLocalBase()
            let fm = FileManager.default
            let destination = paths.accountDir(id)
            guard !takenAccountIDs.contains(id.rawValue) else { throw StoreError.exists(id) }
            if try secrets.load(id) != nil {
                guard let identity = try secrets.credentialID(id, assigningIfMissing: false),
                      try deletionRecords().contains(where: { $0.account == id && $0.artifacts.credential == identity && isCommittedDeletion($0) }) else {
                    throw StoreError.transactionPending(id)
                }
                if network != .fixedNode { try secrets.delete(id) }
            }
            let config = AccountConfig(
                id: id, displayName: displayName,
                macAddress: VZMACAddress.randomLocallyAdministered().string,
                cpus: tier.cpus, memoryMiB: tier.memoryMiB,
                network: network, proxy: proxy,
                lastProbe: network == .fixedNode ? probe : nil, sharedFolders: [], clipboardSync: true, createdAt: Date(),
                machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString(),
                guestCapabilities: base.capabilities, baseVersion: base.version, baseDiskSHA256: base.diskSHA256)
            var record = try beginJournal(.create, id: id, owner: nil, before: nil, target: config)
            diskCheckpoint("create.intent")
            let dir = transactionDirectory(id).appendingPathComponent("new-account", isDirectory: true)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                diskCheckpoint("create.directory")
                try fm.createDirectory(at: dir.appendingPathComponent("logs"), withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
                diskCheckpoint("create.logs")
                try cloneDisks(in: dir, operation: "create")
                if network == .fixedNode, let secret {
                    try secrets.stageReplacement(secret, for: id, transaction: record.id)
                    diskCheckpoint("create.credentialStaged")
                    try secrets.promoteReplacement(id, transaction: record.id)
                    diskCheckpoint("create.secret")
                    try FileOps.writeAtomically(Data("fixed_node\n".utf8), to: dir.appendingPathComponent(".fixed-node-locked"), mode: 0o600)
                    diskCheckpoint("create.lock")
                }
                try FileOps.writeAtomically(config.encoded(), to: dir.appendingPathComponent("config.json"), mode: 0o600)
                diskCheckpoint("create.config")
                try mark(.prepared, in: &record)
                diskCheckpoint("create.prepared")
                try renameExclusively(dir, to: destination)
                diskCheckpoint("create.publish")
            } catch {
                // The publish rename is the sole commit point. If ownership is ambiguous retain the journal.
                _ = try? settleCreate(record)
                throw error
            }
            do { try retireTxn(record) } catch { NSLog("cchouse: account \(id.rawValue) creation cleanup deferred") }
            return try snapshot(record.target, id: id)
        } }
    }

    private func settleCreate(_ record: AccountTxn.Journal) throws -> AccountConfig? {
        let id = record.account
        let target = try snapshot(record.target, id: id)
        let stage = transactionDirectory(id).appendingPathComponent("new-account")
        let aliases = try accountAliases()
        guard aliases[id] == nil else { throw StoreError.transactionPending(id) }
        let result: AccountConfig?
        if try isDefinitelyAbsent(paths.accountDir(id)) {
            if let identity = record.artifacts.credential {
                if try secrets.credentialID(id, assigningIfMissing: false) == identity { try secrets.delete(id) }
                try secrets.discardReplacement(id)
            }
            diskCheckpoint("create.rollbackSecret")
            result = nil
        } else {
            let current = try readConfig(id)
            guard record.phase == .prepared, try isDefinitelyAbsent(stage), current == target,
                  regularFile(paths.disk(id)), regularFile(paths.efi(id)) else {
                throw StoreError.transactionPending(id)
            }
            if current.network == .fixedNode {
                guard let identity = record.artifacts.credential, isFixedNodeLocked(id),
                      try secrets.credentialID(id, assigningIfMissing: false) == identity else { throw StoreError.missingNode }
            }
            result = current
        }
        try retireTxn(record)
        return result
    }

    private func renameExclusively(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    /// Non-secret `proxy` block for config.json (the link itself lives only in secrets/<id>.json).
    static func proxyBlock(id: AccountID, node: NodeSpec, secret: ProxySecret) -> AccountConfig.Proxy {
        .init(mode: secret.isTwoHop ? "two_hop" : "single", proto: node.proto.rawValue,
              endpointLabel: node.preview, keychainRef: AccountConfig.keychainRef(for: id))
    }

    private func cloneDisks(in dir: URL, operation: String) throws {
        let disk = dir.appendingPathComponent("disk.raw"), efi = dir.appendingPathComponent("efi.nvram")
        try FileOps.clone(paths.baseDisk, to: disk)
        diskCheckpoint(operation + ".cloneDisk")
        chmod(disk.path, 0o600)
        diskCheckpoint(operation + ".diskMode")
        try FileOps.clone(paths.baseEFI, to: efi)
        try requireVerifiedLocalBase()
        diskCheckpoint(operation + ".cloneEFI")
        chmod(efi.path, 0o600)
        diskCheckpoint(operation + ".efiMode")
    }

    enum ResetPhase: String {
        case prepared  // The original disks are still installed; restore the original config.
        case installing  // The config is durable; finish installing both staged disks.
    }

    enum ResetCheckpoint { case beforeConfig, afterConfig, afterDisk }

    func resetJournal(_ id: AccountID) -> URL {
        if transactionKind(id) == .reset, let record = try? journal(id) { return recoveryDirectory(record) }
        return legacyResetJournal(id)
    }

    private func legacyResetJournal(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent(".reset-new", isDirectory: true)
    }

    private func legacyReset(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent(".reset-old", isDirectory: true)
    }

    func resetPending(_ id: AccountID) -> Bool {
        if transactionKind(id) == .reset { return true }
        let fm = FileManager.default
        return fm.fileExists(atPath: resetJournal(id).path) || fm.fileExists(atPath: legacyReset(id).path)
    }

    /// Clone into the journal, persist the config, then atomically replace each disk. Each immutable
    /// staged file and original backup survives until the journal itself is retired.
    @discardableResult
    func reset(_ id: AccountID, owner: AccountTxn.Permit? = nil,
               checkpoint: (ResetCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        try ensureLayout()
        try verifyLocalBaseForClone()
        return try accountLock.withLock { try baseLock.withLock {
            try ensureLayout()
            let base = try requireCloneBase()
            try requireVerifiedLocalBase()
            let original = try load(id)
            let target = try updatedMediaConfig(original, base: base)
            let hadEFI = try !isDefinitelyAbsent(paths.efi(id))
            var record = try beginJournal(.reset, id: id, owner: owner, before: original, target: target, hadEFI: hadEFI)
            let journal = transactionDirectory(id)
            diskCheckpoint("reset.directory")
            try backupMedia(record, disk: "old-disk.raw", efi: "old-efi.nvram", hadEFI: hadEFI)
            try FileOps.clone(paths.baseDisk, to: journal.appendingPathComponent("disk.raw"))
            diskCheckpoint("reset.cloneDisk")
            try FileOps.clone(paths.baseEFI, to: journal.appendingPathComponent("efi.nvram"))
            try requireVerifiedLocalBase()
            diskCheckpoint("reset.cloneEFI")
            try mark(.prepared, in: &record)
            diskCheckpoint("reset.prepared")
            try checkpoint(.beforeConfig)
            guard try readConfig(id) == original else { throw StoreError.staleConfig(id) }
            try mark(.commit, in: &record)
            diskCheckpoint("reset.installing")
            return try settleReset(record, checkpoint: checkpoint)
        } }
    }

    private func updatedMediaConfig(_ config: AccountConfig, base: BaseUpgradePolicy.Base) throws -> AccountConfig {
        var target = try nextGeneration(config)
        target.guestCapabilities = base.capabilities
        target.baseVersion = base.version
        target.baseDiskSHA256 = base.diskSHA256
        target.sharedFolders = target.sharedFolders.map { $0.rooted(at: target.shareRoot) }
        return target
    }

    private func recoveryRoot(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent("recovery", isDirectory: true)
    }

    private func recoveryDirectory(_ record: AccountTxn.Journal) -> URL {
        recoveryRoot(record.account).appendingPathComponent(record.id.uuidString, isDirectory: true)
    }

    private func recoveryOwner(in directory: URL) throws -> AccountTxn.RecoveryOwner {
        try requirePrivateDirectory(directory)
        let url = directory.appendingPathComponent("owner.json")
        guard privateRegularFile(url) else { throw RuntimeError("无法确认恢复工件归属") }
        return try JSONDecoder().decode(AccountTxn.RecoveryOwner.self, from: Data(contentsOf: url))
    }

    private func privateRegularFile(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
            && metadata.st_uid == getuid() && metadata.st_mode & 0o777 == 0o600
    }

    private func verifiedRecovery(_ record: AccountTxn.Journal, at location: URL? = nil) throws -> URL {
        let id = record.account
        try requirePrivateDirectory(paths.accountDir(id), allowGroupAndOther: true)
        try requirePrivateDirectory(recoveryRoot(id))
        let directory = location ?? recoveryDirectory(record)
        guard try recoveryOwner(in: directory) == .init(account: id, operation: record.id) else {
            throw StoreError.transactionPending(id)
        }
        return directory
    }

    private func backupMedia(_ record: AccountTxn.Journal, disk: String, efi: String, hadEFI: Bool) throws {
        try requireWritesOpen()
        let id = record.account
        guard regularFile(paths.disk(id)), !hadEFI || regularFile(paths.efi(id)) else {
            throw StoreError.transactionPending(id)
        }
        let root = recoveryRoot(id)
        let fm = FileManager.default
        if try isDefinitelyAbsent(root) {
            try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try requirePrivateDirectory(root)
        let stage = journalDirectory(record).appendingPathComponent("recovery-owner")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let owner = try JSONEncoder().encode(AccountTxn.RecoveryOwner(account: id, operation: record.id))
        try FileOps.writeAtomically(owner, to: stage.appendingPathComponent("owner.json"), mode: 0o600)
        let directory = recoveryDirectory(record)
        try renameExclusively(stage, to: directory)
        diskCheckpoint("media.backupOwned")
        try clonePrivate(paths.disk(id), to: directory.appendingPathComponent(disk))
        diskCheckpoint("\(record.kind.rawValue).backupDisk")
        if hadEFI {
            try clonePrivate(paths.efi(id), to: directory.appendingPathComponent(efi))
            diskCheckpoint("\(record.kind.rawValue).backupEFI")
        }
    }

    private func clonePrivate(_ source: URL, to destination: URL) throws {
        try requireWritesOpen()
        try FileOps.clone(source, to: destination)
        guard chmod(destination.path, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func mediaIdentity(_ url: URL) throws -> AccountTxn.MediaIdentity? {
        var metadata = stat()
        if lstat(url.path, &metadata) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == getuid() else { throw RuntimeError("活动介质类型或归属异常") }
        return .init(device: metadata.st_dev, inode: metadata.st_ino)
    }

    private func finishMedia(_ record: AccountTxn.Journal, config: AccountConfig, committed: Bool) throws -> AccountConfig {
        let id = record.account
        guard try readConfig(id) == config, let disk = try mediaIdentity(paths.disk(id)) else { throw StoreError.transactionPending(id) }
        let efi = try mediaIdentity(paths.efi(id))
        let expectsEFI = committed || record.artifacts.hadEFI == true
        guard (efi != nil) == expectsEFI else { throw StoreError.transactionPending(id) }
        var stage = record
        stage.settlement = .init(committed: committed, generation: config.generation, disk: disk, efi: efi)
        try mark(.cleanup, in: &stage)
        diskCheckpoint("media.cleanupReady")
        return try settleMediaCleanup(stage)
    }

    private func settleMediaCleanup(_ record: AccountTxn.Journal) throws -> AccountConfig {
        try requireWritesOpen()
        let id = record.account
        let current = try readConfig(id)
        guard let settled = record.settlement, current.generation == settled.generation,
              try mediaIdentity(paths.disk(id)) == settled.disk, try mediaIdentity(paths.efi(id)) == settled.efi else {
            throw StoreError.transactionPending(id)
        }
        var expected = try snapshot(settled.committed ? record.target : record.before, id: id)
        expected.generation = settled.generation
        guard current == expected else { throw StoreError.staleConfig(id) }
        do {
            try removeMediaBackup(record)
        } catch {
            let failure = error as NSError
            let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
            if cause.domain == NSPOSIXErrorDomain, [Int(EPERM), Int(EACCES)].contains(cause.code),
               verifiedCleanupLocation(record) != nil {
                throw StoreError.mediaBackupPermissionDenied(id, committed: settled.committed)
            }
            throw error
        }
        if record.kind == .upgrade { try scrubUpgradeStaging(paths.accountDir(id)) }
        try retireTxn(record)
        return current
    }

    private func cleanupDirectory(_ record: AccountTxn.Journal) -> URL {
        recoveryRoot(record.account).appendingPathComponent(".cleanup-\(record.id.uuidString)")
    }

    private func verifiedCleanupLocation(_ record: AccountTxn.Journal) -> URL? {
        let locations = [recoveryDirectory(record), cleanupDirectory(record)].compactMap {
            try? verifiedRecovery(record, at: $0)
        }
        return locations.count == 1 ? locations.first : nil
    }

    private func removeMediaBackup(_ record: AccountTxn.Journal) throws {
        let root = recoveryRoot(record.account)
        guard try !isDefinitelyAbsent(root) else { return }
        try requirePrivateDirectory(root)
        let removing = cleanupDirectory(record)
        if try !isDefinitelyAbsent(recoveryDirectory(record)) {
            try renameExclusively(verifiedRecovery(record), to: removing)
            diskCheckpoint("media.backupHidden")
        }
        if try !isDefinitelyAbsent(removing) {
            try requirePrivateDirectory(removing)
            let fm = FileManager.default
            let names = try fm.contentsOfDirectory(atPath: removing.path)
            if !names.isEmpty {
                _ = try verifiedRecovery(record, at: removing)
                let expected = record.kind == .reset ? ["old-disk.raw", "old-efi.nvram"] : ["disk.raw", "efi.nvram"]
                let payload = names.filter { $0 != "owner.json" }
                guard payload.allSatisfy({ expected.contains($0) && privateRegularFile(removing.appendingPathComponent($0)) }) else {
                    throw StoreError.transactionPending(record.account)
                }
                // Preserve ownership through a partial deletion, then retire only an empty directory.
                for name in payload + ["owner.json"] {
                    guard unlink(removing.appendingPathComponent(name).path) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }
            }
            guard rmdir(removing.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            diskCheckpoint("media.backupRemoved")
        }
        _ = rmdir(root.path)
    }

    private func settleReset(_ record: AccountTxn.Journal,
                             checkpoint: (ResetCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        if record.phase == .cleanup { return try settleMediaCleanup(record) }
        let id = record.account
        let original = try snapshot(record.before, id: id)
        let target = try snapshot(record.target, id: id)
        let directory = transactionDirectory(id)
        if record.phase != .commit {
            // Before commit neither disk nor EFI was replaced. The original config may be reinstalled.
            guard regularFile(paths.disk(id)) else { throw StoreError.transactionPending(id) }
            var replay = record
            let (current, restored) = try rollbackPlan(original, target: target, record: &replay)
            if restored != current { try writeSnapshot(restored) }
            return try finishMedia(replay, config: restored, committed: false)
        }
        let current = try readConfig(id)
        guard current == original || current == target,
              regularFile(directory.appendingPathComponent("disk.raw")),
              regularFile(directory.appendingPathComponent("efi.nvram")) else { throw StoreError.transactionPending(id) }
        if current != target { try writeSnapshot(target) }
        diskCheckpoint("reset.config")
        try checkpoint(.afterConfig)
        try installResetDisks(id, journal: directory, afterDisk: { try checkpoint(.afterDisk) }, retire: false)
        return try finishMedia(record, config: target, committed: true)
    }

    private func installResetDisks(_ id: AccountID, journal: URL, afterDisk: () throws -> Void = {}, retire: Bool = true) throws {
        try replaceWithClone(journal.appendingPathComponent("disk.raw"), at: paths.disk(id), journal: journal)
        diskCheckpoint("reset.installDisk")
        try afterDisk()
        try replaceWithClone(journal.appendingPathComponent("efi.nvram"), at: paths.efi(id), journal: journal)
        diskCheckpoint("reset.installEFI")
        if retire { try retireJournal(journal) }
    }

    private func recoverInterruptedReset(_ id: AccountID) throws {
        let fm = FileManager.default
        let journal = legacyResetJournal(id)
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
                diskCheckpoint("reset.recoverConfig")
            case .installing:
                return try installResetDisks(id, journal: journal)
            case nil:
                throw StoreError.resetPending(id)
            }
        }
        try retireJournal(journal) // no phase means staging was interrupted before any live write
    }

    private func replaceWithClone(_ original: URL, at destination: URL, journal: URL) throws {
        try requireWritesOpen()
        let scratch = journal.appendingPathComponent("replacement.tmp")
        if (try? FileManager.default.removeItem(at: scratch)) != nil { diskCheckpoint("journal.clearReplacement") }
        try FileOps.clone(original, to: scratch)
        diskCheckpoint("journal.cloneReplacement." + original.lastPathComponent)
        guard chmod(scratch.path, 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        diskCheckpoint("journal.replacementMode")
        guard rename(scratch.path, destination.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    private func retiredJournal(_ journal: URL) -> URL { journal.appendingPathExtension("retired") }

    /// Rename the whole journal first. A crash during recursive deletion cannot make live recovery
    /// mistake a partially deleted backup for an unfinished transaction.
    private func retireJournal(_ journal: URL) throws {
        let retired = retiredJournal(journal)
        if (try? FileManager.default.removeItem(at: retired)) != nil { diskCheckpoint("journal.clearRetired") }
        guard rename(journal.path, retired.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        diskCheckpoint("journal.retired")
        try? FileManager.default.removeItem(at: retired)
        diskCheckpoint("journal.cleaned")
    }

    // MARK: 升级环境（保留登录态）

    /// Host side of the guest's login-state backup (`claude-home.tgz`), shared into the VM while it runs.
    func upgradeStaging(_ id: AccountID) -> URL { paths.accountDir(id).appendingPathComponent(".upgrade", isDirectory: true) }
    /// The pre-upgrade disk, EFI store and config, kept until the restored login is confirmed.
    func upgradeOld(_ id: AccountID) -> URL {
        if transactionKind(id) == .upgrade, let record = try? journal(id) { return recoveryDirectory(record) }
        return legacyUpgradeOld(id)
    }

    private func legacyUpgradeOld(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent(".upgrade-old", isDirectory: true)
    }

    /// Fresh 0700 staging directory (any earlier leftover removed).
    @discardableResult
    func prepareUpgradeStaging(_ id: AccountID, owner: AccountTxn.Permit? = nil) throws -> URL {
        try accountLock.withLock {
            try requireOwner(id, owner, kind: .upgrade)
            try ensureLayout()
            guard !transactionPending(id), !legacyPending(id) else { throw StoreError.transactionPending(id) }
            let dir = upgradeStaging(id)
            try scrubUpgradeStaging(paths.accountDir(id))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            diskCheckpoint("upgrade.createStaging")
            return dir
        }
    }

    /// Persisted phase of an upgrade (`.upgrade-old/state`): what a crash recovery must do.
    enum UpgradeState: String {
        /// Old disk being moved aside / new one cloned: roll back.
        case swapping
        /// New disk in place, login not yet confirmed: roll back.
        case swapped
        /// Restored login verified, old disk being deleted: finish the delete, never roll back.
        case committing
        case ambiguous // recovery-only. Never written to disk.
    }

    private func upgradeStateFile(_ id: AccountID) -> URL { legacyUpgradeOld(id).appendingPathComponent("state") }

    func upgradeState(_ id: AccountID) -> UpgradeState? {
        if transactionKind(id) == .upgrade, let record = try? journal(id) {
            if record.phase == .commit || record.settlement?.committed == true { return .committing }
            let current = try? readConfig(id)
            return current != nil && (try? current?.encoded()) == record.target ? .swapped : .swapping
        }
        return legacyUpgradeState(id)
    }

    private func legacyUpgradeState(_ id: AccountID) -> UpgradeState? {
        guard (try? isDefinitelyAbsent(legacyUpgradeOld(id))) != true else { return nil }
        let raw = (try? String(contentsOf: upgradeStateFile(id), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.flatMap(UpgradeState.init) ?? .ambiguous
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
    func beginUpgrade(_ id: AccountID, confirmedTarget: UpgradeTarget, owner: AccountTxn.Permit? = nil) throws -> AccountConfig {
        try ensureLayout()
        try verifyLocalBaseForClone()
        return try accountLock.withLock { try baseLock.withLock {
            let base = try requireCloneBase(matching: confirmedTarget)
            try requireVerifiedLocalBase()
            let original = try load(id)
            _ = try checkedUpgradeTarget(base, account: original)
            let target = try updatedMediaConfig(original, base: base)
            let hadEFI = try !isDefinitelyAbsent(paths.efi(id))
            var record = try beginJournal(.upgrade, id: id, owner: owner, before: original, target: target, hadEFI: hadEFI)
            let directory = transactionDirectory(id)
            diskCheckpoint("upgrade.publish")
            do {
                try backupMedia(record, disk: "disk.raw", efi: "efi.nvram", hadEFI: hadEFI)
                let disk = directory.appendingPathComponent("next-disk.raw")
                let efi = directory.appendingPathComponent("next-efi.nvram")
                try FileOps.clone(paths.baseDisk, to: disk)
                diskCheckpoint("upgrade.cloneDisk")
                try FileOps.clone(paths.baseEFI, to: efi)
                try requireVerifiedLocalBase()
                diskCheckpoint("upgrade.cloneEFI")
                try mark(.prepared, in: &record)
                diskCheckpoint("upgrade.prepared")
                try replaceWithClone(disk, at: paths.disk(id), journal: directory)
                diskCheckpoint("upgrade.installDisk")
                try replaceWithClone(efi, at: paths.efi(id), journal: directory)
                diskCheckpoint("upgrade.installEFI")
                try writeSnapshot(target)
                diskCheckpoint("upgrade.config")
                diskCheckpoint("upgrade.swapped")
                return target
            } catch {
                do {
                    try scrubUpgradeStaging(paths.accountDir(id))
                    _ = try settleUpgrade(journal(id))
                } catch let recovery {
                    throw StoreError.rollbackFailed(id, cause: String(describing: error),
                                                    rollback: String(describing: recovery), oldDisk: upgradeDiskFact(id))
                }
                throw error
            }
        } }
    }

    /// The new environment has been verified. This marker makes the decision durable even if
    /// the cleanup cannot finish immediately.
    func commitUpgrade(_ id: AccountID, owner: AccountTxn.Permit? = nil) throws {
        try accountLock.withLock {
            try requireOwner(id, owner, kind: .upgrade)
            try ensureLayout()
            var record = try journal(id)
            guard !legacyPending(id), record.kind == .upgrade, record.phase == .prepared,
                  try readConfig(id) == snapshot(record.target, id: id),
                  regularFile(paths.disk(id)), regularFile(paths.efi(id)) else { throw StoreError.transactionPending(id) }
            try mark(.commit, in: &record)
            diskCheckpoint("upgrade.committing")
            _ = try settleUpgrade(record)
        }
    }

    @discardableResult
    func rollbackUpgrade(_ id: AccountID, owner: AccountTxn.Permit? = nil) throws -> AccountConfig? {
        try accountLock.withLock {
            try requireOwner(id, owner, kind: .upgrade)
            try ensureLayout()
            try scrubUpgradeStaging(paths.accountDir(id))
            if transactionPending(id) {
                guard !legacyPending(id) else { throw StoreError.transactionPending(id) }
                let record = try journal(id)
                guard record.kind == .upgrade else { throw StoreError.transactionPending(id) }
                return try settleUpgrade(record)
            }
            return try rollbackLegacyUpgrade(id)
        }
    }

    private func settleUpgrade(_ initial: AccountTxn.Journal) throws -> AccountConfig {
        var record = initial
        if record.phase == .cleanup { return try settleMediaCleanup(record) }
        let id = record.account
        let original = try snapshot(record.before, id: id)
        let target = try snapshot(record.target, id: id)
        let directory = transactionDirectory(id)
        let result: AccountConfig
        switch record.phase {
        case .preparing:
            guard regularFile(paths.disk(id)) else { throw StoreError.transactionPending(id) }
            let (current, restored) = try rollbackPlan(original, target: target, record: &record)
            if restored != current { try writeSnapshot(restored) }
            result = restored
        case .commit:
            guard try readConfig(id) == target, regularFile(paths.disk(id)), regularFile(paths.efi(id)) else {
                throw StoreError.transactionPending(id)
            }
            result = target
        case .prepared, .rollback:
            let recovery = try verifiedRecovery(record)
            let disk = recovery.appendingPathComponent("disk.raw")
            let efi = recovery.appendingPathComponent("efi.nvram")
            guard let hadEFI = record.artifacts.hadEFI,
                  privateRegularFile(disk), !hadEFI || privateRegularFile(efi) else {
                throw StoreError.rollbackFailed(id, cause: "升级中断", rollback: "找不到升级前的磁盘或 EFI",
                                                oldDisk: upgradeDiskFact(id))
            }
            let (current, restored) = try rollbackPlan(original, target: target, record: &record)
            if record.phase != .rollback {
                try mark(.rollback, in: &record)
                diskCheckpoint("upgrade.rollback")
            }
            try replaceWithClone(disk, at: paths.disk(id), journal: directory)
            diskCheckpoint("upgrade.rollbackDisk")
            if hadEFI {
                try replaceWithClone(efi, at: paths.efi(id), journal: directory)
                diskCheckpoint("upgrade.rollbackEFI")
            } else if try !isDefinitelyAbsent(paths.efi(id)) {
                try FileManager.default.removeItem(at: paths.efi(id))
                diskCheckpoint("upgrade.rollbackRemoveEFI")
            }
            result = restored
            if result != current { try writeSnapshot(result) }
            diskCheckpoint("upgrade.rollbackConfig")
        case .cleanup:
            throw StoreError.transactionPending(id)
        }
        return try finishMedia(record, config: result, committed: record.phase == .commit)
    }

    private func rollbackPlan(_ original: AccountConfig, target: AccountConfig,
                              record: inout AccountTxn.Journal) throws -> (AccountConfig?, AccountConfig) {
        let id = original.id
        let absent = try isDefinitelyAbsent(paths.configFile(id))
        let current = absent ? nil : try readConfig(id)
        if current == original, record.rollbackGeneration == nil { return (current, original) }
        var restored = original
        if let generation = record.rollbackGeneration {
            restored.generation = generation
        } else {
            restored.generation = max(original.generation, target.generation, current?.generation ?? 0)
            restored = try nextGeneration(restored)
        }
        guard current == nil || current == original || current == target || current == restored else {
            throw StoreError.staleConfig(id)
        }
        if record.rollbackGeneration == nil {
            record.rollbackGeneration = restored.generation
            try writeJournal(record, in: journalDirectory(record))
            diskCheckpoint("media.rollbackGeneration")
        }
        return (current, restored)
    }

    func upgradeDiskFact(_ id: AccountID) -> OldDisk {
        let directory = upgradeOld(id)
        if let record = try? journal(id), record.kind == .upgrade {
            if let verified = try? verifiedRecovery(record), privateRegularFile(verified.appendingPathComponent("disk.raw")) { return .backup }
        } else if (try? requirePrivateDirectory(directory, allowGroupAndOther: true)) != nil,
                  regularFile(directory.appendingPathComponent("disk.raw")) { return .backup }
        if !regularFile(paths.disk(id)) {
            if (try? isDefinitelyAbsent(paths.disk(id))) == true,
               (try? isDefinitelyAbsent(directory.appendingPathComponent("disk.raw"))) == true { return .missing }
            return .uncertain
        }
        if transactionKind(id) == .upgrade, (try? journal(id).phase) == .preparing { return .inPlace }
        if (try? baselineUpgradePreparation(id)) != nil { return .inPlace }
        return .uncertain
    }

    func recoveryLocation(for id: AccountID) -> URL {
        if let record = try? journal(id), record.kind == .reset || record.kind == .upgrade {
            if record.phase == .cleanup {
                if let directory = verifiedCleanupLocation(record) { return directory }
            } else if let directory = try? verifiedRecovery(record),
                      privateRegularFile(directory.appendingPathComponent(record.kind == .reset ? "old-disk.raw" : "disk.raw")) {
                return directory
            }
        }
        for (directory, disk) in [(legacyUpgradeOld(id), "disk.raw"), (legacyResetJournal(id), "old-disk.raw"), (legacyReset(id), "disk.raw")] {
            if (try? requirePrivateDirectory(paths.accountDir(id), allowGroupAndOther: true)) != nil,
               (try? requirePrivateDirectory(directory, allowGroupAndOther: true)) != nil,
               regularFile(directory.appendingPathComponent(disk)) { return directory }
        }
        let account = paths.accountDir(id)
        return (try? requirePrivateDirectory(account, allowGroupAndOther: true)) != nil ? account : paths.accountsDir
    }

    /// Puts the pre-upgrade disk / EFI back and restores the disk-related config fields (capabilities,
    /// base version, share root). Node, folders and other settings changed meanwhile are kept.
    /// Throws (and keeps `.upgrade-old/` and its mark) when the account cannot be put back as it was.
    private func rollbackLegacyUpgrade(_ id: AccountID) throws -> AccountConfig? {
        let fm = FileManager.default
        let old = legacyUpgradeOld(id)
        guard let state = legacyUpgradeState(id) else { return nil }
        if state == .ambiguous {
            guard let original = try? baselineUpgradePreparation(id) else { throw StoreError.ambiguousUpgrade(id) }
            try retireJournal(old)
            cleanupUpgradeStaging(id)
            return original
        }
        guard state != .committing else {
            // The new disk was already verified: finishing the commit is the only consistent outcome.
            try retireJournal(old)
            cleanupUpgradeStaging(id)
            return try load(id)
        }
        let oldDisk = old.appendingPathComponent("disk.raw"), oldEFI = old.appendingPathComponent("efi.nvram")
        let beforeData = try? Data(contentsOf: old.appendingPathComponent("config.json"))
        let hasOldDisk = regularFile(oldDisk)
        let diskFact = upgradeDiskFact(id)
        if !hasOldDisk && !regularFile(paths.disk(id)) {
            throw StoreError.rollbackFailed(id, cause: "升级中断", rollback: "找不到升级前的磁盘", oldDisk: diskFact)
        }
        if state == .swapped, !hasOldDisk {
            guard let beforeData, let snapshot = try? AccountConfig.decode(beforeData),
                  let current = try? load(id, allowPendingUpgrade: true),
                  legacyRollbackAlreadyRestored(id, original: snapshot, current: current) else {
                throw StoreError.uncertainLegacyRollback(id)
            }
            try retireJournal(old)
            cleanupUpgradeStaging(id)
            return current
        }
        guard let beforeData, let before = try? snapshot(beforeData, id: id) else {
            throw StoreError.rollbackFailed(id, cause: "升级中断", rollback: "找不到升级前的配置", oldDisk: diskFact)
        }
        var config = try load(id, allowPendingUpgrade: true)
        if !hasOldDisk, config != before { throw StoreError.uncertainLegacyRollback(id) }
        // Restoring via clones leaves the original backups in place across failure or force quit.
        if hasOldDisk {
            try replaceWithClone(oldDisk, at: paths.disk(id), journal: old)
            diskCheckpoint("upgrade.rollbackDisk")
        }
        if fm.fileExists(atPath: oldEFI.path) {
            try replaceWithClone(oldEFI, at: paths.efi(id), journal: old)
            diskCheckpoint("upgrade.rollbackEFI")
        } else if fm.fileExists(atPath: old.appendingPathComponent("no-efi").path),
                  fm.fileExists(atPath: paths.efi(id).path) {
            try fm.removeItem(at: paths.efi(id))
            diskCheckpoint("upgrade.rollbackRemoveEFI")
        }
        config.guestCapabilities = before.guestCapabilities
        config.baseVersion = before.baseVersion
        config.baseDiskSHA256 = before.baseDiskSHA256
        config.sharedFolders = config.sharedFolders.map { $0.rooted(at: config.shareRoot) }
        try writeSnapshot(config)
        diskCheckpoint("upgrade.rollbackConfig")
        try retireJournal(old)
        cleanupUpgradeStaging(id)
        return config
    }

    /// The baseline wrote retains-backups before publishing the first phase and retired its
    /// entire journal before cleanup. This exact footprint proves that no live media moved.
    private func baselineUpgradePreparation(_ id: AccountID) throws -> AccountConfig? {
        let journal = upgradeOld(id)
        func regularSize(_ url: URL) -> Int64? {
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return info.st_size
        }
        var directory = stat()
        guard lstat(journal.path, &directory) == 0, (directory.st_mode & S_IFMT) == S_IFDIR,
              try isDefinitelyAbsent(upgradeStateFile(id)),
              regularSize(journal.appendingPathComponent("retains-backups")) == 0,
              try isDefinitelyAbsent(journal.appendingPathComponent("disk.raw")),
              try isDefinitelyAbsent(journal.appendingPathComponent("efi.nvram")),
              try isDefinitelyAbsent(journal.appendingPathComponent("replacement.tmp")),
              (regularSize(paths.disk(id)) ?? 0) > 0 else { return nil }
        let noEFI = journal.appendingPathComponent("no-efi")
        if try isDefinitelyAbsent(noEFI) {
            guard (regularSize(paths.efi(id)) ?? 0) > 0 else { return nil }
        } else {
            guard regularSize(noEFI) == 0, try isDefinitelyAbsent(paths.efi(id)) else { return nil }
        }
        let saved = journal.appendingPathComponent("config.json")
        guard (regularSize(saved) ?? 0) > 0, (regularSize(paths.configFile(id)) ?? 0) > 0 else { return nil }
        let original = try AccountConfig.decode(Data(contentsOf: saved))
        let current = try AccountConfig.decode(Data(contentsOf: paths.configFile(id)))
        return original.id == id && original == current ? current : nil
    }

    private func cleanupUpgradeStaging(_ id: AccountID) {
        try? scrubUpgradeStaging(paths.accountDir(id))
    }

    private func scrubUpgradeStaging(_ account: URL) throws {
        try requireWritesOpen()
        guard try !isDefinitelyAbsent(account) else { return }
        try requirePrivateDirectory(account, allowGroupAndOther: true)
        let staging = account.appendingPathComponent(".upgrade")
        if try !isDefinitelyAbsent(staging) {
            try FileManager.default.removeItem(at: staging)
            diskCheckpoint("upgrade.cleanupStaging")
        }
    }

    private func recoverOrphanBackups(_ id: AccountID) throws {
        guard let config = try? load(id), regularFile(paths.disk(id)) else { return }
        if config.network == .fixedNode, try secrets.load(id) == nil { return }
        let root = recoveryRoot(id)
        guard try !isDefinitelyAbsent(root) else { return }
        try requirePrivateDirectory(root)
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: root.path) {
            let directory = root.appendingPathComponent(name)
            guard let operation = UUID(uuidString: name),
                  (try? recoveryOwner(in: directory)) == .init(account: id, operation: operation) else { continue }
            try fm.removeItem(at: directory)
            diskCheckpoint("recovery.orphanBackup")
        }
        _ = rmdir(root.path)
    }

    /// Legacy rollback moved both backups home, then atomically wrote the old source metadata.
    /// A matching config alone cannot prove restoration: it must postdate the swapped marker,
    /// describe a distinguishable source, and have both live media as real, non-empty files.
    private func legacyRollbackAlreadyRestored(_ id: AccountID, original: AccountConfig, current: AccountConfig) -> Bool {
        let old = legacyUpgradeOld(id)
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
        var cleanupFailures: [Error] = []
    }

    /// At launch: an upgrade cut short goes back to the old disk (it still has the login), or — when the
    /// restored login had already been verified — finishes its commit.
    func recoverInterruptedUpgrades() -> UpgradeRecovery {
        accountLock.withLock { recoverAtLaunch() }
    }

    private func recoverAtLaunch() -> UpgradeRecovery {
        var out = UpgradeRecovery()
        guard writesOpen, DataLayout.check(paths.root, allowPrevious: false) == nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path) else { return out }
        let aliases = caseAliases(in: names)
        for name in names where AccountID(name.lowercased()) != nil {
            do { try scrubUpgradeStaging(paths.accountsDir.appendingPathComponent(name)) }
            catch { out.cleanupFailures.append(error) }
        }
        recoverTransactions(aliases: aliases, report: &out)
        // Re-enumerate after replay: published and removed account directories may have changed.
        let currentNames = (try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)) ?? names
        recoverAccountDirectories(currentNames, aliases: aliases, failures: &out.cleanupFailures)
        for id in currentNames.compactMap(AccountID.init) where aliases[id] == nil && owners[id] == nil && !transactionPending(id) {
            let count = [legacyBindingPending(id), resetPending(id), legacyUpgradeState(id) != nil].filter { $0 }.count
            if count > 1 { out.failed.append((id, StoreError.transactionPending(id))); continue }
            if bindingPending(id) {
                do {
                    try recoverBinding(id)
                    out.bindingRecovered.append(id)
                } catch {
                    out.bindingFailed.append((id, error))
                    continue
                }
            }
            let journals = [resetJournal(id), legacyReset(id)] + (upgradeState(id) == .ambiguous ? [] : [upgradeOld(id)])
            for journal in journals {
                if (try? FileManager.default.removeItem(at: retiredJournal(journal))) != nil {
                    diskCheckpoint("recovery.cleanedRetired")
                }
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
            if let state = upgradeState(id) {
                do {
                    try rollbackUpgrade(id)
                    if state == .committing { out.completed.append(id) } else { out.rolledBack.append(id) }
                } catch {
                    NSLog("cchouse: account \(id.rawValue) upgrade recovery failed: \(error)")
                    out.failed.append((id, error))
                    continue
                }
            }
            if let data = try? Data(contentsOf: paths.configFile(id)),
               let config = try? AccountConfig.decode(data), config.id == id, config.network != .hostDirect {
                cleanupStaleNATMarker(id)
            }
            do { try recoverOrphanBackups(id) }
            catch { out.cleanupFailures.append(error) }
        }
        return out
    }

    private func recoverTransactions(aliases: [AccountID: [AccountAlias]], report: inout UpgradeRecovery) {
        let names: [String]
        do {
            if try isDefinitelyAbsent(transactionsDir) { return }
            try requirePrivateDirectory(transactionsDir)
            names = try FileManager.default.contentsOfDirectory(atPath: transactionsDir.path)
        } catch { report.cleanupFailures.append(error); return }
        for name in names.sorted(by: { (AccountID($0) == nil ? 1 : 0, $0) < (AccountID($1) == nil ? 1 : 0, $1) }) {
            if let id = AccountID(name) {
                guard owners[id] == nil else { continue }
                var kind: AccountTxn.Kind?
                do {
                    let record = try journal(id)
                    kind = record.kind
                    guard aliases[id] == nil else { throw StoreError.transactionPending(id) }
                    _ = try settleRecorded(record)
                    switch record.kind {
                    case .bind: report.bindingRecovered.append(id)
                    case .reset: report.resetRecovered.append(id)
                    case .upgrade:
                        if record.phase == .commit || record.settlement?.committed == true { report.completed.append(id) }
                        else { report.rolledBack.append(id) }
                    default: break
                    }
                } catch {
                    if case StoreError.mediaBackupPermissionDenied = error {
                        report.cleanupFailures.append(error)
                        continue
                    }
                    switch kind {
                    case .bind: report.bindingFailed.append((id, error))
                    case .reset: report.resetFailed.append((id, error))
                    case .create, .delete: report.cleanupFailures.append(error)
                    default: report.failed.append((id, error))
                    }
                }
            } else if let operation = deletionOperation(name) {
                do {
                    let record = try deletionRecord(operation)
                    guard owners[record.account] == nil, !transactionPending(record.account) else { continue }
                    _ = try settleDelete(record)
                } catch { report.cleanupFailures.append(error) }
            } else if [".preparing-", ".retired-"].contains(where: { prefix in
                name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
            }) {
                do {
                    try FileManager.default.removeItem(at: transactionsDir.appendingPathComponent(name))
                    diskCheckpoint("recovery.cleanedRetired")
                } catch { report.cleanupFailures.append(error) }
            }
        }
        _ = rmdir(transactionsDir.path)
    }

    /// Session replay uses the same durable decision as recovery after a process death.
    func recoverAccount(_ id: AccountID, owner: AccountTxn.Permit) throws -> AccountConfig? {
        try accountLock.withLock {
            try requireOwner(id, owner)
            try ensureLayout()
            guard transactionPending(id) else { return nil }
            let record = try journal(id)
            guard record.id == owner.id, record.kind == owner.kind else { throw StoreError.transactionPending(id) }
            return try settleRecorded(record)
        }
    }

    private func settleRecorded(_ record: AccountTxn.Journal) throws -> AccountConfig? {
        guard !legacyPending(record.account) else { throw StoreError.transactionPending(record.account) }
        recovering[record.account] = record.id
        defer { recovering[record.account] = nil }
        switch record.kind {
        case .bind: return try settleBinding(record)
        case .reset: return try settleReset(record)
        case .upgrade: return try settleUpgrade(record)
        case .create: return try settleCreate(record)
        case .delete: return try settleDelete(record)
        case .restart: throw StoreError.transactionPending(record.account)
        }
    }

    private func recoverAccountDirectories(_ names: [String], aliases: [AccountID: [AccountAlias]], failures: inout [Error]) {
        let fm = FileManager.default
        for name in names {
            if name.hasPrefix(".creating-"), UUID(uuidString: String(name.dropFirst(".creating-".count))) != nil {
                do {
                    try fm.removeItem(at: paths.accountsDir.appendingPathComponent(name))
                    diskCheckpoint("recovery.abandonedCreate")
                } catch { failures.append(error) }
            }
            if name.hasPrefix(".deleting-"), UUID(uuidString: String(name.dropFirst(".deleting-".count))) != nil {
                let staged = paths.accountsDir.appendingPathComponent(name)
                let config = (try? Data(contentsOf: staged.appendingPathComponent("config.json"))).flatMap { try? AccountConfig.decode($0) }
                let id = config?.id
                do { try finishDeletion(staged, id: id, aliases: aliases) }
                catch { failures.append(error) }
            }
        }
        if let files = secrets as? FileSecretStore {
            do {
                try files.clearAbandonedWrites(keepReplacement: { id in
                    transactionPending(id) || bindingPending(id) || (aliases[id] ?? []).contains { candidate in
                        !candidate.verifiedOwner || (try? isDefinitelyAbsent(bindingIntentURL(in: candidate.directory))) != true
                    }
                }) {
                    diskCheckpoint("recovery.secretScratch")
                }
            } catch { failures.append(error) }
        }
        do {
            let protectedDeletes = Set(try deletionRecords().map(\.account))
            let legacyDeletes = Set(try FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)
                .filter { deletionOperation($0) != nil }.compactMap { name in
                    let config = paths.accountsDir.appendingPathComponent(name).appendingPathComponent("config.json")
                    guard regularFile(config), let data = try? Data(contentsOf: config) else { return nil as AccountID? }
                    return (try? AccountConfig.decode(data))?.id
                })
            for id in try secrets.accountIDs() {
                do {
                    if !transactionPending(id), !protectedDeletes.contains(id), !legacyDeletes.contains(id) {
                        try removeOrphanedSecret(id, aliases: aliases, checkpoint: "recovery.orphanSecret")
                    }
                }
                catch { failures.append(error) }
            }
        } catch { failures.append(error) }
    }

    private func removeOrphanedSecret(_ id: AccountID, aliases: [AccountID: [AccountAlias]], checkpoint: String) throws {
        if aliases[id] == nil, try isDefinitelyAbsent(paths.accountDir(id)) {
            try secrets.delete(id)
            diskCheckpoint(checkpoint)
        }
    }

    /// A tombstone is only published after checking the live account. Once hidden, it is never
    /// loaded again. If another account now owns the ID, its credential belongs to that account.
    private func finishDeletion(_ staged: URL, id: AccountID?, aliases: [AccountID: [AccountAlias]]) throws {
        if let id {
            guard !transactionPending(id) else { throw StoreError.transactionPending(id) }
            if aliases[id] == nil, try isDefinitelyAbsent(paths.accountDir(id)),
               try secrets.credentialID(id, assigningIfMissing: false) != nil {
                throw StoreError.transactionPending(id)
            }
            try removeOrphanedSecret(id, aliases: aliases, checkpoint: "delete.secret")
        }
        try FileManager.default.removeItem(at: staged)
        diskCheckpoint("delete.directory")
    }

    private func accountAliases() throws -> [AccountID: [AccountAlias]] {
        caseAliases(in: try FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path))
    }

    private func deletionOperation(_ name: String) -> UUID? {
        let prefix = ".deleting-"
        guard name.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(name.dropFirst(prefix.count)))
    }

    private func deletionRecord(_ operation: UUID) throws -> AccountTxn.Journal {
        let record = try readJournal(in: deletionDirectory(operation))
        guard record.kind == .delete, record.id == operation else { throw StoreError.transactionPending(record.account) }
        return record
    }

    private func deletionRecords() throws -> [AccountTxn.Journal] {
        if try isDefinitelyAbsent(transactionsDir) { return [] }
        try requirePrivateDirectory(transactionsDir)
        return try FileManager.default.contentsOfDirectory(atPath: transactionsDir.path)
            .compactMap(deletionOperation).map(deletionRecord)
    }

    private func isCommittedDeletion(_ record: AccountTxn.Journal) -> Bool {
        if record.phase == .cleanup { return true }
        let directory = deletionDirectory(record.id).appendingPathComponent("removed-account", isDirectory: true)
        return (try? requirePrivateDirectory(directory, allowGroupAndOther: true)) != nil
    }

    func delete(_ id: AccountID, owner: AccountTxn.Permit? = nil) throws {
        try accountLock.withLock {
            try requireOwner(id, owner, kind: .delete)
            try ensureLayout()
            let current = try load(id)
            let credential = try secrets.credentialID(id, assigningIfMissing: true)
            if credential != nil { diskCheckpoint("delete.credentialIdentity") }
            let record = try beginJournal(.delete, id: id, owner: owner, before: current, target: nil, credential: credential)
            diskCheckpoint("delete.intent")
            let stage = deletionDirectory(record.id).appendingPathComponent("removed-account", isDirectory: true)
            do { try renameExclusively(paths.accountDir(id), to: stage) }
            catch {
                _ = try? settleDelete(record)
                throw error
            }
            diskCheckpoint("delete.hide")
            do { _ = try settleDelete(record) }
            catch {
                do { _ = try settleDelete(deletionRecord(record.id)) }
                catch { throw StoreError.deleteCleanup(id, String(describing: error)) }
            }
        }
    }

    private func settleDelete(_ initial: AccountTxn.Journal) throws -> AccountConfig? {
        try requireWritesOpen()
        var record = initial
        let id = record.account
        let before = try snapshot(record.before, id: id)
        let stage = deletionDirectory(record.id).appendingPathComponent("removed-account", isDirectory: true)
        if record.phase != .cleanup, try isDefinitelyAbsent(stage) {
            guard try readConfig(id) == before else { throw StoreError.staleConfig(id) }
            try retireTxn(record)
            return before
        }
        if record.phase != .cleanup {
            try requirePrivateDirectory(stage, allowGroupAndOther: true)
            let hidden = try AccountConfig.decode(Data(contentsOf: stage.appendingPathComponent("config.json")))
            guard hidden == before else { throw StoreError.transactionPending(id) }
            try mark(.cleanup, in: &record)
            diskCheckpoint("delete.cleanupReady")
        }
        let aliases = try accountAliases()
        var unresolvedSecret = false
        if aliases[id] == nil, try isDefinitelyAbsent(paths.accountDir(id)), try secrets.load(id) != nil {
            if let identity = record.artifacts.credential, try secrets.credentialID(id, assigningIfMissing: false) == identity {
                try secrets.delete(id)
                diskCheckpoint("delete.secret")
            } else { unresolvedSecret = true }
        } else { diskCheckpoint("delete.secret") }
        try requireWritesOpen()
        if try !isDefinitelyAbsent(stage) { try FileManager.default.removeItem(at: stage) }
        diskCheckpoint("delete.directory")
        // Keep only the receipt when the remaining secret's owner cannot be proved.
        if unresolvedSecret { throw StoreError.transactionPending(id) }
        try retireTxn(record)
        return nil
    }
}
