import CCHCore
import Darwin
import Foundation

/// Owns the on-disk layout (storage-layout.md). All methods are synchronous file operations.
final class AccountStore {
    private let accountLock = NSRecursiveLock()
    let leases = AccountTxnLeases()

    func withAccountLock<T>(_ body: () throws -> T) rethrows -> T {
        try accountLock.withLock(body)
    }

    let paths: CCHPaths
    let hostActivation: PluginHostActivation
    @MainActor var pluginLibrary: PluginLibrary?
    @MainActor lazy var desktopCatalog = DesktopAppCatalog(paths: paths)
    // A verified base swap must not interleave with inspecting and cloning the installed image.
    let baseLock = NSLock()
    let baseVerification = BaseVerification()
    let convenienceRunLink: () -> URL
    /// Node secrets: `$CCHOUSE_HOME/secrets/` (0600 files); memory under tests.
    let secrets: SecretStore
    var availableBytes: (URL) -> UInt64? = HostDiskSpaceGuard.availableBytes
    var expandCloneDisk: (Int32, off_t) -> Int32 = ftruncate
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

    func readConfig(_ id: AccountID, healLock: Bool = false, checkLock: Bool = true) throws -> AccountConfig {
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
                guard !leases.writesClosed else { return }
                do { try writeFixedNodeLock(id) } catch { NSLog("cchouse: account \(id.rawValue) fixed_node lock not written: \(error)") }
            }
        }
        return config
    }

    func writeFixedNodeLock(_ id: AccountID) throws {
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

    func validateDisplayNameLocked(_ rawDisplayName: String, excluding excludedID: AccountID?) throws -> String {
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
                  current.effectiveBaseDiskID == config.effectiveBaseDiskID,
                  current.browserVersion == config.browserVersion else { throw StoreError.staleConfig(id) }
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

    struct AccountAlias {
        let directory: URL
        let verifiedOwner: Bool
    }

    /// Enumerate spellings even when APFS does not resolve them through the canonical path.
    /// Unknown ownership reserves the ID. Only a definite non-owner can be excluded from recovery.
    func caseAliases(in names: [String]) -> [AccountID: [AccountAlias]] {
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

    func accountAliases() throws -> [AccountID: [AccountAlias]] {
        caseAliases(in: try FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path))
    }

    /// Non-secret `proxy` block for config.json (the link itself lives only in secrets/<id>.json).
    static func proxyBlock(id: AccountID, node: NodeSpec, secret: ProxySecret) -> AccountConfig.Proxy {
        .init(mode: secret.isTwoHop ? "two_hop" : "single", proto: node.proto.rawValue,
              endpointLabel: node.preview, keychainRef: AccountConfig.keychainRef(for: id))
    }
}
