import CCHCore
import Darwin
import Foundation
@preconcurrency import Virtualization

extension FolderPolicy {
    /// Check the directory that owns each differing name. A nested mount can have different
    /// case rules from its parent. Only a positive system result proves two names are distinct.
    static func conflictsWithReadOnlyRoot(_ root: String, candidate: String, adding: Bool = true,
                                          caseSensitivity: (String) -> Int = { pathconf($0, _PC_CASE_SENSITIVE) }) -> Bool {
        let stored = root.utf8.split(separator: 0x2F)
        let requested = candidate.utf8.split(separator: 0x2F)
        // An existing parent can be reauthorized with its original permissions. Only
        // adding a new parent would create a second writable route into the child.
        guard !stored.isEmpty, adding || requested.count >= stored.count else { return false }
        var alias = false
        for (expected, actual) in zip(stored, requested) where !expected.elementsEqual(actual) {
            let name = String(decoding: actual, as: UTF8.self)
            let original = String(decoding: expected, as: UTF8.self)
            alias = true
            // Canonically equivalent Unicode spellings alias even on case-sensitive APFS.
            if name == original { continue }
            guard name.caseInsensitiveCompare(original) == .orderedSame else { return false }
            let parent = String(decoding: candidate.utf8[..<actual.startIndex], as: UTF8.self)
            guard caseSensitivity(parent) != 1 else { return false }
        }
        // A byte-identical root keeps the existing terminal reauthorization flow.
        return alias || requested.count != stored.count
    }

    enum ReauthorizeDecision: Equatable {
        case replace([AccountConfig.SharedFolder], updated: AccountConfig.SharedFolder)
        case alreadyInList
        case folderRemoved
        case needsSensitiveConfirmation(FolderPolicy.Warning)
        case blocked(String)
    }

    static func planReauthorization(
        existing folder: AccountConfig.SharedFolder,
        picked snap: FolderSnapshot,
        in folders: [AccountConfig.SharedFolder],
        shareRoot: String,
        samePath: Bool,
        dataRoot: String,
        home: String = NSHomeDirectory(),
        confirmedWarning: FolderPolicy.Warning? = nil,
        preserveMount: Bool = false
    ) -> ReauthorizeDecision {
        guard folders.contains(where: { $0 == folder && $0.hostPath.utf8.elementsEqual(folder.hostPath.utf8) })
        else { return .folderRemoved }
        let others = folders.filter { $0.id != folder.id }
        if others.contains(where: { FolderPolicy.normalize($0.hostPath) == snap.realPath }) {
            return .alreadyInList
        }
        if samePath, let issue = SamePathPolicy.validateCandidate(snap.realPath, existing: others) {
            return .blocked(issue.description)
        }
        let sameOriginalPath = snap.realPath.utf8.elementsEqual(folder.hostPath.utf8)
            && snap.realPath.utf8.elementsEqual(FolderPolicy.normalize(folder.hostPath).utf8)
        let preservedSensitiveAck: Bool
        if let warning = FolderPolicy.warning(for: snap, home: home, dataRoot: dataRoot) {
            if warning.isBlocking { return .blocked(warning.message) }
            guard (sameOriginalPath && folder.sensitiveAck) || confirmedWarning == warning else {
                return .needsSensitiveConfirmation(warning)
            }
            preservedSensitiveAck = true
        } else {
            preservedSensitiveAck = false
        }
        var updated = FolderPolicy.makeFolder(snap, existing: others, readOnly: folder.readOnly,
                                             sensitiveAck: preservedSensitiveAck,
                                             alias: folder.shareName, root: shareRoot)
        // A terminal retry never renames even a legacy alias that new folders could not use.
        if preserveMount { updated.guestMount = folder.guestMount }
        updated.id = folder.id
        let replaced = folders.map { $0.id == folder.id ? updated : $0 }
        return .replace(replaced, updated: updated)
    }
}

// Shared folder engine: folder policy, same-path binds, the backup transfer share and the snapshot
// `ShareFenceCoordinator` commits between its begin acknowledgement and commit.

extension AccountRuntime {
    func setSamePath(_ enabled: Bool) throws {
        if let refusal = lifecycleRefusal { throw RuntimeError(refusal) }
        guard config.samePath != enabled else { return }
        if enabled, let issue = SamePathPolicy.validate(folders: config.sharedFolders) { throw issue }
        var updated = config
        updated.samePath = enabled
        config = try store.save(updated)
        if vmState == .running { shareFence.remount(detachSamePath: !enabled) }
    }

    func isSamePathMounted(_ name: String) -> Bool {
        config.samePath && shareFence.committed?.samePathShares.contains(name) == true
    }

