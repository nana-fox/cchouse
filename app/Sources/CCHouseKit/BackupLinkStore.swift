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

struct BackupLinkStore: Sendable {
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

    /// Distinguishes three outcomes (P1-A):
    /// - `.missing`: file is absent (`ENOENT`), or belongs to a different account instance (`machineIdB64` mismatch).
    /// - `.loaded(record)`: valid v1 record for this account instance.
    /// - `.unreadable`: I/O / permission / non-regular-file error, or JSON decode failure / unknown version.
    func read(_ id: AccountID, expectedMachineIDB64: String? = nil) -> BackupLinkReadResult {
        let url = paths.backupLinkSecret(id)
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .missing : .unreadable
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return .unreadable
        }
        guard let data = try? Data(contentsOf: url),
              let rec = try? Self.makeDecoder().decode(BackupLinkRecord.self, from: data),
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
        var dir = paths.backupLinkSecretsDir
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(dir.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? dir.setResourceValues(rv)

        let data = try Self.makeEncoder().encode(record)
        let dest = paths.backupLinkSecret(id)
        try FileOps.writeAtomically(data, to: dest, mode: 0o600)
    }

    func unlinkRaw(_ id: AccountID) throws {
        let dest = paths.backupLinkSecret(id)
        if unlink(dest.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Used by `AccountStore.settleDelete`: removes the link secret only when its recorded
    /// stable `accountMachineIDB64` matches the deleted account instance. Propagates I/O errors
    /// so the delete transaction retries cleanly.
    func deleteIfMatches(_ id: AccountID, machineIdB64: String) throws {
        let dest = paths.backupLinkSecret(id)
        let fd = Darwin.open(dest.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return
        }
        close(fd)
        let data = try Data(contentsOf: dest)
        guard let rec = try? Self.makeDecoder().decode(BackupLinkRecord.self, from: data),
              rec.version == BackupLinkRecord.currentVersion else {
            // Unreadable or unknown version: keep intact rather than blindly deleting.
            return
        }
        guard rec.accountMachineIDB64 == machineIdB64 else { return }
        try unlinkRaw(id)
    }

    /// Removes expired `active` entries on startup. Never clears `activationPending`
    /// before server reconciliation (P1-D). Never deletes on read/decode failure.
    func sweepExpired(now: Date = Date()) {
        guard DataLayout.check(paths.root) == nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.backupLinkSecretsDir.path) else {
            return
        }
        for name in names where name.hasSuffix(".json") {
            let rawID = String(name.dropLast(".json".count))
            guard let id = AccountID(rawID), var rec = load(id) else { continue }
            var changed = false
            if let active = rec.active, now >= active.expiresAt {
                rec.active = nil
                changed = true
            }
            if !changed { continue }
            let dest = paths.backupLinkSecret(id)
            if rec.active == nil && rec.activationPending == nil {
                _ = unlink(dest.path)
            } else if let data = try? Self.makeEncoder().encode(rec) {
                try? FileOps.writeAtomically(data, to: dest, mode: 0o600)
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
        switch probeFile(at: url) {
        case .missing:
            return nil
        case .unreadable:
            throw POSIXError(.EACCES)
        case .regular:
            let data = try Data(contentsOf: url)
            return try Self.makeDecoder().decode(DownloadState.self, from: data)
        }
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

    private func resolveDirectory(_ dir: URL, expectedLinkID: String?) throws -> ResolvedLocalState {
        let complete = dir.appendingPathComponent(Self.completeFileName)
        let part = dir.appendingPathComponent(Self.partFileName)
        let stateFile = dir.appendingPathComponent(Self.stateFileName)

        let completeProbe = probeFile(at: complete)
        let state = try loadStateThrowing(at: stateFile)
        if let expectedLinkID, let st = state, st.linkID != expectedLinkID {
            return .none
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
                throw POSIXError(.EIO)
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
                        st.corrupt = true
                        try saveState(st)
                        try truncatePartToZero(for: st.linkID)
                        return .incomplete(state: st, partURL: part, currentBytes: 0)
                    }
                } else if partLen > expectedSize {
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
        guard rename(part.path, complete.path) == 0 else {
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

    /// Removes an incomplete download directory ONLY when `complete` is confirmed absent (`ENOENT`).
    /// P0-2: If `complete` exists or cannot be stat'd, preserve the directory.
    func removeIncompleteDirectory(for linkID: String) {
        let complete = completeURL(for: linkID)
        guard probeFile(at: complete) == .missing else { return }
        try? FileManager.default.removeItem(at: directoryURL(for: linkID))
    }

    /// P0-1: Delete ONLY the specific complete copies for the restored link and any links
    /// explicitly replaced during the restore sheet session. All other complete copies stay untouched.
    func removeCompleteCopies(for linkIDs: Set<String>) {
        for linkID in linkIDs {
            let dir = directoryURL(for: linkID)
            if case .regular = probeFile(at: dir.appendingPathComponent(Self.completeFileName)) {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    /// Startup sweep (P0-A + P0-B + P0-2):
    /// 1. First try to promote any complete file or length==size `.part` to complete copy.
    /// 2. Never delete complete copies.
    /// 3. On ANY read/decode/rename error or indeterminate state, preserve the directory for next retry.
    /// 4. Only delete an incomplete directory when state.json was decoded cleanly, no complete copy exists,
    ///    and `now >= expiresAt`.
    func cleanOnStartup(now: Date = Date()) {
        guard DataLayout.check(paths.root) == nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.runDir.path) else {
            return
        }
        for name in names where name.hasPrefix(Self.dirPrefix) {
            let dir = paths.runDir.appendingPathComponent(name, isDirectory: true)
            do {
                let resolved = try resolveDirectory(dir, expectedLinkID: nil)
                switch resolved {
                case .complete:
                    continue
                case .incomplete(let st, _, _):
                    if let exp = st.expiresAt, now >= exp,
                       probeFile(at: dir.appendingPathComponent(Self.completeFileName)) == .missing {
                        try? FileManager.default.removeItem(at: dir)
                    }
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

// MARK: - Host-Only Upload Breakpoint Store

struct BackupLinkUploadState: Codable, Equatable, Sendable {
    var linkID: String
    var uploadURL: String
    var size: UInt64
    var sha256: String
    var uploadedBytes: UInt64
    var chunkSize: UInt64
    var uploadExpiresAt: Date

    enum CodingKeys: String, CodingKey {
        case linkID = "link_id"
        case uploadURL = "upload_url"
        case size
        case sha256
        case uploadedBytes = "uploaded_bytes"
        case chunkSize = "chunk_size"
        case uploadExpiresAt = "upload_expires_at"
    }
}

/// Persists chunked-upload breakpoint state in the host-only upload staging directory (`0600`, `O_NOFOLLOW`).
/// Never stores `revoke_token` (credentials stay strictly in `$CCHOUSE_HOME/secrets/`).
enum BackupLinkUploadStore {
    static let stateFileName = "upload-state.json"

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

    static func stateURL(in dir: URL) -> URL {
        dir.appendingPathComponent(stateFileName)
    }

    static func save(_ state: BackupLinkUploadState, in dir: URL) throws {
        var dirStat = stat()
        guard lstat(dir.path, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else {
            throw POSIXError(.ENOTDIR)
        }
        let dest = stateURL(in: dir)
        var existing = stat()
        if lstat(dest.path, &existing) == 0, (existing.st_mode & S_IFMT) != S_IFREG {
            throw POSIXError(.ELOOP)
        }
        let data = try makeEncoder().encode(state)
        try FileOps.writeAtomically(data, to: dest, mode: 0o600)
    }

    static func load(in dir: URL) -> BackupLinkUploadState? {
        let url = stateURL(in: dir)
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let len = Int(min(st.st_size, 1_048_576))
        guard len > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: len)
        var total = 0
        while total < len {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: total), len - total)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            total += n
        }
        guard total == len else { return nil }
        return try? makeDecoder().decode(BackupLinkUploadState.self, from: Data(buf))
    }

    static func clear(in dir: URL) {
        let dest = stateURL(in: dir)
        _ = unlink(dest.path)
    }
}
