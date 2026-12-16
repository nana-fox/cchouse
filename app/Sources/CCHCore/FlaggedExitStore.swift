import Darwin
import Foundation

/// Why an exit IP was locally flagged as risky by the user.
public enum FlaggedExitReason: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case kyc = "kyc"
    case banned = "banned"

    public var label: String {
        switch self {
        case .kyc: return "已触发验证（KYC）"
        case .banned: return "已封禁"
        }
    }

    public var shortLabel: String {
        switch self {
        case .kyc: return "已触发验证"
        case .banned: return "已封禁"
        }
    }
}

/// Non-secret local history record for a user-flagged exit IP.
/// Never stores Claude account emails, proxy URIs, or credentials.
public struct FlaggedExitRecord: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var ip: String
    public var reason: FlaggedExitReason
    public var flaggedAt: Date
    public var note: String?
    public var lastEnvName: String?

    public var id: String { ip }

    public init(
        ip: String,
        reason: FlaggedExitReason,
        flaggedAt: Date = Date(),
        note: String? = nil,
        lastEnvName: String? = nil
    ) {
        self.ip = ip
        self.reason = reason
        self.flaggedAt = flaggedAt
        self.note = Self.cleanedOptional(note)
        self.lastEnvName = Self.cleanedOptional(lastEnvName)
    }

    fileprivate static func cleanedOptional(_ raw: String?, limit: Int = 200) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count <= limit ? trimmed : String(trimmed.prefix(limit))
    }
}

public enum FlaggedExitStoreError: Error, Equatable, CustomStringConvertible {
    case invalidIP(String)

    public var description: String {
        switch self {
        case .invalidIP:
            return "出口 IP 地址格式无效"
        }
    }
}

/// Thread-safe persistence for locally flagged exit IPs (`$CCHOUSE_HOME/flagged-exits.json`, mode 0600).
/// Records remain even after the originating environment is deleted, until explicitly cleared by the user.
public final class FlaggedExitStore: @unchecked Sendable {
    private struct FileEnvelope: Codable {
        var version: Int = 1
        var records: [String: FlaggedExitRecord] = [:]
    }

    public let fileURL: URL
    private let lock = NSLock()
    private var records: [String: FlaggedExitRecord] = [:]
    private var corruptionBackup: URL?

    public convenience init(paths: CCHPaths) {
        self.init(fileURL: paths.flaggedExitsFile)
    }

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
        loadInitialState()
    }

    /// Last corrupt `flagged-exits.json` backup path created during load, if any.
    public var lastCorruptionBackup: URL? {
        lock.withLock { corruptionBackup }
    }

    /// Validates and canonicalizes an IPv4 or IPv6 literal; returns `nil` for non-IP strings.
    public static func normalizeIP(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("%"),
              !trimmed.contains("["),
              !trimmed.contains("]") else {
            return nil
        }
        if IPv4.isLiteral(trimmed) {
            return trimmed
        }
        var addr6 = in6_addr()
        guard inet_pton(AF_INET6, trimmed, &addr6) == 1 else {
            return nil
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr6, &buf, socklen_t(buf.count)) != nil else {
            return nil
        }
        let canonical = buf.withUnsafeBufferPointer { ptr -> String? in
            guard let base = ptr.baseAddress else { return nil }
            return String(validatingUTF8: base)
        }
        return canonical?.lowercased()
    }

    @discardableResult
    public func flag(
        ip: String,
        reason: FlaggedExitReason,
        note: String? = nil,
        envName: String? = nil,
        at date: Date = Date()
    ) throws -> FlaggedExitRecord {
        guard let normalized = Self.normalizeIP(ip) else {
            throw FlaggedExitStoreError.invalidIP(ip)
        }
        let record = FlaggedExitRecord(
            ip: normalized,
            reason: reason,
            flaggedAt: date,
            note: note,
            lastEnvName: envName
        )
        return try lock.withLock {
            let previous = records[normalized]
            records[normalized] = record
            do {
                try saveLocked()
                return record
            } catch {
                if let previous {
                    records[normalized] = previous
                } else {
                    records.removeValue(forKey: normalized)
                }
                throw error
            }
        }
    }

    @discardableResult
    public func unflag(ip: String) throws -> Bool {
        guard let normalized = Self.normalizeIP(ip) else { return false }
        return try lock.withLock {
            guard let removed = records.removeValue(forKey: normalized) else {
                return false
            }
            do {
                try saveLocked()
                return true
            } catch {
                records[normalized] = removed
                throw error
            }
        }
    }

    public func record(for ip: String) -> FlaggedExitRecord? {
        guard let normalized = Self.normalizeIP(ip) else { return nil }
        return lock.withLock { records[normalized] }
    }

    public func allRecords() -> [FlaggedExitRecord] {
        lock.withLock {
            records.values.sorted { lhs, rhs in
                if lhs.flaggedAt != rhs.flaggedAt {
                    return lhs.flaggedAt > rhs.flaggedAt
                }
                return lhs.ip < rhs.ip
            }
        }
    }

    private func loadInitialState() {
        lock.withLock {
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                records = [:]
                return
            } catch let error as POSIXError where error.code == .ENOENT {
                records = [:]
                return
            } catch {
                NSLog("cchouse: failed to read flagged-exits.json (\(error.localizedDescription)); using empty history")
                records = [:]
                return
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            do {
                let envelope = try decoder.decode(FileEnvelope.self, from: data)
                guard envelope.version == 1 else {
                    preserveCorruptFileLocked()
                    records = [:]
                    return
                }
                var sanitized: [String: FlaggedExitRecord] = [:]
                for (_, var entry) in envelope.records {
                    guard let normalized = Self.normalizeIP(entry.ip) else {
                        preserveCorruptFileLocked()
                        records = [:]
                        return
                    }
                    entry.ip = normalized
                    entry.note = FlaggedExitRecord.cleanedOptional(entry.note)
                    entry.lastEnvName = FlaggedExitRecord.cleanedOptional(entry.lastEnvName)
                    sanitized[normalized] = entry
                }
                records = sanitized
            } catch {
                preserveCorruptFileLocked()
                records = [:]
            }
        }
    }

    private func saveLocked() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(FileEnvelope(version: 1, records: records))
        try FileOps.writeAtomically(data, to: fileURL, mode: 0o600)
    }

    private func preserveCorruptFileLocked() {
        let fm = FileManager.default
        let parent = fileURL.deletingLastPathComponent()
        let baseName = fileURL.lastPathComponent
        let baseBackup = parent.appendingPathComponent("\(baseName).corrupt")
        let backupURL: URL
        if !fm.fileExists(atPath: baseBackup.path) {
            backupURL = baseBackup
        } else {
            let stamp = Int(Date().timeIntervalSince1970)
            backupURL = parent.appendingPathComponent("\(baseName).corrupt-\(stamp)-\(UUID().uuidString.prefix(6))")
        }
        if Darwin.rename(fileURL.path, backupURL.path) == 0 {
            var st = stat()
            if lstat(backupURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
                _ = chmod(backupURL.path, 0o600)
            }
            corruptionBackup = backupURL
            NSLog("cchouse: corrupt \(baseName) preserved at \(backupURL.lastPathComponent); falling back to empty history")
        } else {
            NSLog("cchouse: corrupt \(baseName) could not be archived (errno \(errno)); falling back to empty history")
        }
    }
}