    func samePathError(for name: String) -> String? {
        guard config.samePath, vmState == .running else { return nil }
        if let peer = shareFence.peer, !peer.supportsSamePath { return "当前环境不支持「沿用 Mac 路径」" }
        return shareFence.committed?.samePathErrors[name]
    }

    /// Why a shared folder can't be entered right now, worded as its overview row; nil when usable.
    enum FolderUnavailable: Equatable {
        case missing
        case needsReauthorization(String)
        case samePathPending(String?)
        case notMounted

        var label: String {
            switch self {
            case .missing: "已不存在"
            case .needsReauthorization: "需重新授权"
            case .samePathPending: "同路径未就绪"
            case .notMounted: "未就绪"
            }
        }

        var reauthorizationTitle: String? {
            if case .needsReauthorization = self { return "重新授权" }
            return nil
        }

        var detail: String? {
            switch self {
            case .missing: nil
            case .notMounted: "本次启动时文件夹不在原位置，重启环境后可用"
            case .needsReauthorization(let reason): reason
            case .samePathPending(let reason): reason
            }
        }
    }

    #if DEBUG
    func setMountedSharesForTests(_ names: Set<String>?) { mountedShares = names }
    #endif

    /// Inspect the approved path without following links or touching the live share fence.
    func refreshFolderIdentities(isCurrent: () -> Bool = { true }) async {
        let folders = config.sharedFolders
        let changed = await Task.detached(priority: .utility) {
            var result = Set<String>()
            for folder in folders {
                do {
                    let found = try FolderPolicy.inspectInPlace(rawPath: folder.hostPath)
                    if !folder.approves(found) { result.insert(folder.id) }
                } catch FolderCheckError.missing {
                    continue // folderUnavailable handles a missing path separately
                } catch {
                    result.insert(folder.id)
                }
            }
            return result
        }.value
        guard !Task.isCancelled, isCurrent(), folders == config.sharedFolders,
              zip(folders, config.sharedFolders).allSatisfy({ $0.hostPath.utf8.elementsEqual($1.hostPath.utf8) })
        else { return }
        if changedFolderIDs != changed { changedFolderIDs = changed }
    }

    func folderUnavailable(_ folder: AccountConfig.SharedFolder) -> FolderUnavailable? {
        if !FileManager.default.fileExists(atPath: folder.hostPath) { return .missing }
        if let issue = folderIssues[folder.id] { return .needsReauthorization(issue) }
        if changedFolderIDs.contains(folder.id) {
            return .needsReauthorization(FolderCheckError.changed(folder.hostPath).description)
        }
        if let mountedShares, !mountedShares.contains(folder.shareName) { return .notMounted }
        if config.samePath, !isSamePathMounted(folder.shareName) { return .samePathPending(samePathError(for: folder.shareName)) }
        return nil
    }

    // AttachCwd only considers usable mounts. For a new approval, consult the full configuration,
    // including records rejected at boot. Never normalize a stored path into a different approval.
    func terminalFolder(for snap: FolderSnapshot) throws -> AccountConfig.SharedFolder? {
        let matches = config.sharedFolders.filter { $0.hostPath.utf8.elementsEqual(snap.realPath.utf8) }
        guard matches.count <= 1 else {
            throw RuntimeError("同一路径有多个共享记录，请在「文件夹访问」中处理后重新运行。")
        }
        for folder in config.sharedFolders where folder.readOnly {
            guard FolderPolicy.conflictsWithReadOnlyRoot(folder.hostPath, candidate: snap.realPath,
                                                         adding: matches.isEmpty) else { continue }
            if folderIssues[folder.id] != nil || (try? FolderPolicy.verify(folder, dataRoot: paths.root.path)) == nil {
                throw RuntimeError("当前目录与已失效的只读共享 \(folder.shareName.debugDescription) 重叠，不能新增可读写共享。请在「文件夹访问」中重新授权，不再需要时可移除授权。也可恢复原名称和写法，在原共享根目录运行 \(id.cliAttachCommand) 重新确认。")
            }
        }
        return matches.first
    }

    func approvedTerminalFolder(for snap: FolderSnapshot, approval: AttachShare) throws -> AccountConfig.SharedFolder? {
        let existing = try terminalFolder(for: snap)
        guard case .allow(let identity, let readOnly) = approval, identity == snap.identity,
              !readOnly || existing?.readOnly == true else {
            throw RuntimeError(AttachCwd.approvalChanged)
        }
        return existing
    }

