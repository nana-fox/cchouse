import CCHCore
import CryptoKit
import Darwin
import Foundation

// MARK: - Per-Account Revocation & Pending-Activation Store

struct BackupLinkRecord: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct ActiveLink: Codable, Equatable, Sendable {
        var linkID: String
        var url: String
        var revokeToken: String
        var createdAt: Date
        var expiresAt: Date

        enum CodingKeys: String, CodingKey {
            case linkID = "link_id"
            case url
            case revokeToken = "revoke_token"
            case createdAt = "created_at"
            case expiresAt = "expires_at"
        }
    }

    struct ActivationPending: Codable, Equatable, Sendable {
        var linkID: String
        var revokeToken: String
        var replacesRevokeToken: String?
        var uploadExpiresAt: Date

        enum CodingKeys: String, CodingKey {
            case linkID = "link_id"
            case revokeToken = "revoke_token"
            case replacesRevokeToken = "replaces_revoke_token"
            case uploadExpiresAt = "upload_expires_at"
        }
    }

    var version: Int = currentVersion
    /// Stable per-account hardware instance identifier (`AccountConfig.machineIdB64`).
    /// Never changes on config edits (such as toggling clipboard sync), and always changes on delete + recreate.
    var accountMachineIDB64: String
    var active: ActiveLink?
    var activationPending: ActivationPending?

    enum CodingKeys: String, CodingKey {
        case version
        case accountMachineIDB64 = "account_machine_id_b64"
        case active
        case activationPending = "activation_pending"
    }
}

enum BackupLinkReadResult: Equatable, Sendable {
    case missing
    case loaded(BackupLinkRecord)
    case unreadable
}

/// Outcome of clearing one revoked link. Read and write failures throw instead.
enum BackupLinkClearResult: Equatable, Sendable {
    case cleared
    /// No record, or no `active` entry left to clear.
    case missing
    /// The record now belongs to another account instance or a newer link; left untouched.
    case superseded
}

struct BackupLinkStore: Sendable {
    let paths: CCHPaths
    private static let maxRecordBytes = 64 * 1024

    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return enc
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    private func openLinksDirectory(create: Bool) throws -> FileOps.PrivateDirectory? {
        guard let rootDir = try FileOps.PrivateDirectory.openTrustedRoot(paths.root, create: create) else {
            return nil
        }
        if create {
            let secretsDir = try rootDir.ensureDirectory("secrets", mode: 0o700)
            let linksDir = try secretsDir.ensureDirectory("backup-links", mode: 0o700)
            linksDir.excludeFromBackup()
            return linksDir
        }
        guard let secretsDir = try rootDir.openDirectory("secrets", mode: 0o700) else {
            return nil
        }
        return try secretsDir.openDirectory("backup-links", mode: 0o700)
    }

    private func fileName(_ id: AccountID) -> String { "\(id.rawValue).json" }

    /// Distinguishes three outcomes (P1-A):
    /// - `.missing`: file is absent (`ENOENT`), or belongs to a different account instance (`machineIdB64` mismatch).
    /// - `.loaded(record)`: valid v1 record for this account instance.
    /// - `.unreadable`: I/O / permission / symlink / non-regular-file / size error, or JSON decode failure / unknown version.
    func read(_ id: AccountID, expectedMachineIDB64: String? = nil) -> BackupLinkReadResult {
        let data: Data
        do {
            guard let dir = try openLinksDirectory(create: false),
                  let raw = try dir.readPrivate(fileName(id), limit: Self.maxRecordBytes, mode: 0o600) else {
                return .missing
            }
            data = raw
        } catch {
            return .unreadable
        }
        guard let rec = try? Self.makeDecoder().decode(BackupLinkRecord.self, from: data),
              rec.version == BackupLinkRecord.currentVersion else {
            return .unreadable
        }
        if let expectedMachineIDB64, rec.accountMachineIDB64 != expectedMachineIDB64 {
            return .missing
        }
        return .loaded(rec)
    }

    func load(_ id: AccountID, expectedMachineIDB64: String? = nil) -> BackupLinkRecord? {
        if case .loaded(let rec) = read(id, expectedMachineIDB64: expectedMachineIDB64) {
            return rec
        }
        return nil
    }

