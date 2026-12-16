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
    let hostActivation: PluginHostActivation
    @MainActor var pluginLibrary: PluginLibrary?
    @MainActor lazy var desktopCatalog = DesktopAppCatalog(paths: paths)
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
        case lockViolation(AccountID, NetworkMode)
        case resetPending(AccountID), bindingPending(AccountID), bindingRequired
        case legacyOperationPending
        case accountDirectoryAlias(String, AccountID)
        case accountDirectoryConflict(String, AccountID)
        case deleteCleanup(AccountID, String)
        case mediaBackupPermissionDenied(AccountID, committed: Bool)
        case transactionPending(AccountID), staleConfig(AccountID), quitting
        case mediaInUse(AccountID)
        case idMismatch(dir: AccountID, config: AccountID)
        case emptyDisplayName, displayNameTooLong(Int), duplicateDisplayName(String)
        var description: String {
            switch self {
            case .idMismatch(let d, let c): return "环境目录 \(d) 与配置中的环境 \(c) 不一致，已拒绝加载"
            case .emptyDisplayName: return "请输入环境名称"
            case .displayNameTooLong(let limit): return "名称最多 \(limit) 个字"
            case .duplicateDisplayName(let name): return "已有同名环境「\(name)」，换一个名称吧"
            case .lockViolation(let id, _):
                return "环境 \(id) 已锁定使用独立网络。当前网络设置与锁定状态不一致，请恢复为独立网络"
            case .resetPending(let id): return "环境 \(id) 有未完成的重置，暂不可用"
            case .bindingPending(let id): return "环境 \(id) 有未完成的网络绑定，暂不可用"
            case .legacyOperationPending: return "环境目录含旧版（v0.1.7 及更早）未完成操作的残留，已拒绝加载并保留原件"
            case .bindingRequired: return "请先绑定网络以完成切换"
            case .accountDirectoryAlias(let name, let id):
                return "环境目录 \(name) 的大小写与 \(id) 不一致，请在访达中改为 \(id)。"
            case .accountDirectoryConflict(let name, let id):
                return "环境目录 \(name) 与 \(id) 的归属有冲突。请在访达中保留原件，确认后仅保留正确的 \(id) 目录。"
            case .illegalTransition: return "当前网络模式只允许切换到独立网络"
            case .missingNode: return "使用独立网络前须绑定网络"
            case .baseMissing: return "未找到系统组件，请先在 cchouse 中完成首次准备"
            case .exists(let id): return "环境 \(id) 已存在"
            case .transactionPending(let id): return "环境 \(id) 有未完成的操作，暂无法执行"
            case .staleConfig(let id): return "环境 \(id) 配置已更新，请按当前配置重试"
            case .quitting: return "cchouse 正在退出"
            case .mediaInUse(let id): return "环境 \(id) 未能停止，磁盘未更改，请重启 cchouse"
            case .deleteCleanup(let id, let reason):
                return "环境 \(id) 已移出列表，清理失败：\(reason)。重启 cchouse 将重试。"
            case .mediaBackupPermissionDenied(let id, let committed):
                let settlement = committed ? "新状态已生效" : "已恢复到操作前状态"
                return "环境 \(id) 的当前数据已核实，\(settlement)。清理已确认的旧备份时权限不足。请在访达中查看备份目录，解除阻碍后重启 cchouse 重试。环境暂不可用。"
            case .notFound(let id): return "环境 \(id) 不存在"
            }
        }
    }

    /// Called on *every* refused write (AppModel shows it to the user); the write itself is blocked.
    var onLayoutRefusal: ((DataLayout.Refusal) -> Void)?

    init(paths: CCHPaths, secrets: SecretStore? = nil, hostActivation: PluginHostActivation? = nil,
         convenienceRunLink: @escaping () -> URL = { CCHPaths.convenienceRunLink }) {
        self.paths = paths
        self.hostActivation = hostActivation ?? PluginHostActivation(paths: paths)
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
              paths.root.path == CCHPaths.resolve(environment: [:], devBuild: false).root.path else { return }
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
        baseInfo != nil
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

    @discardableResult
    func requireCloneBase() throws -> BaseManifest {
        guard let base = try LocalBaseSnapshot.read(paths.baseDir) else { throw StoreError.baseMissing }
        return base.checksums
    }

    var baseInfo: BaseManifest? { (try? LocalBaseSnapshot.read(paths.baseDir))?.checksums }

    /// Publish only a complete local base. Hash outside both locks, then confirm the same files at
    /// the cutover. The caller still owns unsuccessful staging and may remove it after this returns.
    func commitBaseStaging(_ stagingDir: URL, expectedDiskID: String, isCancelled: () -> Bool) throws {
        try ensureLayout()
        if isCancelled() { throw CancellationError() }
        guard paths.isBaseStagingDirectory(stagingDir) else { throw ProvisioningError.invalidStaging }
        try requirePrivateDirectory(stagingDir)
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path))
        guard files == Set([BaseManifest.diskName, BaseManifest.efiName, BaseManifest.manifestName]),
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
                guard errno == ENOENT, Darwin.rename(stagingDir.path, paths.baseDir.path) == 0 else {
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
        var diskID: String { checksums.diskID }
        let checksums: BaseManifest
        let manifest: ProvisioningMedia.Fingerprint
        let disk: ProvisioningMedia.Fingerprint
        let efi: ProvisioningMedia.Fingerprint

        static func read(_ directory: URL) throws -> Self? {
            let manifestURL = directory.appendingPathComponent(BaseManifest.manifestName)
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
            let release = try BaseManifest.decode(data)
            let disk = try ProvisioningMedia.fingerprint(directory.appendingPathComponent(BaseManifest.diskName))
            let efi = try ProvisioningMedia.fingerprint(directory.appendingPathComponent(BaseManifest.efiName))
            guard before.links == 1, disk.links == 1, efi.links == 1,
                  disk.size == release.disk.sizeBytes, efi.size > 0 else { throw ProvisioningError.invalidComponents }
            return .init(checksums: release, manifest: before, disk: disk, efi: efi)
        }

        func verify(in directory: URL, isCancelled: () -> Bool = { false }) throws {
            let diskURL = directory.appendingPathComponent(BaseManifest.diskName)
            let efiURL = directory.appendingPathComponent(BaseManifest.efiName)
            guard try ProvisioningMedia.sha256(diskURL, isCancelled: isCancelled) == checksums.disk.sha256,
                  try ProvisioningMedia.sha256(efiURL, isCancelled: isCancelled) == checksums.efi.sha256 else {
                throw ProvisioningError.invalidComponents
            }
        }
    }

    /// After relaunch, establish the local base fingerprint once, outside the clone's locks.
    /// If a concurrent `commitBaseStaging` atomically swaps in a freshly verified base mid-hash,
    /// accept the already-verified successor or retry once; genuine corruption of an unchanged base
    /// is still rejected.
    private func verifyLocalBaseForClone() throws {
        enum Outcome { case done, retry }
        for attempt in 0..<2 {
            let candidate = try baseLock.withLock {
                let current = try LocalBaseSnapshot.read(paths.baseDir)
                return current == verifiedLocalBase ? nil : current
            }
            guard let candidate else { return }
            diskCheckpoint("base.beforeVerify")
            let verified: Bool
            do {
                try candidate.verify(in: paths.baseDir)
                verified = true
            } catch ProvisioningError.invalidComponents {
                verified = false
            }
            let outcome: Outcome = try baseLock.withLock {
                let current = try LocalBaseSnapshot.read(paths.baseDir)
                if verified, current == candidate {
                    verifiedLocalBase = candidate
                    return .done
                }
                if let current, current != candidate, current == verifiedLocalBase {
                    return .done
                }
                if attempt == 0, let current, current != candidate {
                    return .retry
                }
                throw ProvisioningError.invalidComponents
            }
            if outcome == .done { return }
        }
    }

    /// Recheck immediately before the existing clone transaction, while baseLock prevents a swap.
    private func requireVerifiedLocalBase() throws {
        guard let current = try LocalBaseSnapshot.read(paths.baseDir), current == verifiedLocalBase else {
            throw ProvisioningError.invalidComponents
        }
    }

    func isFixedNodeLocked(_ id: AccountID) -> Bool { FileManager.default.fileExists(atPath: paths.fixedNodeLock(id).path) }

    /// config.json is user-editable, so the one-way lock is *not* proven by it: a separate lock file,
    /// written whenever the account is saved as `fixed_node` and never removed (except by delete, or when
    /// the very save that created it fails), wins.
    func load(_ id: AccountID, allowPendingReset: Bool = false) throws -> AccountConfig {
        guard !legacyPending(id) else { throw StoreError.legacyOperationPending }
        if transactionPending(id) {
            switch try? journal(id).kind {
            case .bind: throw StoreError.bindingPending(id)
            case .reset where allowPendingReset: break
            case .reset: throw StoreError.resetPending(id)
            default: throw StoreError.transactionPending(id)
            }
        }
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
    func save(_ config: AccountConfig, owner: AccountTxn.Permit? = nil, requireExisting: Bool = false) throws -> AccountConfig {
        try accountLock.withLock {
            try requireOwner(config.id, owner)
            return try saveConfig(config, requireExisting: requireExisting)
        }
    }

    static let maxDisplayNameLength = 40

    static func normalizedDisplayName(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func displayNamesEqual(_ lhs: String, _ rhs: String) -> Bool {
        normalizedDisplayName(lhs).caseInsensitiveCompare(normalizedDisplayName(rhs)) == .orderedSame
    }

    static func renameDisplayNameError(typed: String, existingOthers: [String]) -> StoreError? {
        let normalized = normalizedDisplayName(typed)
        if normalized.isEmpty { return .emptyDisplayName }
        if normalized.count > maxDisplayNameLength { return .displayNameTooLong(maxDisplayNameLength) }
        if existingOthers.contains(where: { displayNamesEqual($0, normalized) }) {
            return .duplicateDisplayName(normalized)
        }
        return nil
    }

    /// Last corrupt `state.json` backup path created by `loadState()`, if any.
    private(set) var lastStateCorruptionBackup: URL?

    func consumeStateCorruptionBackup() -> URL? {
        accountLock.withLock {
            let backup = lastStateCorruptionBackup
            lastStateCorruptionBackup = nil
            return backup
        }
    }

    private func validateDisplayNameLocked(_ rawDisplayName: String, excluding excludedID: AccountID?) throws -> String {
        let normalized = Self.normalizedDisplayName(rawDisplayName)
        guard !normalized.isEmpty else { throw StoreError.emptyDisplayName }
        guard normalized.count <= Self.maxDisplayNameLength else { throw StoreError.displayNameTooLong(Self.maxDisplayNameLength) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)) ?? []
        let aliases = caseAliases(in: names)
        var existingOthers: [String] = []
        for otherID in names.compactMap(AccountID.init) where otherID != excludedID && aliases[otherID] == nil {
            if let other = try? readConfig(otherID, healLock: false, checkLock: false) {
                existingOthers.append(other.displayName)
            }
        }
        if let pendingNames = try? FileManager.default.contentsOfDirectory(atPath: transactionsDir.path) {
            for otherID in pendingNames.compactMap(AccountID.init) where otherID != excludedID {
                if let record = try? journal(otherID) {
                    for data in [record.before, record.target].compactMap({ $0 }) {
                        if let other = try? AccountConfig.decode(data) {
                            existingOthers.append(other.displayName)
                        }
                    }
                }
            }
        }
        if let error = Self.renameDisplayNameError(typed: normalized, existingOthers: existingOthers) {
            throw error
        }
        return normalized
    }

    func validateNewDisplayName(_ rawDisplayName: String) throws -> String {
        try accountLock.withLock {
            try validateDisplayNameLocked(rawDisplayName, excluding: nil)
        }
    }

    /// Updates only `displayName`, keeping the account ID, directory, network lock, credentials and
    /// CLI commands unchanged. Rejects blank/duplicate names, stale snapshots and conflicting operations.
    @discardableResult
    func rename(_ expected: AccountConfig, to rawDisplayName: String, owner: AccountTxn.Permit? = nil) throws -> AccountConfig {
        try accountLock.withLock {
            let id = expected.id
            try requireOwner(id, owner)
            try ensureLayout()
            guard !legacyPending(id) else { throw StoreError.legacyOperationPending }
            guard !transactionPending(id) else { throw StoreError.transactionPending(id) }
            guard try !isDefinitelyAbsent(paths.accountDir(id)),
                  try !isDefinitelyAbsent(paths.configFile(id)) else { throw StoreError.notFound(id) }
            let names = try FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)
            let aliases = caseAliases(in: names)
            guard aliases[id] == nil else { throw StoreError.transactionPending(id) }
            let current = try readConfig(id, healLock: true)
            guard current.generation == expected.generation,
                  try current.encoded() == expected.encoded() else {
                throw StoreError.staleConfig(id)
            }
            let normalized = try validateDisplayNameLocked(rawDisplayName, excluding: id)
            if current.displayName == normalized { return current }
            var updated = current
            updated.displayName = normalized
            return try saveConfig(updated, requireExisting: true)
        }
    }

    private func saveConfig(_ config: AccountConfig, requireExisting: Bool) throws -> AccountConfig {
        try ensureLayout()
        let id = config.id
        guard !legacyPending(id) else { throw StoreError.legacyOperationPending }
        guard !transactionPending(id) else { throw StoreError.transactionPending(id) }
        if config.network == .fixedNode && config.proxy == nil { throw StoreError.missingNode }
        if config.network != .fixedNode && isFixedNodeLocked(config.id) {
            throw StoreError.lockViolation(config.id, config.network)
        }
        var next = config
        let exists = try !isDefinitelyAbsent(paths.configFile(id))
        if requireExisting, !exists { throw StoreError.staleConfig(id) }
        if exists {
            let current = try readConfig(id, healLock: true)
            guard NetworkMode.canTransition(from: current.network, to: config.network) else {
                throw StoreError.illegalTransition(from: current.network, to: config.network)
            }
            if current.network != .fixedNode, config.network == .fixedNode { throw StoreError.bindingRequired }
            guard current.generation == config.generation else { throw StoreError.staleConfig(id) }
            guard current.baseDiskID == config.baseDiskID,
                  current.effectiveBaseDiskID == config.effectiveBaseDiskID else { throw StoreError.staleConfig(id) }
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

    /// False once quit has revoked every write permit (`closeAccountWrites`).
    var accountWritesOpen: Bool { accountLock.withLock { writesOpen } }

    private func requireWritesOpen() throws {
        if !writesOpen { throw StoreError.quitting }
    }

    func state(of id: AccountID, owner: AccountTxn.Permit? = nil) -> AccountTxn.State {
        accountLock.withLock {
            if legacyPending(id) { return .blocked(nil) }
            if let replay = recovering[id] { return .recovering(replay) }
            let permit = owners[id]
            if let permit, permit != owner { return .operating(permit) }
            if transactionPending(id) {
                let record = try? journal(id)
                return .blocked(record?.kind)
            }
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
            throw RuntimeError("环境操作记录目录类型或权限异常")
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
        guard regularFile(file) else { throw RuntimeError("无法读取环境操作记录") }
        let record = try JSONDecoder().decode(AccountTxn.Journal.self, from: Data(contentsOf: file))
        guard record.version == 1 else { throw StoreError.transactionPending(record.account) }
        return record
    }

    private func beginJournal(_ kind: AccountTxn.Kind, id: AccountID, owner: AccountTxn.Permit?,
                              before: AccountConfig?, target: AccountConfig?, hadEFI: Bool? = nil,
                              credential: UUID? = nil, pluginInstance: UUID? = nil) throws -> AccountTxn.Journal {
        try ensureLayout()
        try requireOwner(id, owner, kind: kind)
        guard !legacyPending(id) else { throw StoreError.legacyOperationPending }
        guard !transactionPending(id) else { throw StoreError.transactionPending(id) }
        let nonce = owner?.id ?? UUID()
        let credential = kind == .bind || (target?.network == .fixedNode && target?.proxy?.isPendingBinding != true && kind == .create) ? nonce : credential
        let record = AccountTxn.Journal(account: id, id: nonce, kind: kind, before: try before?.encoded(),
                                        target: try target?.encoded(), artifacts: .init(hadEFI: hadEFI, credential: credential,
                                                                                       pluginInstance: pluginInstance))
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
        legacyPending(in: paths.accountDir(id))
    }

    private func legacyPending(in directory: URL) -> Bool {
        [".fixed-node-binding.json", ".reset-new", ".reset-old"].contains {
            (try? isDefinitelyAbsent(directory.appendingPathComponent($0))) != true
        }
    }

    enum BindingCheckpoint: CaseIterable {
        case intentWritten, secretWritten, readyWritten, lockWritten, configWritten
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
        legacyPending(id) || (transactionPending(id) && (try? journal(id).kind) == .bind)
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

    /// Only call after a stopped NAT guest's binding commits, or during startup recovery.
    func cleanupStaleNATMarker(_ id: AccountID) {
        guard DataLayout.check(paths.root) == nil else {
            NSLog("cchouse: account \(id.rawValue) nat-marker cleanup refused by data layout")
            return
        }
        guard !legacyPending(id) else { return }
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
        accountLock.withLock {
            let stateFile = paths.stateFile
            let data: Data
            do {
                data = try Data(contentsOf: stateFile)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                return GlobalState()
            } catch let error as POSIXError where error.code == .ENOENT {
                return GlobalState()
            } catch {
                NSLog("cchouse: failed to read state.json (\(error.localizedDescription)); using defaults")
                return GlobalState()
            }
            do {
                return try JSONDecoder().decode(GlobalState.self, from: data)
            } catch {
                preserveCorruptStateLocked(stateFile)
                return GlobalState()
            }
        }
    }

    private func preserveCorruptStateLocked(_ stateFile: URL) {
        let fm = FileManager.default
        guard DataLayout.check(paths.root) == nil,
              fm.fileExists(atPath: DataLayout.marker(in: paths.root).path) else { return }
        let baseBackup = paths.root.appendingPathComponent("state.json.corrupt")
        let backupURL: URL
        if !fm.fileExists(atPath: baseBackup.path) {
            backupURL = baseBackup
        } else {
            let stamp = Int(Date().timeIntervalSince1970)
            backupURL = paths.root.appendingPathComponent("state.json.corrupt-\(stamp)-\(UUID().uuidString.prefix(6))")
        }
        if Darwin.rename(stateFile.path, backupURL.path) == 0 {
            var st = stat()
            if lstat(backupURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                _ = chmod(backupURL.path, 0o600)
            }
            lastStateCorruptionBackup = backupURL
            NSLog("cchouse: corrupt state.json preserved at \(backupURL.lastPathComponent); falling back to default state")
        } else {
            NSLog("cchouse: corrupt state.json could not be archived (errno \(errno)); falling back to default state")
        }
    }

    /// Best-effort for UI state (selection, window); a refusal is already reported via onLayoutRefusal.
    func saveState(_ s: GlobalState) { try? writeState(s) }

    /// Writes state.json or throws (callers whose result is reported, e.g. `cch use`, must not claim success).
    func writeState(_ s: GlobalState) throws {
        try accountLock.withLock {
            try requireWritesOpen()
            try ensureLayout()
            let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileOps.writeAtomically(try e.encode(s), to: paths.stateFile, mode: 0o600)
        }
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
    /// `node`/`secret` are required for `fixed_node` unless `allowPendingFixedNode` is true (used by backup
    /// restore when the user chose not to carry proxy credentials), and must be nil otherwise.
    func create(id: AccountID, displayName: String, network: NetworkMode = .fixedNode,
                node: NodeSpec?, secret: ProxySecret?, probe: AccountConfig.Probe?,
                cpus: Int = VMResourcePlan.standardCPUs, memoryMiB: Int = VMResourcePlan.standardMemoryMiB,
                clipboardSync: Bool = true, samePath: Bool = false,
                allowPendingFixedNode: Bool = false,
                markRestorePending: Bool = false,
                restoredFolderNames: [String] = []) throws -> AccountConfig {
        try ensureLayout()
        try verifyLocalBaseForClone()
        return try accountLock.withLock { try baseLock.withLock {
            try ensureLayout()
            let normalizedDisplayName = try validateDisplayNameLocked(displayName, excluding: nil)
            let proxy: AccountConfig.Proxy?
            switch (network, node, secret) {
            case (.fixedNode, let n?, let s?):
                proxy = Self.proxyBlock(id: id, node: n, secret: s)
            case (.fixedNode, nil, nil) where allowPendingFixedNode:
                proxy = AccountConfig.Proxy.pendingBinding(for: id)
            case (.fixedNode, _, _):
                throw StoreError.missingNode
            default:
                proxy = nil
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
                if network != .fixedNode || secret == nil { try secrets.delete(id) }
            }
            let config = AccountConfig(
                id: id, displayName: normalizedDisplayName,
                macAddress: VZMACAddress.randomLocallyAdministered().string,
                cpus: cpus, memoryMiB: memoryMiB,
                network: network, proxy: proxy,
                lastProbe: (network == .fixedNode && secret != nil) ? probe : nil, sharedFolders: [],
                clipboardSync: clipboardSync, samePath: samePath, createdAt: Date(),
                machineIdB64: VZGenericMachineIdentifier().dataRepresentation.base64EncodedString(),
                baseVersion: base.version, baseDiskSHA256: base.disk.sha256, baseDiskID: base.diskID)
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
                try DesktopAppRegistration.recordFreshClone(in: dir, root: paths.root)
                if network == .fixedNode {
                    if let secret {
                        try secrets.stageReplacement(secret, for: id, transaction: record.id)
                        diskCheckpoint("create.credentialStaged")
                        try secrets.promoteReplacement(id, transaction: record.id)
                        diskCheckpoint("create.secret")
                    }
                    try FileOps.writeAtomically(Data("fixed_node\n".utf8), to: dir.appendingPathComponent(".fixed-node-locked"), mode: 0o600)
                    diskCheckpoint("create.lock")
                }
                if markRestorePending {
                    try FileOps.writeAtomically(Data("pending\n".utf8), to: dir.appendingPathComponent(Self.restorePendingFileName), mode: 0o600)
                }
                if !restoredFolderNames.isEmpty {
                    let namesData = try JSONEncoder().encode(restoredFolderNames)
                    try FileOps.writeAtomically(namesData, to: dir.appendingPathComponent(Self.restoredFoldersFileName), mode: 0o600)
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
                guard isFixedNodeLocked(id) else { throw StoreError.missingNode }
                if current.proxy?.isPendingBinding == true {
                    guard record.artifacts.credential == nil else { throw StoreError.transactionPending(id) }
                } else {
                    guard let identity = record.artifacts.credential,
                          try secrets.credentialID(id, assigningIfMissing: false) == identity else { throw StoreError.missingNode }
                }
            }
            result = current
        }
        try retireTxn(record)
        return result
    }

    // MARK: - Backup & Restore Markers / Staging

    static let restorePendingFileName = ".restore-pending"
    static let restoredFoldersFileName = ".restored-folders.json"
    static let backupStagingPrefix = "backup-stage-"
    static let backupLinkUploadPrefix = "backup-link-up-"

    func restorePendingFile(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent(Self.restorePendingFileName)
    }

    func restoredFoldersFile(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent(Self.restoredFoldersFileName)
    }

    func isRestorePending(_ id: AccountID) -> Bool {
        FileManager.default.fileExists(atPath: restorePendingFile(id).path)
    }

    func clearRestorePending(_ id: AccountID) throws {
        try accountLock.withLock {
            try ensureLayout()
            try requireWritesOpen()
            let url = restorePendingFile(id)
            if unlink(url.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    func restoredFolderNames(_ id: AccountID) -> [String] {
        let url = restoredFoldersFile(id)
        guard regularFile(url), let data = try? Data(contentsOf: url),
              let names = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return names
    }

    func clearRestoredFolderNames(_ id: AccountID) {
        let url = restoredFoldersFile(id)
        guard DataLayout.check(paths.root) == nil else { return }
        _ = unlink(url.path)
    }

    func prepareBackupStaging(prefix: String, opID: UUID) throws -> URL {
        try ensureLayout()
        try requireWritesOpen()
        var url = paths.runDir.appendingPathComponent("\(Self.backupStagingPrefix)\(prefix)-\(opID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? url.setResourceValues(rv)
        return url
    }

    // MARK: - Backup Link Secret Store (lock + layout + write gate + instance match)

    func readBackupLinkRecord(for id: AccountID, expectedMachineIDB64: String) -> BackupLinkReadResult {
        accountLock.withLock {
            BackupLinkStore(paths: paths).read(id, expectedMachineIDB64: expectedMachineIDB64)
        }
    }

    func loadBackupLinkRecord(for id: AccountID, expectedMachineIDB64: String) -> BackupLinkRecord? {
        if case .loaded(let rec) = readBackupLinkRecord(for: id, expectedMachineIDB64: expectedMachineIDB64) {
            return rec
        }
        return nil
    }

    func saveBackupLinkRecord(_ record: BackupLinkRecord, for id: AccountID) throws {
        try accountLock.withLock {
            try ensureLayout()
            try requireWritesOpen()
            let current = try readConfig(id)
            guard current.machineIdB64 == record.accountMachineIDB64 else {
                throw StoreError.staleConfig(id)
            }
            try BackupLinkStore(paths: paths).writeRaw(record, for: id)
        }
    }

    func deleteBackupLinkRecord(for id: AccountID, expectedMachineIDB64: String) throws {
        try accountLock.withLock {
            try ensureLayout()
            try requireWritesOpen()
            try BackupLinkStore(paths: paths).deleteIfMatches(id, machineIdB64: expectedMachineIDB64)
        }
    }

    /// Host-private upload staging directory (0700, never mounted into guest VMs).
    func prepareBackupLinkUploadDir(opID: UUID) throws -> URL {
        try ensureLayout()
        try requireWritesOpen()
        var url = paths.runDir.appendingPathComponent("\(Self.backupLinkUploadPrefix)\(opID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? url.setResourceValues(rv)
        return url
    }

    func cleanBackupStaging() {
        guard DataLayout.check(paths.root) == nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.runDir.path) else {
            return
        }
        for name in names where name.hasPrefix(Self.backupStagingPrefix) || name.hasPrefix(Self.backupLinkUploadPrefix) {
            try? FileManager.default.removeItem(at: paths.runDir.appendingPathComponent(name, isDirectory: true))
        }
        BackupLinkDownloadStore(paths: paths).cleanOnStartup()
        BackupLinkStore(paths: paths).sweepExpired()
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

    enum ResetCheckpoint { case beforeConfig, afterConfig, afterDisk }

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

    private func updatedMediaConfig(_ config: AccountConfig, base: BaseManifest) throws -> AccountConfig {
        var target = try nextGeneration(config)
        target.baseVersion = base.version
        target.baseDiskSHA256 = base.disk.sha256
        target.baseDiskID = base.diskID
        target.effectiveBaseDiskID = nil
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
        try replaceWithClone(directory.appendingPathComponent("disk.raw"), at: paths.disk(id), journal: directory)
        diskCheckpoint("reset.installDisk")
        try checkpoint(.afterDisk)
        try replaceWithClone(directory.appendingPathComponent("efi.nvram"), at: paths.efi(id), journal: directory)
        diskCheckpoint("reset.installEFI")
        // A pre-existing malformed registration remains intact. Its old disk identity
        // cannot authorize Desktop or an online export against the replacement disk.
        let accountDirectory = paths.accountDir(id)
        do {
            let previous = try DesktopAppRegistration.read(in: accountDirectory, root: paths.root)
            try DesktopAppRegistration.recordFreshClone(in: accountDirectory, root: paths.root,
                                                        accountInstance: previous?.accountInstance ?? UUID())
        } catch {
            // Desktop registration is an optional domain. The reset journal still settles its media.
        }
        // A fresh base disk supersedes any incomplete restore markers from the old disk.
        for marker in [restorePendingFile(id), restoredFoldersFile(id)] {
            if unlink(marker.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return try finishMedia(record, config: target, committed: true)
    }

    private func replaceWithClone(_ original: URL, at destination: URL, journal: URL) throws {
        try requireWritesOpen()
        let scratch = journal.appendingPathComponent("replacement.tmp")
        if (try? FileManager.default.removeItem(at: scratch)) != nil { diskCheckpoint("journal.clearReplacement") }
        try FileOps.clone(original, to: scratch)
        diskCheckpoint("journal.cloneReplacement." + original.lastPathComponent)
        guard chmod(scratch.path, 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        diskCheckpoint("journal.replacementMode")
        guard Darwin.rename(scratch.path, destination.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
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

    func recoveryLocation(for id: AccountID) -> URL {
        if !legacyPending(id), let record = try? journal(id), record.kind == .reset {
            if record.phase == .cleanup {
                if let directory = verifiedCleanupLocation(record) { return directory }
            } else if let directory = try? verifiedRecovery(record),
                      privateRegularFile(directory.appendingPathComponent("old-disk.raw")) {
                return directory
            }
        }
        let account = paths.accountDir(id)
        return (try? requirePrivateDirectory(account, allowGroupAndOther: true)) != nil ? account : paths.accountsDir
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

    struct Recovery {
        var bindingRecovered: [AccountID] = []
        var bindingFailed: [(AccountID, Error)] = []
        var resetRecovered: [AccountID] = []
        var resetFailed: [(AccountID, Error)] = []
        var failed: [(AccountID, Error)] = []
        var cleanupFailures: [Error] = []
    }

    func recoverInterruptedTransactions() -> Recovery {
        guard DataLayout.check(paths.root) == nil else { return Recovery() }
        let lease = try? PluginArtifactStore(paths: paths).tryLibraryLock()
        defer { withExtendedLifetime(lease) {} }
        return accountLock.withLock { recoverAtLaunch(pluginLockHeld: lease != nil) }
    }

    private func recoverAtLaunch(pluginLockHeld: Bool) -> Recovery {
        var out = Recovery()
        guard writesOpen, DataLayout.check(paths.root) == nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path) else { return out }
        let aliases = caseAliases(in: names)
        recoverTransactions(aliases: aliases, pluginLockHeld: pluginLockHeld, report: &out)
        // Re-enumerate after replay: published and removed account directories may have changed.
        let currentNames = (try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)) ?? names
        recoverAccountDirectories(currentNames, aliases: aliases, failures: &out.cleanupFailures)
        for id in currentNames.compactMap(AccountID.init) where aliases[id] == nil && owners[id] == nil {
            guard !legacyPending(id), !transactionPending(id) else { continue }
            if let data = try? Data(contentsOf: paths.configFile(id)),
               let config = try? AccountConfig.decode(data), config.id == id, config.network != .hostDirect {
                cleanupStaleNATMarker(id)
            }
            do { try recoverOrphanBackups(id) }
            catch { out.cleanupFailures.append(error) }
        }
        return out
    }

    private func recoverTransactions(aliases: [AccountID: [AccountAlias]], pluginLockHeld: Bool, report: inout Recovery) {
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
                    guard record.artifacts.pluginInstance == nil || pluginLockHeld else { throw PluginStoreError.pluginBusy }
                    _ = try settleRecorded(record)
                    switch record.kind {
                    case .bind: report.bindingRecovered.append(id)
                    case .reset: report.resetRecovered.append(id)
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
                    guard record.artifacts.pluginInstance == nil || pluginLockHeld else { throw PluginStoreError.pluginBusy }
                    guard owners[record.account] == nil, !legacyPending(record.account),
                          !transactionPending(record.account) else { continue }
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
            // A VM whose stop was never confirmed may still write this disk; never swap it back.
            guard !MediaOccupancy.shared.occupies(paths.accountDir(id)) else { throw StoreError.mediaInUse(id) }
            try ensureLayout()
            guard transactionPending(id) else { return nil }
            let record = try journal(id)
            guard record.id == owner.id, record.kind == owner.kind else { throw StoreError.transactionPending(id) }
            return try settleRecorded(record)
        }
    }

    private func settleRecorded(_ record: AccountTxn.Journal) throws -> AccountConfig? {
        guard !legacyPending(record.account) else { throw StoreError.legacyOperationPending }
        recovering[record.account] = record.id
        defer { recovering[record.account] = nil }
        switch record.kind {
        case .bind: return try settleBinding(record)
        case .reset: return try settleReset(record)
        case .create: return try settleCreate(record)
        case .delete: return try settleDelete(record)
        case .desktopApps: return try settleUpgrade(record)
        case .restart, .exportBackup, .restore, .configurePlugin: throw StoreError.transactionPending(record.account)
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
            do { try cleanAbandonedSecretWrites(files, aliases: aliases) }
            catch { failures.append(error) }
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

    /// The generic SecretStore sweep filters replacements only. Startup must also preserve
    /// atomic-write scratch files when their account directory is quarantined.
    private func cleanAbandonedSecretWrites(_ files: FileSecretStore, aliases: [AccountID: [AccountAlias]]) throws {
        guard try !isDefinitelyAbsent(files.directory) else { return }
        for name in try FileManager.default.contentsOfDirectory(atPath: files.directory.path) {
            guard let id = abandonedSecretWriteOwner(name), !legacyPending(id),
                  !(aliases[id] ?? []).contains(where: { !$0.verifiedOwner || legacyPending(in: $0.directory) }) else { continue }
            if name.hasSuffix(".replacement") {
                guard !transactionPending(id) else { continue }
                try files.discardReplacement(id)
            } else if unlink(files.directory.appendingPathComponent(name).path) != 0, errno != ENOENT {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            diskCheckpoint("recovery.secretScratch")
        }
    }

    private func abandonedSecretWriteOwner(_ name: String) -> AccountID? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.first == "" else { return nil }
        if parts.count == 3, parts[2] == "replacement" { return AccountID(String(parts[1])) }
        guard parts.count >= 6, parts.last == "tmp",
              Int32(parts[parts.count - 3]) != nil, UInt32(parts[parts.count - 2]) != nil else { return nil }
        if parts.count == 6, parts[2] == "json" { return AccountID(String(parts[1])) }
        if parts.count == 7, parts[1] == "", parts[3] == "replacement" { return AccountID(String(parts[2])) }
        return nil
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

    enum PluginSettingsDiagnosis: Equatable {
        case readable
        case permissionDenied
        /// Damaged, and a remaining credential may belong to another instance. Nothing may change.
        case unprovable
        case repairable(PluginSettingsRepair)
    }

    /// The exact damaged bytes a person confirmed, and the instance the repaired file will name.
    struct PluginSettingsRepair: Equatable {
        let account: AccountID
        let damaged: Data
        let instance: UUID?
    }

    func diagnosePluginSettings(_ id: AccountID) -> PluginSettingsDiagnosis {
        accountLock.withLock { pluginSettingsDiagnosis(id) }
    }

    /// A damaged file belongs to this account only when every credential under this ID is readable
    /// and names either the file's claimed instance or the instance of an outstanding deletion of
    /// a same-named account. The replacement keeps that claim, so each deletion sweeps only its own.
    private func pluginSettingsDiagnosis(_ id: AccountID) -> PluginSettingsDiagnosis {
        switch AccountPluginSettings.inspect(id, in: paths) {
        case .missing, .available: return .readable
        case .permissionDenied: return .permissionDenied
        case .corrupt(nil): return .unprovable
        case .corrupt(let damaged?):
            guard let aliases = try? accountAliases(), aliases[id] == nil, !legacyPending(id), !transactionPending(id),
                  let records = try? deletionRecords(),
                  let found = try? PluginSecrets(paths: paths).instances(id) else { return .unprovable }
            let deleting = Set(records.filter { $0.account == id }.compactMap(\.artifacts.pluginInstance))
            let claimed = AccountPluginSettings.claimedInstance(in: damaged)
            if let claimed, deleting.contains(claimed) { return .unprovable }
            guard found.subtracting(deleting).isSubset(of: claimed.map { [$0] } ?? []) else { return .unprovable }
            return .repairable(.init(account: id, damaged: damaged, instance: claimed))
        }
    }

    /// Runs only for the diagnosis a person confirmed. The damaged bytes stay beside the new file,
    /// every extension is disabled, and no credential, port or host setting is touched.
    func repairPluginSettings(_ repair: PluginSettingsRepair, owner: AccountTxn.Permit? = nil,
                              libraryLease: PluginArtifactStore.LibraryLease? = nil) throws {
        try ensureLayout()
        let lease = try libraryLease ?? PluginArtifactStore(paths: paths).tryLibraryLock()
        defer { withExtendedLifetime(lease) {} }
        try accountLock.withLock {
            let id = repair.account
            try requireOwner(id, owner)
            guard pluginSettingsDiagnosis(id) == .repairable(repair) else { throw PluginSettingsFault.changed }
            try AccountPluginSettings.preserveDamaged(repair.damaged, account: id, in: paths)
            diskCheckpoint("pluginSettings.preserved")
            try requireWritesOpen()
            try AccountPluginSettings(accountInstanceUUID: repair.instance ?? UUID()).write(id, in: paths)
            diskCheckpoint("pluginSettings.repaired")
        }
    }

    func delete(_ id: AccountID, owner: AccountTxn.Permit? = nil, libraryLease: PluginArtifactStore.LibraryLease? = nil) throws {
        try ensureLayout()
        let lease = try libraryLease ?? PluginArtifactStore(paths: paths).tryLibraryLock()
        defer { withExtendedLifetime(lease) {} }
        try accountLock.withLock {
            try requireOwner(id, owner, kind: .delete)
            try ensureLayout()
            let current = try load(id)
            let pluginInstance: UUID?
            switch AccountPluginSettings.read(id, in: paths) {
            case .available(let config): pluginInstance = config.accountInstanceUUID
            case .missing: pluginInstance = nil
            case .unreadable:
                // Never delete as if the file were missing: its credentials would lose their owner.
                switch pluginSettingsDiagnosis(id) {
                case .permissionDenied: throw PluginSettingsFault.permissionDenied
                case .repairable: throw PluginSettingsFault.repairRequired
                case .unprovable, .readable: throw PluginSettingsFault.unprovable
                }
            }
            let credential = try secrets.credentialID(id, assigningIfMissing: true)
            if credential != nil { diskCheckpoint("delete.credentialIdentity") }
            let record = try beginJournal(.delete, id: id, owner: owner, before: current, target: nil,
                                          credential: credential, pluginInstance: pluginInstance)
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
        if let instance = record.artifacts.pluginInstance {
            guard aliases[id] == nil else { throw StoreError.transactionPending(id) }
            switch AccountPluginSettings.read(id, in: paths) {
            case .missing:
                try PluginSecrets(paths: paths).sweep(id) { $0.accountInstanceUUID == instance }
            case .available(let settings) where settings.accountInstanceUUID != instance:
                try PluginSecrets(paths: paths).sweep(id) { $0.accountInstanceUUID == instance }
            case .available, .unreadable:
                throw StoreError.transactionPending(id)
            }
            diskCheckpoint("delete.pluginSecrets")
        }
        if aliases[id] == nil, try isDefinitelyAbsent(paths.accountDir(id)) {
            try BackupLinkStore(paths: paths).deleteIfMatches(id, machineIdB64: before.machineIdB64)
            _ = HostPluginActivation.automaticRestore {
                try hostActivation.unuse {
                    $0.account == id && (record.artifacts.pluginInstance == nil || $0.accountInstanceUUID == record.artifacts.pluginInstance)
                }
            }
        }
        try requireWritesOpen()
        if try !isDefinitelyAbsent(stage) { try FileManager.default.removeItem(at: stage) }
        diskCheckpoint("delete.directory")
        // Keep only the receipt when the remaining secret's owner cannot be proved.
        if unresolvedSecret { throw StoreError.transactionPending(id) }
        try retireTxn(record)
        return nil
    }

    func pluginAccountIDs() throws -> [AccountID] {
        try accountLock.withLock {
            let names = try FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)
            return Set(names.compactMap(AccountID.init)).union(caseAliases(in: names).keys).sorted()
        }
    }

    /// Also used for accounts with no runtime (including accounts blocked by config recovery).
    /// Caller holds the library lock and has either a runtime permit or confirmed no live VM.
    func cleanUninstalledPlugin(_ plugin: String, account id: AccountID, owner: AccountTxn.Permit?) throws -> Bool {
        try accountLock.withLock {
            try requireOwner(id, owner, kind: .configurePlugin)
            guard try accountAliases()[id] == nil else { return false }
            let secrets = PluginSecrets(paths: paths)
            switch AccountPluginSettings.read(id, in: paths) {
            case .unreadable: return false
            case .missing: try secrets.uninstall(id, plugin: plugin)
            case .available(var settings):
                try secrets.uninstall(id, plugin: plugin)
                if settings.plugins.removeValue(forKey: plugin) != nil { try settings.write(id, in: paths) }
            }
            return true
        }
    }

    func sweepOrphanPluginCredentials() throws {
        try accountLock.withLock {
            try requireWritesOpen()
            let secrets = PluginSecrets(paths: paths)
            let aliases = try accountAliases()
            let outstanding = Set(try deletionRecords().map(\.account))
            for id in try secrets.accountIDs() where aliases[id] == nil && owners[id] == nil {
                if try isDefinitelyAbsent(paths.accountDir(id)), outstanding.contains(id) { continue }
                switch AccountPluginSettings.read(id, in: paths) {
                case .unreadable: continue
                case .missing: try secrets.sweep(id) { _ in true }
                case .available(let settings): try secrets.sweep(id) { $0.accountInstanceUUID != settings.accountInstanceUUID }
                }
            }
        }
    }
}

// MARK: Offline system upgrade

extension AccountConfig {
    func needsSystemUpgrade(to target: String) -> Bool {
        // The first supported release recorded a source digest, but no disk ID.
        baseVersion == "13.20261204.1" && baseDiskSHA256.map(PluginRules.validDigest) == true
            && effectiveBaseDiskID == nil && PluginRules.validDigest(target)
    }
}

extension AccountStore {
    /// The same exclusive permit covers the backup, maintenance boot and settlement.
    /// Nothing may boot the writable disk until the prepared journal is durable.
    @discardableResult
    func beginUpgrade(_ permit: AccountTxn.Permit, target: String) throws -> URL {
        try accountLock.withLock {
            let id = permit.account
            let before = try load(id)
            guard before.needsSystemUpgrade(to: target), !isRestorePending(id),
                  !before.machineIdB64.isEmpty else { throw StoreError.staleConfig(id) }
            let disk = try DesktopDiskIdentity(disk: paths.disk(id))
            let registration = try DesktopAppRegistration.read(in: paths.accountDir(id), root: paths.root)
            guard registration?.pending == nil, registration == nil || registration?.disk == disk else {
                throw DesktopAppError.busy
            }
            var after = try nextGeneration(before)
            after.effectiveBaseDiskID = target
            var record = try beginJournal(.desktopApps, id: id, owner: permit, before: before, target: after)
            let directory = journalDirectory(record)
            let backup = directory.appendingPathComponent("backup.raw")
            try clonePrivate(paths.disk(id), to: backup)
            record.upgrade = try .init(original: disk, backup: DesktopDiskIdentity(disk: backup), registration: registration)
            try mark(.prepared, in: &record)
            return directory
        }
    }

    func upgradeConfig(_ permit: AccountTxn.Permit) throws -> AccountConfig {
        try accountLock.withLock {
            let id = permit.account
            try requireOwner(id, permit, kind: .desktopApps)
            let record = try journal(id)
            guard record.id == permit.id, record.kind == .desktopApps, record.phase == .prepared,
                  let media = record.upgrade, try readConfig(id) == snapshot(record.before, id: id),
                  try DesktopDiskIdentity(disk: paths.disk(id)) == media.original,
                  try DesktopDiskIdentity(disk: journalDirectory(record).appendingPathComponent("backup.raw")) == media.backup,
                  try DesktopAppRegistration.read(in: paths.accountDir(id), root: paths.root) == media.registration
            else { throw StoreError.transactionPending(id) }
            return try snapshot(record.before, id: id)
        }
    }

    /// Only after the guest verification marker AND a normal VZ shutdown. A crash
    /// after this atomic write leaves cleanup only, even with phase still prepared.
    func commitUpgrade(_ permit: AccountTxn.Permit, target: String) throws {
        try accountLock.withLock {
            try ensureLayout()
            let before = try upgradeConfig(permit)
            var after = try nextGeneration(before)
            after.effectiveBaseDiskID = target
            guard before.needsSystemUpgrade(to: target),
                  try snapshot(journal(permit.account).target, id: permit.account) == after else {
                throw StoreError.staleConfig(permit.account)
            }
            try writeSnapshot(after)
        }
    }

    private func settleUpgrade(_ record: AccountTxn.Journal) throws -> AccountConfig {
        let id = record.account, config = try readConfig(id)
        let before = try snapshot(record.before, id: id), target = try snapshot(record.target, id: id)
        var expected = try nextGeneration(before)
        expected.effectiveBaseDiskID = target.effectiveBaseDiskID
        guard let digest = target.effectiveBaseDiskID, before.needsSystemUpgrade(to: digest), target == expected,
              config == before || config == target else { throw StoreError.staleConfig(id) }
        if record.phase == .preparing, record.upgrade == nil, config == before {
            // clonefile may have failed. Maintenance could not have started.
            try retireTxn(record)
            return config
        }
        guard record.phase == .prepared, let media = record.upgrade, media.original != media.backup,
              media.registration == nil || media.registration?.disk == media.original else {
            throw StoreError.transactionPending(id)
        }
        let disk = paths.disk(id), backup = journalDirectory(record).appendingPathComponent("backup.raw")
        let live = try DesktopDiskIdentity(disk: disk), saved = try DesktopDiskIdentity(disk: backup)
        let directory = paths.accountDir(id)
        let registration = try DesktopAppRegistration.read(in: directory, root: paths.root)
        let originalPair = live == media.original && saved == media.backup && registration == media.registration
        if config == target {
            guard originalPair else { throw StoreError.transactionPending(id) }
        } else {
            // Keep BOTH identities until the registration is durable. Replay can
            // distinguish an already swapped pair even after a second interruption.
            var rebound = media.registration
            rebound?.disk = media.backup
            if originalPair {
                try requireWritesOpen()
                guard renamex_np(disk.path, backup.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                diskCheckpoint("upgrade.swapped")
            }
            guard try DesktopDiskIdentity(disk: disk) == media.backup,
                  try DesktopDiskIdentity(disk: backup) == media.original,
                  registration == media.registration || registration == rebound else {
                throw StoreError.transactionPending(id)
            }
            if registration != rebound {
                try requireWritesOpen()
                try rebound?.write(in: directory, root: paths.root)
            }
        }
        try retireTxn(record)
        return config
    }
}