    func shareFromTerminal(_ snap: FolderSnapshot, approval: AttachShare) throws -> AccountConfig.SharedFolder {
        guard let existing = try approvedTerminalFolder(for: snap, approval: approval) else { return try addFolder(snap) }
        let fresh = try FolderPolicy.revalidate(snap, dataRoot: paths.root.path)
        guard fresh.realPath.utf8.elementsEqual(snap.realPath.utf8) else { throw FolderCheckError.changed(snap.realPath) }
        switch FolderPolicy.planReauthorization(existing: existing, picked: fresh, in: config.sharedFolders,
                                                shareRoot: config.shareRoot, samePath: config.samePath,
                                                dataRoot: paths.root.path, preserveMount: true) {
        case .replace(let folders, let updated):
            try setFolders(folders, reauthorizing: existing.id)
            return updated
        case .blocked(let reason): throw RuntimeError(reason)
        case .folderRemoved, .alreadyInList, .needsSensitiveConfirmation:
            throw RuntimeError("无法重新授权，请在「文件夹访问」中处理后重新运行。")
        }
    }

    /// Adds the directory the user approved (`snap`, captured when the prompt was shown). It is
    /// re-resolved now: if the path was swapped or re-pointed in between, the add is refused.
    func addFolder(_ snap: FolderSnapshot, sensitiveAck: Bool = false, alias: String? = nil) throws -> AccountConfig.SharedFolder {
        if config.samePath, let issue = SamePathPolicy.validateCandidate(snap.realPath, existing: config.sharedFolders) {
            throw issue
        }
        let fresh = try FolderPolicy.revalidate(snap, allowWarning: sensitiveAck, dataRoot: paths.root.path)
        let folder = FolderPolicy.makeFolder(fresh, existing: config.sharedFolders, sensitiveAck: sensitiveAck, alias: alias,
                                              root: config.shareRoot)
        try setFolders(config.sharedFolders + [folder])
        return folder
    }

