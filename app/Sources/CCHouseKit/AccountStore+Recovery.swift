import CCHCore
import Darwin
import Foundation

extension AccountStore {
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
        return withAccountLock { recoverAtLaunch(pluginLockHeld: lease != nil) }
    }

    private func recoverAtLaunch(pluginLockHeld: Bool) -> Recovery {
        var out = Recovery()
        guard !leases.writesClosed, DataLayout.check(paths.root) == nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path) else { return out }
        let aliases = caseAliases(in: names)
        recoverTransactions(aliases: aliases, pluginLockHeld: pluginLockHeld, report: &out)
        // Re-enumerate after replay: published and removed account directories may have changed.
        let currentNames = (try? FileManager.default.contentsOfDirectory(atPath: paths.accountsDir.path)) ?? names
        recoverAccountDirectories(currentNames, aliases: aliases, failures: &out.cleanupFailures)
        for id in currentNames.compactMap(AccountID.init) where aliases[id] == nil && !leases.hasOwner(id) {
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
                guard !leases.hasOwner(id) else { continue }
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
                    guard !leases.hasOwner(record.account), !legacyPending(record.account),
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
        try withAccountLock {
            try requireOwner(id, owner)
            try requireMediaAvailable(id)
            try ensureLayout()
            guard transactionPending(id) else { return nil }
            let record = try journal(id)
            guard record.id == owner.id, record.kind == owner.kind else { throw StoreError.transactionPending(id) }
            return try settleRecorded(record)
        }
    }

    private func settleRecorded(_ record: AccountTxn.Journal) throws -> AccountConfig? {
        guard !legacyPending(record.account) else { throw StoreError.legacyOperationPending }
        return try withRecovery(record.account, operation: record.id) {
            switch record.kind {
            case .bind: return try settleBinding(record)
            case .reset: return try settleReset(record)
            case .create: return try settleCreate(record)
            case .delete: return try settleDelete(record)
            case .desktopApps: return try settleUpgrade(record)
            case .restart, .exportBackup, .restore, .configurePlugin: throw StoreError.transactionPending(record.account)
            }
        }
    }

    // MARK: - Settlement under the caller's account lock

    /// After a downgrade, a v1 writer can omit the browser hint from its before
    /// snapshot while leaving it in config.json. Never relax a target or a v2 check.
    private func matchesBefore(_ current: AccountConfig, _ before: AccountConfig, in record: AccountTxn.Journal) -> Bool {
        var expected = before
        if record.version == 1 && before.browserVersion == nil { expected.browserVersion = current.browserVersion }
        return current == expected
    }

    func settleBinding(_ record: AccountTxn.Journal,
                       checkpoint: (BindingCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        let id = record.account
        let before = try snapshot(record.before, id: id)
        let next = try snapshot(record.target, id: id)
        let current = try readConfig(id, checkLock: false)
        guard next.network == .fixedNode, next.proxy != nil, next.generation == (try nextGeneration(before)).generation,
              record.artifacts.credential == record.id else { throw StoreError.transactionPending(id) }
        let unchanged = matchesBefore(current, before, in: record)
        if record.phase != .commit {
            guard unchanged, before.network == .fixedNode || !isFixedNodeLocked(id) else { throw StoreError.bindingPending(id) }
            try secrets.discardReplacement(id)
            diskCheckpoint("node.rollbackSecret")
            try retireTxn(record)
            return current
        }
        guard unchanged || current == next else { throw StoreError.bindingPending(id) }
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

    func settleCreate(_ record: AccountTxn.Journal) throws -> AccountConfig? {
        let id = record.account
        let target = try snapshot(record.target, id: id)
        let stage = transactionDirectory(id).appendingPathComponent("new-account")
        guard !MediaOccupancy.shared.occupies(stage) else { throw StoreError.mediaInUse(id) }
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

    func settleReset(_ record: AccountTxn.Journal,
                     checkpoint: (ResetCheckpoint) throws -> Void = { _ in }) throws -> AccountConfig {
        try requireMediaAvailable(record.account)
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
        guard matchesBefore(current, original, in: record) || current == target,
              regularFile(directory.appendingPathComponent("disk.raw")),
              regularFile(directory.appendingPathComponent("efi.nvram")) else { throw StoreError.transactionPending(id) }
        if current != target { try writeSnapshot(target) }
        diskCheckpoint("reset.config")
        try checkpoint(.afterConfig)
        let installed = try replaceWithClone(directory.appendingPathComponent("disk.raw"), at: paths.disk(id), journal: directory)
        diskCheckpoint("reset.installDisk")
        try checkpoint(.afterDisk)
        _ = try replaceWithClone(directory.appendingPathComponent("efi.nvram"), at: paths.efi(id), journal: directory)
        diskCheckpoint("reset.installEFI")
        // A pre-existing malformed registration remains intact. Its old disk identity
        // cannot authorize Desktop or an online export against the replacement disk.
        let accountDirectory = paths.accountDir(id)
        guard try DesktopDiskIdentity(disk: paths.disk(id)) == installed else { throw StoreError.transactionPending(id) }
        // Only the read is optional. A failed registration write must leave the commit replayable.
        if case .success(let previous) = Result(catching: {
            try DesktopAppRegistration.read(in: accountDirectory, root: paths.root)
        }) {
            let fresh = DesktopAppRegistration(disk: installed, neverAdmitted: true,
                                               accountInstance: previous?.accountInstance ?? UUID())
            try fresh.write(in: accountDirectory, root: paths.root) {
                guard try DesktopDiskIdentity(disk: paths.disk(id)) == installed else {
                    throw StoreError.transactionPending(id)
                }
            }
        }
        // A fresh base disk supersedes any incomplete restore markers from the old disk.
        for marker in [restorePendingFile(id), restoredFoldersFile(id)] {
            if unlink(marker.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return try finishMedia(record, config: target, committed: true)
    }

    private func replaceWithClone(_ original: URL, at destination: URL, journal: URL) throws -> DesktopDiskIdentity {
        try requireWritesOpen()
        let scratch = journal.appendingPathComponent("replacement.tmp")
        if (try? FileManager.default.removeItem(at: scratch)) != nil { diskCheckpoint("journal.clearReplacement") }
        try FileOps.clone(original, to: scratch)
        let installed = try DesktopDiskIdentity(disk: scratch)
        diskCheckpoint("journal.cloneReplacement." + original.lastPathComponent)
        guard chmod(scratch.path, 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        diskCheckpoint("journal.replacementMode")
        guard Darwin.rename(scratch.path, destination.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return installed
    }

    private func rollbackPlan(_ original: AccountConfig, target: AccountConfig,
                              record: inout AccountTxn.Journal) throws -> (AccountConfig?, AccountConfig) {
        let id = original.id
        let absent = try isDefinitelyAbsent(paths.configFile(id))
        let current = absent ? nil : try readConfig(id)
        let unchanged = current.map { matchesBefore($0, original, in: record) } ?? false
        if let current, unchanged, record.rollbackGeneration == nil { return (current, current) }
        var restored = original
        if let generation = record.rollbackGeneration {
            restored.generation = generation
        } else {
            restored.generation = max(original.generation, target.generation, current?.generation ?? 0)
            restored = try nextGeneration(restored)
        }
        guard current == nil || unchanged || current == target || current == restored else {
            throw StoreError.staleConfig(id)
        }
        if record.rollbackGeneration == nil {
            record.rollbackGeneration = restored.generation
            try writeJournal(record, in: journalDirectory(record))
            diskCheckpoint("media.rollbackGeneration")
        }
        return (current, restored)
    }

    func settleDelete(_ initial: AccountTxn.Journal) throws -> AccountConfig? {
        try requireWritesOpen()
        var record = initial
        let id = record.account
        let before = try snapshot(record.before, id: id)
        let stage = deletionDirectory(record.id).appendingPathComponent("removed-account", isDirectory: true)
        // The live ID may already belong to a new account. Only the detached media is removed here.
        guard !MediaOccupancy.shared.occupies(stage) else { throw StoreError.mediaInUse(id) }
        if record.phase != .cleanup, try isDefinitelyAbsent(stage) {
            let current = try readConfig(id)
            guard matchesBefore(current, before, in: record) else { throw StoreError.staleConfig(id) }
            try retireTxn(record)
            return current
        }
        if record.phase != .cleanup {
            try requirePrivateDirectory(stage, allowGroupAndOther: true)
            let hidden = try AccountConfig.decode(Data(contentsOf: stage.appendingPathComponent("config.json")))
            guard matchesBefore(hidden, before, in: record) else { throw StoreError.transactionPending(id) }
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

    private func settleUpgrade(_ record: AccountTxn.Journal) throws -> AccountConfig {
        try requireMediaAvailable(record.account)
        let id = record.account, config = try readConfig(id)
        let (before, target, _) = try upgradeSnapshots(record)
        let unchanged = matchesBefore(config, before, in: record)
        guard unchanged || config == target else { throw StoreError.staleConfig(id) }
        if record.phase == .preparing, record.upgrade == nil, unchanged {
            // clonefile may have failed. Maintenance could not have started.
            try retireTxn(record)
            return config
        }
        guard record.phase == .prepared, let recorded = record.upgrade, recorded.original != recorded.backup,
              recorded.registration == nil || recorded.registration?.disk == recorded.original else {
            throw StoreError.transactionPending(id)
        }
        let disk = paths.disk(id), backup = journalDirectory(record).appendingPathComponent("backup.raw")
        let live = try DesktopDiskIdentity(disk: disk), saved = try DesktopDiskIdentity(disk: backup)
        let media = recorded.rebased(onto: live)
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
                diskCheckpoint("upgrade.rebound")
            }
        }
        try retireTxn(record)
        return config
    }

    // MARK: - Media identity and backup cleanup

    private func recoveryOwner(in directory: URL) throws -> AccountTxn.RecoveryOwner {
        try requirePrivateDirectory(directory)
        let url = directory.appendingPathComponent("owner.json")
        guard privateRegularFile(url) else { throw RuntimeError("无法确认恢复工件归属") }
        return try JSONDecoder().decode(AccountTxn.RecoveryOwner.self, from: Data(contentsOf: url))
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

    private func mediaIdentity(_ url: URL) throws -> AccountTxn.MediaIdentity? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_uid == getuid() else { throw RuntimeError("活动介质类型或归属异常") }
        return .init(device: metadata.st_dev, inode: metadata.st_ino, volume: VolumeIdentity.uuid(of: fd))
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
              let disk = try mediaIdentity(paths.disk(id)), settled.disk.rebased(onto: disk) == disk,
              try mediaIdentity(paths.efi(id)) == settled.efi?.rebased(onto: disk) else {
            throw StoreError.transactionPending(id)
        }
        var expected = try snapshot(settled.committed ? record.target : record.before, id: id)
        expected.generation = settled.generation
        let matches = settled.committed ? current == expected : matchesBefore(current, expected, in: record)
        guard matches else { throw StoreError.staleConfig(id) }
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

    // MARK: - Abandoned directories and credentials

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
}
