import CCHCore
import Darwin
import Foundation

extension AccountStore {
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

        let swapped = try withAccountLock { try baseLock.withLock {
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
            baseVerification.snapshot = candidate
            return exists
        } }
        if swapped {
            do { try FileManager.default.removeItem(at: stagingDir) }
            catch { NSLog("cchouse: old base cleanup deferred") } // launch staging cleanup retries removal
        }
    }

    final class BaseVerification {
        fileprivate var snapshot: LocalBaseSnapshot? // protected by baseLock
    }

    fileprivate struct LocalBaseSnapshot: Equatable {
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
    func verifyLocalBaseForClone() throws {
        enum Outcome { case done, retry }
        for attempt in 0..<2 {
            let candidate = try baseLock.withLock {
                let current = try LocalBaseSnapshot.read(paths.baseDir)
                return current == baseVerification.snapshot ? nil : current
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
                    baseVerification.snapshot = candidate
                    return .done
                }
                if let current, current != candidate, current == baseVerification.snapshot {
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
    func requireVerifiedLocalBase() throws {
        guard let current = try LocalBaseSnapshot.read(paths.baseDir), current == baseVerification.snapshot else {
            throw ProvisioningError.invalidComponents
        }
    }

    func requirePrivateDirectory(_ url: URL, allowGroupAndOther: Bool = false) throws {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_uid == getuid(),
              allowGroupAndOther || metadata.st_mode & 0o077 == 0 else {
            throw RuntimeError("环境操作记录目录类型或权限异常")
        }
    }

    func regularFile(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
    }

    func privateRegularFile(_ url: URL) -> Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
            && metadata.st_uid == getuid() && metadata.st_mode & 0o777 == 0o600
    }

    /// Only ENOENT proves absence. Permissions and other lookup failures keep the account blocked.
    func isDefinitelyAbsent(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return false }
        let code = errno
        guard code == ENOENT else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        return true
    }

    func legacyPending(_ id: AccountID) -> Bool {
        legacyPending(in: paths.accountDir(id))
    }

    func legacyPending(in directory: URL) -> Bool {
        [".fixed-node-binding.json", ".reset-new", ".reset-old"].contains {
            (try? isDefinitelyAbsent(directory.appendingPathComponent($0))) != true
        }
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
}
