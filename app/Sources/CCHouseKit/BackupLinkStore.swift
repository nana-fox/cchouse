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
    var accountGeneration: UInt64
    var accountMachineIDB64: String
    var active: ActiveLink?
    var activationPending: ActivationPending?

    enum CodingKeys: String, CodingKey {
        case version
        case accountGeneration = "account_generation"
        case accountMachineIDB64 = "account_machine_id_b64"
        case active
        case activationPending = "activation_pending"
    }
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

    func load(_ id: AccountID) -> BackupLinkRecord? {
        let url = paths.backupLinkSecret(id)
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard let data = try? Data(contentsOf: url),
              let rec = try? Self.makeDecoder().decode(BackupLinkRecord.self, from: data),
              rec.version == BackupLinkRecord.currentVersion else {
            return nil
        }
        return rec
    }

    func save(_ record: BackupLinkRecord, for id: AccountID, store: AccountStore) throws {
        try store.ensureLayout()
        if record.active == nil && record.activationPending == nil {
            try delete(id, store: store)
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

    func delete(_ id: AccountID, store: AccountStore) throws {
        try store.ensureLayout()
        let dest = paths.backupLinkSecret(id)
        if unlink(dest.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Used by `AccountStore.settleDelete`: removes the link secret only when its recorded
    /// account generation and machine identifier match the deleted account instance.
    func deleteIfMatches(_ id: AccountID, generation: UInt64, machineIdB64: String) throws {
        guard let rec = load(id) else { return }
        guard rec.accountGeneration == generation && rec.accountMachineIDB64 == machineIdB64 else { return }
        let dest = paths.backupLinkSecret(id)
        if unlink(dest.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Removes expired `active` entries on startup. Never clears `activationPending`
    /// before server reconciliation (P1-D).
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

    func loadState(linkID: String) -> DownloadState? {
        loadState(at: stateURL(for: linkID))
    }

    private func loadState(at url: URL) -> DownloadState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.makeDecoder().decode(DownloadState.self, from: data)
    }

    func saveState(_ state: DownloadState) throws {
        _ = try ensureDirectory(for: state.linkID)
        let data = try Self.makeEncoder().encode(state)
        try FileOps.writeAtomically(data, to: stateURL(for: state.linkID), mode: 0o600)
    }

    func fileSize(at url: URL) -> UInt64? {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return UInt64(max(st.st_size, 0))
    }

    func ensureZeroPartFile(for linkID: String) throws {
        _ = try ensureDirectory(for: linkID)
        let part = partURL(for: linkID)
        if fileSize(at: part) != nil {
            _ = chmod(part.path, 0o600)
            return
        }
        let fd = Darwin.open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 {
            _ = fchmod(fd, 0o600)
            _ = fsync(fd)
            close(fd)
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
        _ = fchmod(fd, 0o600)
        _ = fsync(fd)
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
    func resolveLocalState(for linkID: String) throws -> ResolvedLocalState {
        let dir = directoryURL(for: linkID)
        return try resolveDirectory(dir, expectedLinkID: linkID)
    }

    private func resolveDirectory(_ dir: URL, expectedLinkID: String?) throws -> ResolvedLocalState {
        let complete = dir.appendingPathComponent(Self.completeFileName)
        let part = dir.appendingPathComponent(Self.partFileName)
        let stateFile = dir.appendingPathComponent(Self.stateFileName)

        let state = loadState(at: stateFile)
        if let expectedLinkID, let st = state, st.linkID != expectedLinkID {
            return .none
        }

        // Step 1a: Already-renamed complete copy.
        if fileSize(at: complete) != nil {
            _ = chmod(complete.path, 0o600)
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
                // Corrupt complete file on disk -> remove it and fall through.
                _ = unlink(complete.path)
            } else {
                return .complete(complete)
            }
        }

        guard var st = state else { return .none }

        // Step 1b: `.part` length check and promotion if length == size.
        if let partLen = fileSize(at: part) {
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
        } else {
            // Only state.json without .part -> rebuild zero-byte .part (P0-B).
            try ensureZeroPartFile(for: st.linkID)
            return .incomplete(state: st, partURL: part, currentBytes: 0)
        }
    }

    func promotePartToComplete(dir: URL, state: inout DownloadState) throws {
        let part = dir.appendingPathComponent(Self.partFileName)
        let complete = dir.appendingPathComponent(Self.completeFileName)
        _ = chmod(part.path, 0o600)
        guard rename(part.path, complete.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = chmod(complete.path, 0o600)
        // P0-B: strip download_token once promoted to complete copy.
        state.downloadToken = nil
        state.corrupt = false
        try saveState(state)
    }

    /// Removes an incomplete download directory (e.g. on 410/404 when no complete copy exists).
    func removeIncompleteDirectory(for linkID: String) {
        let complete = completeURL(for: linkID)
        guard fileSize(at: complete) == nil else { return }
        try? FileManager.default.removeItem(at: directoryURL(for: linkID))
    }

    /// P0-A: Complete copies are deleted ONLY after a restore succeeds
    /// (either from this copy or after switching to another source and succeeding).
    func removeAllCompleteCopies() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: paths.runDir.path) else { return }
        for name in names where name.hasPrefix(Self.dirPrefix) {
            let dir = paths.runDir.appendingPathComponent(name, isDirectory: true)
            let complete = dir.appendingPathComponent(Self.completeFileName)
            if fileSize(at: complete) != nil {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    /// Startup sweep (P0-A + P0-B):
    /// 1. First check if any complete file or length==size `.part` can be promoted to complete copy.
    /// 2. Never delete complete copies by age.
    /// 3. Only clean incomplete directories that are expired or have corrupt/missing state.json.
    func cleanOnStartup(now: Date = Date()) {
        guard DataLayout.check(paths.root) == nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: paths.runDir.path) else {
            return
        }
        for name in names where name.hasPrefix(Self.dirPrefix) {
            let dir = paths.runDir.appendingPathComponent(name, isDirectory: true)
            if let resolved = try? resolveDirectory(dir, expectedLinkID: nil) {
                switch resolved {
                case .complete:
                    // P0-A: Never delete complete copies on startup.
                    continue
                case .incomplete(let st, _, _):
                    if let exp = st.expiresAt, now >= exp {
                        try? FileManager.default.removeItem(at: dir)
                    }
                case .none:
                    try? FileManager.default.removeItem(at: dir)
                }
            } else {
                // Unreadable/corrupt state -> clean only if no complete file exists.
                if fileSize(at: dir.appendingPathComponent(Self.completeFileName)) == nil {
                    try? FileManager.default.removeItem(at: dir)
                }
            }
        }
    }
}
