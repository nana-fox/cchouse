import CCHCore
import Darwin
import Foundation
import Virtualization

extension AccountStore {
    /// Caller holds accountLock. A VM whose stop was never confirmed may still write this disk.
    func requireMediaAvailable(_ id: AccountID) throws {
        guard !MediaOccupancy.shared.occupies(paths.accountDir(id)) else { throw StoreError.mediaInUse(id) }
    }

    // MARK: - Durable v1 journals

    var transactionsDir: URL { paths.accountsDir.appendingPathComponent(".txn", isDirectory: true) }

    func transactionDirectory(_ id: AccountID) -> URL {
        transactionsDir.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    func deletionDirectory(_ operation: UUID) -> URL {
        transactionsDir.appendingPathComponent(".deleting-\(operation.uuidString)", isDirectory: true)
    }

    func journalDirectory(_ record: AccountTxn.Journal) -> URL {
        record.kind == .delete ? deletionDirectory(record.id) : transactionDirectory(record.account)
    }

    func transactionPending(_ id: AccountID) -> Bool {
        do {
            if try isDefinitelyAbsent(transactionsDir) { return false }
            try requirePrivateDirectory(transactionsDir)
            return try !isDefinitelyAbsent(transactionDirectory(id))
        } catch { return true }
    }

    func journal(_ id: AccountID) throws -> AccountTxn.Journal {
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
        switch (record.version, record.browser) {
        case (1, nil): break
        case (2, .some(let update)) where record.kind == .desktopApps && update.supported: break
        default: throw StoreError.transactionPending(record.account)
        }
        return record
    }

    private func beginJournal(_ kind: AccountTxn.Kind, id: AccountID, owner: AccountTxn.Permit?,
                              before: AccountConfig?, target: AccountConfig?, hadEFI: Bool? = nil,
                              credential: UUID? = nil, pluginInstance: UUID? = nil,
                              browser: AccountTxn.BrowserUpdate? = nil) throws -> AccountTxn.Journal {
        try ensureLayout()
        try requireOwner(id, owner, kind: kind)
        guard !legacyPending(id) else { throw StoreError.legacyOperationPending }
        guard !transactionPending(id) else { throw StoreError.transactionPending(id) }
        if kind == .reset || kind == .desktopApps { try requireMediaAvailable(id) }
        let nonce = owner?.id ?? UUID()
        let credential = kind == .bind || (target?.network == .fixedNode && target?.proxy?.isPendingBinding != true && kind == .create) ? nonce : credential
        let artifacts = AccountTxn.Journal.Artifacts(hadEFI: hadEFI, credential: credential, pluginInstance: pluginInstance)
        let record = AccountTxn.Journal(version: browser == nil ? 1 : 2, account: id, id: nonce, kind: kind,
                                        before: try before?.encoded(), target: try target?.encoded(),
                                        artifacts: artifacts, browser: browser)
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

    func writeJournal(_ record: AccountTxn.Journal, in directory: URL) throws {
        try requireWritesOpen()
        try FileOps.writeAtomically(JSONEncoder().encode(record), to: directory.appendingPathComponent("op.json"), mode: 0o600)
    }

    func mark(_ phase: AccountTxn.Phase, in record: inout AccountTxn.Journal) throws {
        record.phase = phase
        try writeJournal(record, in: journalDirectory(record))
    }

    func retireTxn(_ record: AccountTxn.Journal) throws {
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

    func nextGeneration(_ config: AccountConfig) throws -> AccountConfig {
        let (generation, overflow) = config.generation.addingReportingOverflow(1)
        guard !overflow else { throw StoreError.staleConfig(config.id) }
        var next = config
        next.generation = generation
        return next
    }

    func snapshot(_ data: Data?, id: AccountID) throws -> AccountConfig {
        guard let data else { throw StoreError.transactionPending(id) }
        let config = try AccountConfig.decode(data)
        guard config.id == id else { throw StoreError.idMismatch(dir: id, config: config.id) }
        return config
    }

    func writeSnapshot(_ config: AccountConfig) throws {
        try requireWritesOpen()
        guard !isFixedNodeLocked(config.id) || config.network == .fixedNode else {
            throw StoreError.lockViolation(config.id, config.network)
        }
        try FileOps.writeAtomically(config.encoded(), to: paths.configFile(config.id), mode: 0o600)
    }

    // MARK: - Node binding and account creation

    enum BindingCheckpoint: CaseIterable {
        case intentWritten, secretWritten, readyWritten, lockWritten, configWritten
    }

    func bindingPending(_ id: AccountID) -> Bool {
        legacyPending(id) || (transactionPending(id) && (try? journal(id).kind) == .bind)
    }

    /// The intent contains only the two non-secret config records. The credential stays in SecretStore.
    /// No lock is written before the intent confirms its credential was stored.
    @discardableResult
    func bindFixedNode(_ target: AccountConfig, secret: ProxySecret, owner: AccountTxn.Permit? = nil,
                       checkpoint: (BindingCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        try withAccountLock {
            let id = target.id
            let current = try load(id)
            guard target.generation == current.generation, target.browserVersion == current.browserVersion else {
                throw StoreError.staleConfig(id)
            }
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
        try requireCloneSpace()
        try verifyLocalBaseForClone()
        return try withAccountLock { try baseLock.withLock {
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
            try requireCloneSpace()
            let base = try requireCloneBase()
            try requireVerifiedLocalBase()
            let fm = FileManager.default
            let destination = paths.accountDir(id)
            guard !takenAccountIDs.contains(id.rawValue) else { throw StoreError.exists(id) }
            try requireMediaAvailable(id)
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
                try cloneDisks(in: dir, base: base, operation: "create")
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
        try withAccountLock {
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
        withAccountLock {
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
        try withAccountLock {
            try ensureLayout()
            try requireWritesOpen()
            let current = try readConfig(id)
            guard current.machineIdB64 == record.accountMachineIDB64 else {
                throw StoreError.staleConfig(id)
            }
            try BackupLinkStore(paths: paths).writeRaw(record, for: id)
        }
    }

    /// Whether `snapshot` is still the stored record and belongs to the account that exists now, checked
    /// under one lock. Throws when either cannot be read.
    func isCurrentBackupLinkRecord(_ snapshot: BackupLinkRecord, for id: AccountID) throws -> Bool {
        try withAccountLock {
            try ensureLayout()
            switch BackupLinkStore(paths: paths).read(id) {
            case .missing: return false
            case .unreadable: throw POSIXError(.EIO)
            case .loaded(let current):
                guard current == snapshot else { return false }
                return try readConfig(id).machineIdB64 == snapshot.accountMachineIDB64
            }
        }
    }

    /// Clears `active` only while it is still `linkID` of the same account instance, checked and written
    /// under one lock. `activationPending` always survives; an unreadable record throws and stays intact.
    @discardableResult
    func clearRevokedBackupLink(_ linkID: String, for id: AccountID, expectedMachineIDB64: String) throws -> BackupLinkClearResult {
        try withAccountLock {
            try ensureLayout()
            try requireWritesOpen()
            let links = BackupLinkStore(paths: paths)
            var record: BackupLinkRecord
            switch links.read(id) {
            case .missing: return .missing
            case .unreadable: throw POSIXError(.EIO)
            case .loaded(let current): record = current
            }
            guard record.accountMachineIDB64 == expectedMachineIDB64 else { return .superseded }
            guard let active = record.active else { return .missing }
            guard active.linkID == linkID, try readConfig(id).machineIdB64 == expectedMachineIDB64 else { return .superseded }
            record.active = nil
            try links.writeRaw(record, for: id)
            return .cleared
        }
    }

    func deleteBackupLinkRecord(for id: AccountID, expectedMachineIDB64: String) throws {
        try withAccountLock {
            try ensureLayout()
            try requireWritesOpen()
            try BackupLinkStore(paths: paths).deleteIfMatches(id, machineIdB64: expectedMachineIDB64)
        }
    }

    /// Deletes one downloaded copy the user picked and confirmed.
    func deleteBackupLinkCopy(_ copy: BackupLinkDownloadStore.LocalCopy) throws {
        try ensureLayout()
        try requireWritesOpen()
        try BackupLinkDownloadStore(paths: paths).remove(copy)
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

    func renameExclusively(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func requireCloneSpace() throws {
        if let free = availableBytes(paths.accountsDir), free < HostDiskSpaceGuard.criticalBytes {
            throw RuntimeError(HostDiskSpaceGuard.cloneRefusal)
        }
    }

    // diskID identifies the provisioning inputs. The local disk and EFI hashes are
    // independently verified by requireVerifiedLocalBase before publication.
    static func shouldExpandFreshClone(_ base: BaseManifest) -> Bool {
        guard base.disk.sizeBytes == 12 << 30 else { return false }
        switch (base.version, base.diskID) {
        case ("13.20261215.1", "b888483b5cc4f9892a2f882e149191e74cc921a5b9e9d21a4929c1ce2495106f"),
             ("13.20261221.1", "05a029e7e12c55b6b8fb55da68fdd43c817ac1b857d1f4e4af3a8759ea4dfcb2"),
             ("13.20261221.1", AccountUpgrade.legacyDiskID),
             ("13.20261226.1", AccountUpgrade.december26DiskID):
            return true
        default: return false
        }
    }

    private func cloneDisks(in dir: URL, base: BaseManifest, operation: String) throws {
        let disk = dir.appendingPathComponent("disk.raw"), efi = dir.appendingPathComponent("efi.nvram")
        try FileOps.clone(paths.baseDisk, to: disk)
        let source = try ProvisioningMedia.fingerprint(disk)
        diskCheckpoint(operation + ".cloneDisk")
        chmod(disk.path, 0o600)
        diskCheckpoint(operation + ".diskMode")
        try FileOps.clone(paths.baseEFI, to: efi)
        try requireVerifiedLocalBase()
        diskCheckpoint(operation + ".cloneEFI")
        chmod(efi.path, 0o600)
        diskCheckpoint(operation + ".efiMode")
        guard Self.shouldExpandFreshClone(base) else { return }
        let fd = open(disk.path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let clone = try ProvisioningMedia.fingerprint(fd)
        guard clone.links == 1, clone.size == base.disk.sizeBytes,
              clone.device == source.device, clone.inode == source.inode,
              try clone == ProvisioningMedia.fingerprint(disk) else { throw ProvisioningError.invalidComponents }
        guard expandCloneDisk(fd, 24 << 30) == 0, fsync(fd) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // MARK: - Media reset and backup

    enum ResetCheckpoint { case beforeConfig, afterConfig, afterDisk }

    /// Clone into the journal, persist the config, then atomically replace each disk. Each immutable
    /// staged file and original backup survives until the journal itself is retired.
    @discardableResult
    func reset(_ id: AccountID, owner: AccountTxn.Permit? = nil,
               checkpoint: (ResetCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        try ensureLayout()
        try requireCloneSpace()
        try verifyLocalBaseForClone()
        return try withAccountLock { try baseLock.withLock {
            try ensureLayout()
            try requireCloneSpace()
            let base = try requireCloneBase()
            try requireVerifiedLocalBase()
            let original = try load(id)
            let target = try updatedMediaConfig(original, base: base)
            let hadEFI = try !isDefinitelyAbsent(paths.efi(id))
            var record = try beginJournal(.reset, id: id, owner: owner, before: original, target: target, hadEFI: hadEFI)
            let journal = transactionDirectory(id)
            diskCheckpoint("reset.directory")
            try backupMedia(record, disk: "old-disk.raw", efi: "old-efi.nvram", hadEFI: hadEFI)
            try cloneDisks(in: journal, base: base, operation: "reset")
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
        target.browserVersion = nil
        target.sharedFolders = target.sharedFolders.map { $0.rooted(at: target.shareRoot) }
        return target
    }

    func recoveryRoot(_ id: AccountID) -> URL {
        paths.accountDir(id).appendingPathComponent("recovery", isDirectory: true)
    }

    func recoveryDirectory(_ record: AccountTxn.Journal) -> URL {
        recoveryRoot(record.account).appendingPathComponent(record.id.uuidString, isDirectory: true)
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

    // MARK: - Deletion and plugin ownership

    func deletionOperation(_ name: String) -> UUID? {
        let prefix = ".deleting-"
        guard name.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(name.dropFirst(prefix.count)))
    }

    func deletionRecord(_ operation: UUID) throws -> AccountTxn.Journal {
        let record = try readJournal(in: deletionDirectory(operation))
        guard record.kind == .delete, record.id == operation else { throw StoreError.transactionPending(record.account) }
        return record
    }

    func deletionRecords() throws -> [AccountTxn.Journal] {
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
        withAccountLock { pluginSettingsDiagnosis(id) }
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
        try withAccountLock {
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
        try withAccountLock {
            try requireOwner(id, owner, kind: .delete)
            try ensureLayout()
            try requireMediaAvailable(id)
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

    func pluginAccountIDs() throws -> [AccountID] {
        try withAccountLock {
            let names = try FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)
            return Set(names.compactMap(AccountID.init)).union(caseAliases(in: names).keys).sorted()
        }
    }

    /// Also used for accounts with no runtime (including accounts blocked by config recovery).
    /// Caller holds the library lock and has either a runtime permit or confirmed no live VM.
    func cleanUninstalledPlugin(_ plugin: String, account id: AccountID, owner: AccountTxn.Permit?) throws -> Bool {
        try withAccountLock {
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
        try withAccountLock {
            try requireWritesOpen()
            let secrets = PluginSecrets(paths: paths)
            let aliases = try accountAliases()
            let outstanding = Set(try deletionRecords().map(\.account))
            for id in try secrets.accountIDs() where aliases[id] == nil && !leases.hasOwner(id) {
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
    /// Called with no live account VM, after recovery and again before ordinary boot.
    func prepareDesktopRegistration(_ id: AccountID) -> DesktopAppRegistration.Inspection {
        withAccountLock {
            do {
                try requireOwner(id, nil)
                try requireMediaAvailable(id)
                guard !transactionPending(id), !legacyPending(id) else { return .unreadable }
                try ensureLayout()
                return try DesktopAppRegistration.recordVolume(in: paths.accountDir(id), root: paths.root)
            } catch {
                NSLog("cchouse: desktop registration check failed")
                return .unreadable
            }
        }
    }

    func authorizeDesktop(_ grant: DesktopAppRegistration.Grant, owner: AccountTxn.Permit) throws {
        try withAccountLock {
            let id = owner.account, directory = paths.accountDir(id)
            func validate() throws {
                try requireOwner(id, owner, kind: .desktopApps)
                try requireMediaAvailable(id)
                try ensureLayout()
                guard !transactionPending(id), !legacyPending(id), !isRestorePending(id),
                      try DesktopAppRegistration.read(in: directory, root: paths.root) == grant.previous,
                      try DesktopDiskIdentity(disk: paths.disk(id)) == grant.current
                else { throw DesktopAppError.corruptState }
            }
            try validate()
            var fresh = DesktopAppRegistration(disk: grant.current, neverAdmitted: false,
                                               accountInstance: grant.previous.accountInstance)
            // Size the next boot and protect cached artifacts. Launch still requires guest agreement.
            fresh.apps = grant.previous.apps
            try fresh.write(in: directory, root: paths.root) {
                self.diskCheckpoint("desktop.beforeRename")
                try validate()
            }
            diskCheckpoint("desktop.committed")
            guard DesktopAppRegistration.inspect(in: directory, disk: paths.disk(id), root: paths.root) == .matched(fresh)
            else { throw DesktopAppError.corruptState }
        }
    }

    private func upgradedConfig(_ before: AccountConfig, plan: AccountTxn.UpgradePlan) throws -> AccountConfig {
        var after = try nextGeneration(before)
        switch plan {
        case .system(let target):
            guard before.needsSystemUpgrade(to: target) else { throw StoreError.staleConfig(before.id) }
            after.effectiveBaseDiskID = target
        case .browser(let update):
            // A missing hint is not evidence of the installed packages. The guest must
            // independently verify both packages against the exact source before writing.
            guard update.supported, before.browserVersion == nil || before.browserVersion == update.source else {
                throw StoreError.staleConfig(before.id)
            }
            after.browserVersion = update.target
        }
        return after
    }

    /// Maintenance, commit and crash recovery must agree on the only legal config change.
    func upgradeSnapshots(_ record: AccountTxn.Journal) throws
        -> (before: AccountConfig, target: AccountConfig, plan: AccountTxn.UpgradePlan) {
        let id = record.account
        let before = try snapshot(record.before, id: id), target = try snapshot(record.target, id: id)
        let plan: AccountTxn.UpgradePlan
        if let browser = record.browser {
            plan = .browser(browser)
        } else if let digest = target.effectiveBaseDiskID {
            plan = .system(digest)
        } else { throw StoreError.staleConfig(id) }
        guard try upgradedConfig(before, plan: plan) == target else { throw StoreError.staleConfig(id) }
        return (before, target, plan)
    }

    /// Only the holder of the stopped disk can reconcile the optional hint.
    func recordInstalledBrowser(_ version: String?, before: AccountConfig, disk: ProvisioningMedia.Fingerprint,
                                owner: AccountTxn.Permit) throws -> AccountConfig {
        try withAccountLock {
            let id = before.id
            try requireOwner(id, owner, kind: .desktopApps)
            try requireMediaAvailable(id)
            guard !isRestorePending(id), try load(id) == before,
                  try ProvisioningMedia.fingerprint(paths.disk(id)) == disk else { throw StoreError.staleConfig(id) }
            guard before.browserVersion != version else { return before }
            var next = try nextGeneration(before)
            next.browserVersion = version
            try writeSnapshot(next)
            return next
        }
    }

    /// Undo only this permit's temporary hint correction on explicit cancellation.
    /// The v2 journal must already have returned the exact pre-install snapshot.
    func cancelBrowserCorrection(_ original: AccountConfig, source: String, owner: AccountTxn.Permit) throws {
        try withAccountLock {
            let id = original.id
            try requireOwner(id, owner, kind: .desktopApps)
            try requireMediaAvailable(id)
            var expected = try nextGeneration(original)
            expected.browserVersion = source
            guard original.browserVersion != nil, original.browserVersion != source,
                  !isRestorePending(id), !transactionPending(id), try load(id) == expected else {
                throw StoreError.staleConfig(id)
            }
            try writeSnapshot(original)
        }
    }

    @discardableResult
    func beginUpgrade(_ permit: AccountTxn.Permit, target: String) throws -> URL {
        try beginUpgrade(permit, plan: .system(target))
    }

    /// The same exclusive permit covers the backup, maintenance boot and settlement.
    /// Nothing may boot the writable disk until the prepared journal is durable.
    @discardableResult
    func beginUpgrade(_ permit: AccountTxn.Permit, plan: AccountTxn.UpgradePlan) throws -> URL {
        try withAccountLock {
            let id = permit.account
            try requireOwner(id, permit, kind: .desktopApps)
            let before = try load(id)
            let after = try upgradedConfig(before, plan: plan)
            guard !isRestorePending(id), !before.machineIdB64.isEmpty else { throw StoreError.staleConfig(id) }
            let disk = try DesktopDiskIdentity(disk: paths.disk(id))
            // Settling after a restart compares the registration with the journal; both need the volume.
            try DesktopAppRegistration.recordVolume(in: paths.accountDir(id), root: paths.root)
            let registration = try DesktopAppRegistration.read(in: paths.accountDir(id), root: paths.root)
            guard registration?.pending == nil, registration == nil || registration?.disk == disk else {
                throw DesktopAppError.busy
            }
            var browser: AccountTxn.BrowserUpdate?
            if case .browser(let update) = plan { browser = update }
            var record = try beginJournal(.desktopApps, id: id, owner: permit, before: before, target: after, browser: browser)
            diskCheckpoint("upgrade.intent")
            let directory = journalDirectory(record)
            let backup = directory.appendingPathComponent("backup.raw")
            try clonePrivate(paths.disk(id), to: backup)
            diskCheckpoint("upgrade.cloned")
            record.upgrade = try .init(original: disk, backup: DesktopDiskIdentity(disk: backup), registration: registration,
                                       volume: disk.volume)
            try mark(.prepared, in: &record)
            return directory
        }
    }

    func upgradeConfig(_ permit: AccountTxn.Permit) throws -> AccountConfig {
        try withAccountLock { try preparedUpgrade(permit).before }
    }

    private func preparedUpgrade(_ permit: AccountTxn.Permit) throws
        -> (before: AccountConfig, target: AccountConfig, plan: AccountTxn.UpgradePlan) {
        let id = permit.account
        try requireOwner(id, permit, kind: .desktopApps)
        let record = try journal(id), live = try DesktopDiskIdentity(disk: paths.disk(id))
        let snapshots = try upgradeSnapshots(record)
        guard record.id == permit.id, record.kind == .desktopApps, record.phase == .prepared,
              let media = record.upgrade?.rebased(onto: live), try readConfig(id) == snapshots.before,
              live == media.original, media.original != media.backup,
              media.registration == nil || media.registration?.disk == live,
              try DesktopDiskIdentity(disk: journalDirectory(record).appendingPathComponent("backup.raw")) == media.backup,
              try DesktopAppRegistration.read(in: paths.accountDir(id), root: paths.root) == media.registration
        else { throw StoreError.transactionPending(id) }
        return snapshots
    }

    func commitUpgrade(_ permit: AccountTxn.Permit, target: String) throws {
        try commitUpgrade(permit, plan: .system(target))
    }

    /// Only after the guest verification marker AND a normal VZ shutdown. A crash
    /// after this atomic write leaves cleanup only, even with phase still prepared.
    func commitUpgrade(_ permit: AccountTxn.Permit, plan: AccountTxn.UpgradePlan) throws {
        try withAccountLock {
            try ensureLayout()
            let snapshots = try preparedUpgrade(permit)
            try requireMediaAvailable(permit.account)
            guard snapshots.plan == plan else { throw StoreError.staleConfig(permit.account) }
            try writeSnapshot(snapshots.target)
        }
    }
}