    /// Low-level atomic write; callers should go through `AccountStore.saveBackupLinkRecord(_:for:)`
    /// which holds `accountLock` and enforces `ensureLayout`, `requireWritesOpen`, and instance matching.
    func writeRaw(_ record: BackupLinkRecord, for id: AccountID) throws {
        if record.active == nil && record.activationPending == nil {
            try unlinkRaw(id)
            return
        }
        guard let dir = try openLinksDirectory(create: true) else {
            throw POSIXError(.EIO)
        }
        let data = try Self.makeEncoder().encode(record)
        try dir.writePrivate(data, to: fileName(id), mode: 0o600)
    }

    func unlinkRaw(_ id: AccountID) throws {
        guard let dir = try openLinksDirectory(create: false) else { return }
        try dir.unlinkEntry(fileName(id))
    }

    /// Used by `AccountStore.settleDelete`: removes the link secret only when its recorded
    /// stable `accountMachineIDB64` matches the deleted account instance. Propagates I/O and
    /// permission errors so the delete transaction retries cleanly without blindly deleting.
    func deleteIfMatches(_ id: AccountID, machineIdB64: String) throws {
        guard let dir = try openLinksDirectory(create: false) else { return }
        let name = fileName(id)
        guard let data = try dir.readPrivate(name, limit: Self.maxRecordBytes, mode: 0o600) else {
            return
        }
        guard let rec = try? Self.makeDecoder().decode(BackupLinkRecord.self, from: data),
              rec.version == BackupLinkRecord.currentVersion else {
            // Unreadable or unknown version: keep intact rather than blindly deleting.
            return
        }
        guard rec.accountMachineIDB64 == machineIdB64 else { return }
        try dir.unlinkEntry(name)
    }

    /// Removes expired `active` entries on startup. Never clears `activationPending`
    /// before server reconciliation (P1-D). Never deletes on read/decode failure.
    func sweepExpired(now: Date = Date()) {
        guard DataLayout.check(paths.root) == nil,
              let dir = try? openLinksDirectory(create: false),
              let names = try? dir.entries() else {
            return
        }
        for name in names where name.hasSuffix(".json") {
            let rawID = String(name.dropLast(".json".count))
            guard AccountID(rawID) != nil,
                  let data = try? dir.readPrivate(name, limit: Self.maxRecordBytes, mode: 0o600),
                  var rec = try? Self.makeDecoder().decode(BackupLinkRecord.self, from: data),
                  rec.version == BackupLinkRecord.currentVersion else { continue }
            var changed = false
            if let active = rec.active, now >= active.expiresAt {
                rec.active = nil
                changed = true
            }
            if !changed { continue }
            if rec.active == nil && rec.activationPending == nil {
                try? dir.unlinkEntry(name)
            } else if let encoded = try? Self.makeEncoder().encode(rec) {
                try? dir.writePrivate(encoded, to: name, mode: 0o600)
            }
        }
    }
}

// MARK: - Download Staging & Local Complete Copy Store

struct BackupLinkDownloadStore: Sendable {
    static let dirPrefix = "backup-link-dl-"
    static let partFileName = "payload.cchbackup.part"
    static let completeFileName = "payload.cchbackup"
    static let stateFileName = "state.json"

    enum FileProbe: Equatable, Sendable {
        case regular(UInt64)
        case missing
        case unreadable
    }

    /// Persisted download state. Intentionally does NOT store `received_bytes` (P0-B):
    /// resume offset is always the actual `fstat` length of `payload.cchbackup.part`.
    struct DownloadState: Codable, Equatable, Sendable {
        var linkID: String
        var claimID: String
        var downloadToken: String?
        var size: UInt64?
        var sha256: String?
        var etag: String?
        var expiresAt: Date?
        var sessionIdleTimeoutSeconds: Int?
        var sessionHardExpiresAt: Date?
        var corrupt: Bool