    func setFolders(_ folders: [AccountConfig.SharedFolder], reauthorizing idToRefresh: String? = nil) throws {
        if let refusal = lifecycleRefusal { throw RuntimeError(refusal) }
        let existingByID = Dictionary(config.sharedFolders.map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
        var seenIDs: Set<String> = []
        var seenNames: [String: Bool] = [:]
        for f in folders {
            guard seenIDs.insert(f.id).inserted else {
                throw RuntimeError("共享文件夹列表包含重复项")
            }
            let key = f.shareName.lowercased()
            let isUnchangedExisting = existingByID[f.id]?.shareName.lowercased() == key
            if let allExistingSoFar = seenNames[key] {
                // Keep pre-existing legacy case-duplicate pairs passable so unrelated removals
                // still succeed, while rejecting duplicates introduced by new or renamed entries.
                guard allExistingSoFar && isUnchangedExisting else {
                    throw RuntimeError("共享文件夹名称重复：\(f.shareName)")
                }
            } else {
                seenNames[key] = isUnchangedExisting
            }
        }
        if config.samePath, let issue = SamePathPolicy.validate(folders: folders) { throw issue }
        // Do not let an unrelated, unavailable share prevent removal. Explicit retries
        // still need verification even if the original directory has come back unchanged.
        var verified: Set<String> = []
        for f in folders {
            if let old = existingByID[f.id], f.id != idToRefresh, old == f,
               old.hostPath.utf8.elementsEqual(f.hostPath.utf8) { continue }
            _ = try FolderPolicy.verify(f, dataRoot: paths.root.path)
            verified.insert(f.id)
        }
        var c = config
        c.sharedFolders = folders
        config = try store.save(c)
        changedFolderIDs = changedFolderIDs.intersection(seenIDs).subtracting(verified)
        folderIssues = folderIssues.filter { id, _ in seenIDs.contains(id) && !verified.contains(id) }
        if !folders.isEmpty && !restoredFolderNames.isEmpty {
            store.clearRestoredFolderNames(id)
            restoredFolderNames = []
        }
        if vmState == .running { shareFence.remount() }
    }

    /// Records from earlier releases carry only a device number, which the next restart may change.
    /// Those that still pass the original check gain a volume UUID. A failure leaves them as they were.
    func recordFolderVolumes() {
        var updated = config
        updated.sharedFolders = config.sharedFolders.map { FolderPolicy.recordingVolume($0, dataRoot: paths.root.path) }
        if updated != config, let saved = try? store.save(updated) { config = saved }
    }

    func attachTransferShare(_ dir: URL?, readOnly: Bool) async throws {
        if dir != nil, !readOnly, let operation, operation.kind == .exportBackup,
           activeBootNetworkOverride == nil, !desktopApps.backupProofStillBound(operation) {
            throw DesktopAppError.stopUnverified
        }
        transferShare = dir.map { ($0, readOnly) }
        guard vmState == .running else {
            if dir == nil { return }
            throw RuntimeError("环境未运行，无法挂载备份目录")
        }
        let wanted = shareFence.remount()
        let settled = await shareFence.wait {
            self.shareFence.settledRevision == wanted || self.shareFence.failedRevision == wanted
        }
        guard settled, shareFence.settledRevision == wanted else { throw RuntimeError("备份共享目录未就绪") }
    }

    /// Runs on the same actor as the fence, between begin acknowledgement and commit.
    func shareSnapshot(replace: Bool) -> [GuestProtocol.ExpectedShare]? {
        lastShareMountError = nil
        guard vmState == .running, let dev = vm?.directorySharingDevices.lazy.compactMap({ $0 as? VZVirtioFileSystemDevice })
            .first(where: { $0.tag == VMFactory.shareTag }) else { return nil }
        if replace {
            if transferShare?.readOnly == false, let operation, operation.kind == .exportBackup,
               activeBootNetworkOverride == nil, !desktopApps.backupProofStillBound(operation) { return nil }
            let extra = transferShare.map {
                [AccountBackupCoordinator.transferShareName: VZSharedDirectory(url: $0.url, readOnly: $0.readOnly)]
            } ?? [:]
            for _ in 0..<3 {
                let share = VMFactory.share(for: config.sharedFolders, dataRoot: paths.root.path, extra: extra)
                if shareFence.peer?.supportsFence == true && !recordDistinctBirths(for: share.namedPins) { return nil }
                dev.share = share.share
                folderPins = share.namedPins
                noteFolderRejections(share.rejected)
                if pinsStillShareable { break }
            }
            if !pinsStillShareable {
                dev.share = VZMultipleDirectoryShare(directories: [:])
                folderPins = [:]
                let message = "共享文件夹在挂载过程中反复被替换或移动，已暂停全部文件夹共享，请检查后重新授权。"
                lastShareMountError = message
                lastError = message
                if transferShare != nil { return nil }
            }
        }
        guard pinsStillShareable else {
            shareFence.remount()
            return nil
        }
        if shareFence.peer?.supportsFence != true { return [] }
        guard let expected = Self.expectedShares(for: folderPins, replaced: replace) else {
            let message = "当前共享目录所在文件系统不支持安全共享校验（缺少文件创建时间），请改用 APFS 本地目录。"
            lastShareMountError = message
            lastError = message
            return nil
        }
        return expected
    }

    struct ShareBirth: Hashable {
        let seconds: Int64
        let nanoseconds: UInt32

        init?(pin: PinnedFolder) {
            var st = stat()
            guard fstat(pin.fd, &st) == 0, let nanos = UInt32(exactly: st.st_birthtimespec.tv_nsec),
                  st.st_birthtimespec.tv_sec != 0 || nanos != 0 else { return nil }
            seconds = Int64(st.st_birthtimespec.tv_sec)
            nanoseconds = nanos
        }
    }

    /// A new FUSE inode plus an equal birth time cannot distinguish two different host
    /// directories. Retain all candidates until a commit proves which replacement took effect.
    private func recordDistinctBirths(for replacement: [String: PinnedFolder]) -> Bool {
        var known = unconfirmedBirths
        for pins in [folderPins, replacement] {
            for (name, pin) in pins where replacement[name] != nil {
                guard let birth = ShareBirth(pin: pin),
                      known[name]?[birth] == nil || known[name]?[birth] == pin.identity else {
                    let message = "无法确认同名共享目录的身份，请为新目录使用其他共享名称。"
                    lastShareMountError = message
                    lastError = message
                    return false
                }
                known[name, default: [:]][birth] = pin.identity
            }
        }
        unconfirmedBirths = known
        return true
    }

    static func expectedShares(for pins: [String: PinnedFolder], replaced: Bool) -> [GuestProtocol.ExpectedShare]? {
        var result: [GuestProtocol.ExpectedShare] = []
        for (name, pin) in pins.sorted(by: { $0.key < $1.key }) where name != AttachCwd.reservedShare {
            guard let birth = ShareBirth(pin: pin) else { return nil }
            result.append(.init(shareName: name, requireNewInode: replaced,
                                expectedBirthSeconds: birth.seconds, expectedBirthNanoseconds: birth.nanoseconds))
        }
        return result
    }

    private var pinsStillShareable: Bool {
        folderPins.values.allSatisfy { $0.isStillShareable(dataRoot: paths.root.path) }
    }

    func isMountedShare(_ name: String, matching root: FolderSnapshot) -> Bool {
        guard let pin = folderPins[name] else { return false }
        return pin.identity == root.identity && pin.path.utf8.elementsEqual(root.realPath.utf8)
            && pin.isStillShareable(dataRoot: paths.root.path)
    }

    func recheckMountedFolders() {
        if !pinsStillShareable { shareFence.remount() }
    }

    func noteFolderRejections(_ rejected: VMFactory.Rejected) {
        changedFolderIDs = []
        folderIssues = Dictionary(rejected.map { ($0.folder.id, $0.reason) }, uniquingKeysWith: { a, _ in a })
        if let first = rejected.first { lastError = first.reason }
    }
}
