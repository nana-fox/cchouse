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
        case lockViolation(AccountID, NetworkMode), baseTooOld
        case idMismatch(dir: AccountID, config: AccountID)
        var description: String {
            switch self {
            case .idMismatch(let d, let c): return "accounts/\(d)/config.json 声明的账号是 \(c)：目录与配置不一致，已拒绝加载"
            case .lockViolation(let id, let m):
                return "账号 \(id) 已锁定为固定节点（零直连），但 config.json 被改成了 \(m.rawValue)：已拒绝加载/保存，请恢复为 fixed_node"
            case .baseTooOld: return "当前底包版本过旧，请先在 cchouse 偏好设置中更新系统底包以支持本机网络模式"
            case .illegalTransition(let a, let b): return "不允许从 \(a.rawValue) 切换到 \(b.rawValue)（固定节点为单向锁定）"
            case .missingNode: return "固定节点模式必须提供节点"
            case .baseMissing: return "未找到系统底包，请先在 cchouse 中获取系统底包（首页或偏好设置 → 系统底包）"
            case .exists(let id): return "账号 \(id) 已存在"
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

    /// Accounts that fail to load (unreadable config, one-way lock violated) are left out *and* reported.
    func loadAllReporting() -> (configs: [AccountConfig], failures: [(AccountID, Error)]) {
        let fm = FileManager.default
        guard DataLayout.check(paths.root) == nil,
              let names = try? fm.contentsOfDirectory(atPath: paths.accountsDir.path) else { return ([], []) }
        var configs: [AccountConfig] = [], failures: [(AccountID, Error)] = []
        for id in names.compactMap(AccountID.init) {
            do { configs.append(try load(id)) } catch {
                // config.json never holds secrets, so its load error is safe to log.
                NSLog("cchouse: account \(id.rawValue) not loaded: \(error)")
                failures.append((id, error))
            }
        }
        return (configs.sorted { $0.createdAt < $1.createdAt }, failures)
    }

    var baseCapabilities: Set<GuestCapability> { BaseManifest.capabilities(at: paths.baseManifest) }

    func isFixedNodeLocked(_ id: AccountID) -> Bool { FileManager.default.fileExists(atPath: paths.fixedNodeLock(id).path) }

    /// config.json is user-editable, so the one-way lock is *not* proven by it: a separate lock file,
    /// written whenever the account is saved as `fixed_node` and never removed (except by delete, or when
    /// the very save that created it fails), wins.
    func load(_ id: AccountID) throws -> AccountConfig {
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
        if let current = try? load(config.id), !NetworkMode.canTransition(from: current.network, to: config.network) {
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
                guestCapabilities: caps)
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
        config.sharedFolders = config.sharedFolders.map { $0.rooted(at: config.shareRoot) }
        try save(config)
        return config
    }

    func delete(_ id: AccountID) throws {
        try ensureLayout()
        secrets.delete(id)
        try FileManager.default.removeItem(at: paths.accountDir(id))
    }
}