        enum CodingKeys: String, CodingKey {
            case linkID = "link_id"
            case claimID = "claim_id"
            case downloadToken = "download_token"
            case size
            case sha256
            case etag
            case expiresAt = "expires_at"
            case sessionIdleTimeoutSeconds = "session_idle_timeout_seconds"
            case sessionHardExpiresAt = "session_hard_expires_at"
            case corrupt
        }

        init(
            linkID: String,
            claimID: String,
            downloadToken: String? = nil,
            size: UInt64? = nil,
            sha256: String? = nil,
            etag: String? = nil,
            expiresAt: Date? = nil,
            sessionIdleTimeoutSeconds: Int? = nil,
            sessionHardExpiresAt: Date? = nil,
            corrupt: Bool = false
        ) {
            self.linkID = linkID
            self.claimID = claimID
            self.downloadToken = downloadToken
            self.size = size
            self.sha256 = sha256
            self.etag = etag
            self.expiresAt = expiresAt
            self.sessionIdleTimeoutSeconds = sessionIdleTimeoutSeconds
            self.sessionHardExpiresAt = sessionHardExpiresAt
            self.corrupt = corrupt
        }
    }

    enum ResolvedLocalState: Equatable, Sendable {
        case complete(URL)
        case incomplete(state: DownloadState, partURL: URL, currentBytes: UInt64)
        case none
    }

    let paths: CCHPaths

    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return enc
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    static func directoryName(for linkID: String) -> String {
        let digest = SHA256.hash(data: Data(linkID.utf8)).map { String(format: "%02x", $0) }.joined()
        return dirPrefix + String(digest.prefix(16))
    }

    func directoryURL(for linkID: String) -> URL {
        paths.runDir.appendingPathComponent(Self.directoryName(for: linkID), isDirectory: true)
    }

    func partURL(for linkID: String) -> URL {
        directoryURL(for: linkID).appendingPathComponent(Self.partFileName)
    }

    func completeURL(for linkID: String) -> URL {
        directoryURL(for: linkID).appendingPathComponent(Self.completeFileName)
    }

    func stateURL(for linkID: String) -> URL {
        directoryURL(for: linkID).appendingPathComponent(Self.stateFileName)
    }

    @discardableResult
    func ensureDirectory(for linkID: String) throws -> URL {
        var dir = directoryURL(for: linkID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(dir.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? dir.setResourceValues(rv)
        return dir
    }

    func probeFile(at url: URL) -> FileProbe {
        var st = stat()
        if lstat(url.path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFREG {
                return .regular(UInt64(max(st.st_size, 0)))
            }
            return .unreadable
        }
        return errno == ENOENT ? .missing : .unreadable
    }

    func fileSize(at url: URL) -> UInt64? {
        if case .regular(let size) = probeFile(at: url) { return size }
        return nil
    }

    func loadState(linkID: String) -> DownloadState? {
        try? loadStateThrowing(at: stateURL(for: linkID))
    }

    private func loadStateThrowing(at url: URL) throws -> DownloadState? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid(),
              (st.st_mode & 0o077) == 0,
              st.st_size >= 0,
              st.st_size <= 64 * 1024 else {
            throw POSIXError(.EACCES)
        }
        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, raw.count)
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if n == 0 { break }
            if data.count + n > 64 * 1024 { throw POSIXError(.EIO) }
            data.append(buf, count: n)
        }
        return try Self.makeDecoder().decode(DownloadState.self, from: data)
    }

    func saveState(_ state: DownloadState) throws {
        _ = try ensureDirectory(for: state.linkID)
        let data = try Self.makeEncoder().encode(state)
        try FileOps.writeAtomically(data, to: stateURL(for: state.linkID), mode: 0o600)
    }

    func ensureZeroPartFile(for linkID: String) throws {
        _ = try ensureDirectory(for: linkID)
        let part = partURL(for: linkID)
        switch probeFile(at: part) {
        case .regular:
            guard chmod(part.path, 0o600) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return
        case .unreadable:
            throw POSIXError(.EACCES)
        case .missing:
            let fd = Darwin.open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(fd) }
            guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    func truncatePartToZero(for linkID: String) throws {
        _ = try ensureDirectory(for: linkID)
        let part = partURL(for: linkID)
        let fd = Darwin.open(part.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func sha256Hex(of fileURL: URL) throws -> String {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: 262_144)
        while true {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, raw.count)
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if n == 0 { break }
            hasher.update(data: buf[0..<n])
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Strict P0-B resolution order:
    /// 1. Check already-renamed complete copy, or `.part` whose `fstat` length equals `size`;
    ///    verify persisted `sha256` and promote to complete copy (stripping `download_token`).
    /// 2. Only afterwards fall through to incomplete session / expiry / networking.
    /// P0-2: Any read/stat/rename failure throws and preserves all files on disk.
    func resolveLocalState(for linkID: String) throws -> ResolvedLocalState {
        let dir = directoryURL(for: linkID)
        return try resolveDirectory(dir, expectedLinkID: linkID)
    }

    /// With `keepsMismatched`, a `.part` that cannot be this download throws instead of being emptied.
    private func resolveDirectory(_ dir: URL, expectedLinkID: String?, keepsMismatched: Bool = false) throws -> ResolvedLocalState {
        let complete = dir.appendingPathComponent(Self.completeFileName)
        let part = dir.appendingPathComponent(Self.partFileName)
        let stateFile = dir.appendingPathComponent(Self.stateFileName)

        let completeProbe = probeFile(at: complete)
        let state = try loadStateThrowing(at: stateFile)
        // Files of another link, or without a record, must not be taken over and later cleaned up as this download.
        if let expectedLinkID {
            let foreign = state.map { $0.linkID != expectedLinkID }
                ?? (completeProbe == .missing && ![.missing, .regular(0)].contains(probeFile(at: part)))
            guard !foreign else {
                throw RuntimeError("本机的下载目录里有不属于这个链接的文件，没有改动。请先把数据目录 run 文件夹里的 \(dir.lastPathComponent) 移到别处，再重试。")
            }
        }

        // Step 1a: Already-renamed complete copy.
        switch completeProbe {
        case .unreadable:
            throw POSIXError(.EACCES)
        case .regular:
            if let expectedSHA = state?.sha256 {
                let actual = try Self.sha256Hex(of: complete)
                if actual == expectedSHA {
                    if var st = state, st.downloadToken != nil || st.corrupt {
                        st.downloadToken = nil
                        st.corrupt = false
                        try? saveState(st)
                    }
                    return .complete(complete)
                }
                // Corrupt complete copy on disk -> keep untouched unless explicitly replaced (P0-2).
                throw BackupLinkError.corruptDownloadUnrecoverable
            } else {
                return .complete(complete)
            }
        case .missing:
            break
        }

        guard var st = state else { return .none }

        // Step 1b: `.part` length check and promotion if length == size.
        switch probeFile(at: part) {
        case .unreadable:
            throw POSIXError(.EACCES)
        case .regular(let partLen):
            if let expectedSize = st.size {
                if partLen == expectedSize, let expectedSHA = st.sha256 {
                    let actual = try Self.sha256Hex(of: part)
                    if actual == expectedSHA {
                        try promotePartToComplete(dir: dir, state: &st)
                        return .complete(complete)
                    } else {
                        if keepsMismatched { throw BackupLinkError.corruptDownloadUnrecoverable }
                        st.corrupt = true
                        try saveState(st)
                        try truncatePartToZero(for: st.linkID)
                        return .incomplete(state: st, partURL: part, currentBytes: 0)
                    }
                } else if partLen > expectedSize {
                    if keepsMismatched { throw BackupLinkError.corruptDownloadUnrecoverable }
                    // Actual length > size is treated as corrupt (P0-B).
                    st.corrupt = true
                    try saveState(st)
                    try truncatePartToZero(for: st.linkID)
                    return .incomplete(state: st, partURL: part, currentBytes: 0)
                }
            }
            return .incomplete(state: st, partURL: part, currentBytes: partLen)
        case .missing:
            // Only state.json without .part -> rebuild zero-byte .part (P0-B).
            try ensureZeroPartFile(for: st.linkID)
            return .incomplete(state: st, partURL: part, currentBytes: 0)
        }
    }

    func promotePartToComplete(dir: URL, state: inout DownloadState) throws {
        let part = dir.appendingPathComponent(Self.partFileName)
        let complete = dir.appendingPathComponent(Self.completeFileName)
        guard chmod(part.path, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // Never over a file that appeared while the checksum was computed.
        guard renamex_np(part.path, complete.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard chmod(complete.path, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // P0-B: strip download_token once promoted to complete copy.
        state.downloadToken = nil
        state.corrupt = false
        try saveState(state)
    }

    /// Removes an incomplete download directory only when it holds nothing but that download.
    /// P0-2: If a complete copy or any other file exists, the `.part` is a whole backup of its own,
    /// or something cannot be read, preserve the directory.
    func removeIncompleteDirectory(for linkID: String) {
        let name = Self.directoryName(for: linkID)
        guard let run = try? openRunDirectory(), let found = inspectDirectory(name, in: run),
              found.files[Self.completeFileName] == nil else { return }
        if let part = found.files[Self.partFileName] {
            if let size = found.state.size, UInt64(max(part.size, 0)) > size { return }
            guard (try? BackupContainer.isUnfinishedPrefix(partURL(for: linkID))) == true else { return }
        }
        try? removeDirectory(name, holding: found.files.keys, dir: found.dir, in: run)
    }

    /// One downloaded backup as listed for the user. `remove` deletes only exactly this content.
    struct LocalCopy: Equatable, Identifiable, Sendable {
        enum Progress: Equatable, Sendable {
            case downloaded
            /// Every byte arrived, but the checksum has not been compared yet.
            case unchecked
            case partial(total: UInt64?)
            /// Not the size the link announced: damaged, or not the file that was downloaded.
            case mismatched
        }

        struct Stamp: Equatable, Sendable {
            let inode: UInt64
            let size: Int64
            let modifiedSecs: Int
            let modifiedNanos: Int
        }

        let id: String
        /// The end of the link, enough to tell copies apart without showing the link itself.
        let linkTail: String
        let progress: Progress
        let bytes: UInt64
        let modified: Date
        let directoryInode: UInt64
        let files: [String: Stamp]
    }

    /// Lists without changing anything. A directory with unknown files, two backups, another whole backup in place of
    /// the download, an unreadable state or a name that does not belong to its link is left out, so it can never be deleted from here.
    func localCopies() -> [LocalCopy] {
        guard DataLayout.check(paths.root) == nil, let run = try? openRunDirectory(), let names = try? run.entries() else { return [] }
        return names.filter { $0.hasPrefix(Self.dirPrefix) }
            .compactMap { inspectCopy($0, in: run)?.copy }
            .sorted { ($0.modified, $0.id) > ($1.modified, $1.id) }
    }

    /// The copy of one link as it is now, under the same rules as the list.
    func localCopy(for linkID: String) -> LocalCopy? {
        guard let run = try? openRunDirectory() else { return nil }
        return inspectCopy(Self.directoryName(for: linkID), in: run)?.copy
    }

    /// Refuses when anything changed since `copy` was listed.
    func remove(_ copy: LocalCopy) throws {
        guard let run = try openRunDirectory(), let (current, dir) = inspectCopy(copy.id, in: run), current == copy else {
            throw RuntimeError("这份副本已有变化，没有删除。请重新打开设置后再试。")
        }
        try removeDirectory(copy.id, holding: copy.files.keys, dir: dir, in: run)
    }

    /// Never recursive: a file that was not inspected stays, and so does its directory.
    private func removeDirectory(_ id: String, holding files: some Collection<String>,
                                 dir: FileOps.PrivateDirectory, in run: FileOps.PrivateDirectory) throws {
        // The state goes last: an interrupted delete still leaves a directory the next listing understands.
        for name in files.sorted(by: { $0 != Self.stateFileName && $1 == Self.stateFileName }) {
            try dir.unlinkEntry(name)
        }
        guard unlinkat(run.fd, id, AT_REMOVEDIR) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func openRunDirectory() throws -> FileOps.PrivateDirectory? {
        try FileOps.PrivateDirectory.openTrustedRoot(paths.root, create: false)?.openDirectory("run", mode: 0o700)
    }

    /// The files of a directory that belongs to its link and holds nothing else.
    private func inspectDirectory(_ name: String, in run: FileOps.PrivateDirectory)
        -> (state: DownloadState, files: [String: LocalCopy.Stamp], dir: FileOps.PrivateDirectory)? {
        guard let dir = try? run.openDirectory(name, mode: 0o700), let entries = try? dir.entries(),
              Set(entries).isSubset(of: [Self.completeFileName, Self.partFileName, Self.stateFileName]),
              let data = try? dir.readPrivate(Self.stateFileName, limit: 64 * 1024),
              let state = try? Self.makeDecoder().decode(DownloadState.self, from: data),
              BackupLinkURL.isValidLinkID(state.linkID), Self.directoryName(for: state.linkID) == name else { return nil }
        var files: [String: LocalCopy.Stamp] = [:]
        for entry in entries {
            var st = stat()
            guard fstatat(dir.fd, entry, &st, AT_SYMLINK_NOFOLLOW) == 0, (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == geteuid(), st.st_nlink == 1 else { return nil }
            files[entry] = .init(inode: UInt64(st.st_ino), size: Int64(st.st_size),
                                 modifiedSecs: st.st_mtimespec.tv_sec, modifiedNanos: st.st_mtimespec.tv_nsec)
        }
        return (state, files, dir)
    }

    private func inspectCopy(_ name: String, in run: FileOps.PrivateDirectory) -> (copy: LocalCopy, dir: FileOps.PrivateDirectory)? {
        // One row stands for one backup, so a directory holding both files is not listed.
        guard let (state, files, dir) = inspectDirectory(name, in: run), files.count == 2,
              let payload = files[Self.completeFileName] ?? files[Self.partFileName] else { return nil }
        var st = stat()
        guard fstat(dir.fd, &st) == 0 else { return nil }
        let bytes = UInt64(max(payload.size, 0))
        let complete = files[Self.completeFileName] != nil
        let progress: LocalCopy.Progress
        if let size = state.size, complete ? bytes != size : bytes > size {
            progress = .mismatched
        } else {
            progress = complete ? .downloaded : state.size == bytes ? .unchecked : .partial(total: state.size)
        }
        // Never offer another whole backup as the unfinished part of this one.
        if case .partial = progress,
           (try? BackupContainer.isUnfinishedPrefix(partURL(for: state.linkID))) != true { return nil }
        return (LocalCopy(id: name, linkTail: String(state.linkID.suffix(6)), progress: progress, bytes: bytes,
                          modified: Date(timeIntervalSince1970: TimeInterval(payload.modifiedSecs)),
                          directoryInode: UInt64(st.st_ino), files: files), dir)
    }

    /// Startup sweep (P0-A + P0-B + P0-2):
    /// 1. First try to promote any complete file or length==size `.part` to complete copy.
    /// 2. Never delete complete copies.
    /// 3. On ANY read/decode/rename error or indeterminate state, preserve the directory for next retry.
    /// 4. Only delete an incomplete directory when state.json was decoded cleanly, no complete copy exists,
    ///    and `now >= expiresAt`.
    /// 5. Leave a directory alone when it holds any other file, belongs to another link, or its `.part` does not match.
    func cleanOnStartup(now: Date = Date()) {
        guard DataLayout.check(paths.root) == nil,
              let run = try? openRunDirectory(), let names = try? run.entries() else {
            return
        }
        for name in names where name.hasPrefix(Self.dirPrefix) {
            guard inspectDirectory(name, in: run) != nil else { continue }
            let dir = paths.runDir.appendingPathComponent(name, isDirectory: true)
            do {
                let resolved = try resolveDirectory(dir, expectedLinkID: nil, keepsMismatched: true)
                switch resolved {
                case .complete:
                    continue
                case .incomplete(let st, _, _):
                    if let exp = st.expiresAt, now >= exp { removeIncompleteDirectory(for: st.linkID) }
                case .none:
                    // Indeterminate (missing state.json without complete file): preserve rather than blindly delete (P0-2).
                    continue
                }
            } catch {
                // P0-2: Read/rename/stat failure -> preserve intact.
                continue
            }
        }
    }
}
