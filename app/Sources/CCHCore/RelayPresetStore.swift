import Darwin
import Foundation

/// A saved front-hop relay preset stored under `$CCHOUSE_HOME/secrets/relay-presets/presets.json`.
/// Holds a raw relay URI: NEVER log, print in errors, include in backups, or export in diagnostics.
public struct RelayPreset: Codable, Equatable, Sendable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public var name: String
    public var uri: String
    public var proto: String
    public var endpointLabel: String
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        uri: String,
        proto: String,
        endpointLabel: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.uri = uri
        self.proto = proto
        self.endpointLabel = endpointLabel
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, uri, proto, endpointLabel = "endpoint_label", createdAt = "created_at"
    }

    public var summary: RelayPresetSummary {
        RelayPresetSummary(
            id: id,
            name: name,
            proto: proto,
            endpointLabel: endpointLabel,
            createdAt: createdAt
        )
    }

    /// Always redacts `uri` so accidental string interpolation can never leak credentials.
    public var description: String {
        "RelayPreset(id: \(id.uuidString), name: \(name), proto: \(proto), endpoint: \(endpointLabel))"
    }

    public var debugDescription: String { description }
}

/// Safe public display projection for UI, preferences, and picker menus.
/// Deliberately omits the raw `uri` so views cannot accidentally display or format credentials.
public struct RelayPresetSummary: Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let proto: String
    public let endpointLabel: String
    public let createdAt: Date

    public init(
        id: UUID,
        name: String,
        proto: String,
        endpointLabel: String,
        createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.proto = proto
        self.endpointLabel = endpointLabel
        self.createdAt = createdAt
    }

    public var protoLabel: String {
        RelayPresetStore.protoLabel(for: proto)
    }

    /// Picker label with zero credentials: `<name> · <host:port>`.
    public var pickerLabel: String {
        "\(name) · \(endpointLabel)"
    }

    /// Subtitle for preferences rows: `<Proto> · <host:port>`.
    public var detailLabel: String {
        "\(protoLabel) · \(endpointLabel)"
    }
}

public enum RelayPresetStoreError: Error, Equatable, CustomStringConvertible {
    case emptyName
    case nameTooLong(Int)
    case invalidURI(String)
    case presetNotFound(UUID)
    case capacityExceeded
    case corruptArchiveFailed
    case insecureStorage
    case ioFailure(String)

    public var description: String {
        switch self {
        case .emptyName:
            return "请输入中转预设名称"
        case .nameTooLong(let limit):
            return "预设名称最多 \(limit) 个字"
        case .invalidURI(let reason):
            return "中转链接无效：\(reason)"
        case .presetNotFound:
            return "未找到该前置中转预设"
        case .capacityExceeded:
            return "常用前置中转数量或内容超出上限，请删除不再使用的预设后重试"
        case .corruptArchiveFailed:
            return "无法归档损坏的前置中转预设文件，已保留原件并中止写入"
        case .insecureStorage:
            return "前置中转存储目录或文件权限异常（需为本人所有、非符号链接且目录 0700 / 文件 0600）"
        case .ioFailure(let reason):
            return "无法读写前置中转预设：\(reason)"
        }
    }
}

/// Thread-safe, secret-isolated persistence for reusable two-hop front-relay presets.
/// - `.file`: `$CCHOUSE_HOME/secrets/relay-presets/presets.json` (dir `0700`, file `0600`,
///   descriptor-pinned atomic writes, symlink/hardlink/loose-mode refusal, Time Machine excluded).
/// - `.memory`: XCTest / `CCH_SECRET_STORE=memory` — kept strictly in memory, never writes to disk.
public final class RelayPresetStore: @unchecked Sendable {
    public static let maxNameLength = 40
    public static let currentVersion = 1
    public static let maxFileBytes = 256 * 1024
    private static let fileName = "presets.json"

    private struct FileEnvelope: Codable {
        var version: Int = currentVersion
        var presets: [RelayPreset] = []
    }

    public let kind: SecretStoreKind
    private let root: URL
    public let directory: URL
    public let fileURL: URL

    private let lock = NSLock()
    private var presets: [RelayPreset] = []
    private var corruptionBackup: URL?
    /// Test seam for exercising exclusive rename failures (e.g. `ENOTSUP`).
    internal var renameCorruptEntry: (FileOps.PrivateDirectory, String, String) throws -> Void = { dir, oldName, newName in
        try dir.renameEntryExclusive(from: oldName, to: newName)
    }

    public convenience init(paths: CCHPaths, kind: SecretStoreKind = SecretStorePolicy.choose()) {
        self.init(root: paths.root, kind: kind)
    }

    public init(root: URL, kind: SecretStoreKind = SecretStorePolicy.choose()) {
        self.kind = kind
        self.root = root.standardizedFileURL
        let paths = CCHPaths(root: self.root)
        self.directory = paths.relayPresetsDir
        self.fileURL = paths.relayPresetsFile
        if kind == .file {
            loadInitialState()
        }
    }

    /// Last corrupt `presets.json` backup path created during load, if any.
    public var lastCorruptionBackup: URL? {
        lock.withLock { corruptionBackup }
    }

    // MARK: - Formatting Helpers

    public static func protoCode(for proto: NodeSpec.Proto) -> String {
        switch proto {
        case .shadowsocks: return "ss"
        case .socks5, .http, .vless, .vmess, .trojan, .hysteria2: return proto.rawValue
        }
    }

    public static func protoLabel(for code: String) -> String {
        switch code.lowercased() {
        case "ss", "shadowsocks": return NodeSpec.Proto.shadowsocks.label
        case "socks5": return NodeSpec.Proto.socks5.label
        case "http": return NodeSpec.Proto.http.label
        case "vless": return NodeSpec.Proto.vless.label
        case "vmess": return NodeSpec.Proto.vmess.label
        case "trojan": return NodeSpec.Proto.trojan.label
        case "hysteria2": return NodeSpec.Proto.hysteria2.label
        default: return code.uppercased()
        }
    }

    /// Redacted `host:port` ONLY — zero credentials, userinfo, query parameters, or fragments.
    public static func endpointLabel(for spec: NodeSpec) -> String {
        let host = spec.host.contains(":") ? "[\(spec.host)]" : spec.host
        return "\(host):\(spec.port)"
    }

    /// Non-secret default display name derived from a parsed relay node (never includes credentials).
    public static func suggestedName(for spec: NodeSpec, existingNames: [String] = []) -> String {
        let base = "\(spec.proto.label) · \(spec.host)"
        let clampedBase = base.count <= maxNameLength ? base : String(base.prefix(maxNameLength))
        if !existingNames.contains(where: { $0.caseInsensitiveCompare(clampedBase) == .orderedSame }) {
            return clampedBase
        }
        var n = 2
        while true {
            let suffix = " (\(n))"
            let prefixLimit = max(1, maxNameLength - suffix.count)
            let candidate = String(clampedBase.prefix(prefixLimit)) + suffix
            if !existingNames.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                return candidate
            }
            n += 1
        }
    }

    public static func validateName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RelayPresetStoreError.emptyName }
        guard trimmed.count <= maxNameLength else { throw RelayPresetStoreError.nameTooLong(maxNameLength) }
        return trimmed
    }

    // MARK: - Public API

    /// Returns safe, credential-free summaries sorted newest-first.
    public func listSummaries() -> [RelayPresetSummary] {
        lock.withLock {
            Self.sorted(presets).map(\.summary)
        }
    }

    /// Reloads presets from disk (in `.file` mode) and returns full presets.
    /// Throws `.insecureStorage` on symlink, hardlink, wrong owner, loose mode, or oversized file.
    /// Corrupt JSON is archived as `presets.json.corrupt` (mode `0600`) and falls back to `[]`;
    /// if archiving fails, throws `.corruptArchiveFailed` while keeping the original file and cache intact.
    public func loadPresets() throws -> [RelayPreset] {
        try lock.withLock {
            if kind == .memory {
                return Self.sorted(presets)
            }
            let loaded = try readFromDiskLocked(failOnArchiveError: true)
            presets = loaded
            return Self.sorted(loaded)
        }
    }

    /// Looks up the raw relay URI for a preset ID so callers can pass it directly into
    /// `NodeWizard` / `ProxySecret`. Never log or format the returned string for display.
    public func uri(for id: UUID) throws -> String? {
        try lock.withLock {
            if kind == .file {
                presets = try readFromDiskLocked(failOnArchiveError: true)
            }
            return presets.first(where: { $0.id == id })?.uri
        }
    }

    /// Validates `name` and `uri` via `NodeURI.parse`, enforces `maxFileBytes`, then saves a new preset.
    @discardableResult
    public func save(name: String, uri: String, at date: Date = Date()) throws -> RelayPresetSummary {
        let validName = try Self.validateName(name)
        let normalizedURI = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let spec: NodeSpec
        switch NodeURI.parse(normalizedURI) {
        case .success(let parsed):
            if let reason = parsed.unsupportedReason {
                throw RelayPresetStoreError.invalidURI(reason)
            }
            spec = parsed
        case .failure(let error):
            throw RelayPresetStoreError.invalidURI(error.description)
        }

        let preset = RelayPreset(
            id: UUID(),
            name: validName,
            uri: normalizedURI,
            proto: Self.protoCode(for: spec.proto),
            endpointLabel: Self.endpointLabel(for: spec),
            createdAt: date
        )

        return try lock.withLock {
            if kind == .memory {
                var candidate = presets
                candidate.append(preset)
                _ = try Self.encodeBounded(candidate)
                presets = candidate
                return preset.summary
            }
            let dir = try ensurePresetsDirectoryLocked()
            var current = try readPresets(in: dir, failOnArchiveError: true)
            current.append(preset)
            try writePresets(current, in: dir)
            presets = current
            return preset.summary
        }
    }

    @discardableResult
    public func rename(id: UUID, to newName: String) throws -> RelayPresetSummary {
        let validName = try Self.validateName(newName)
        return try lock.withLock {
            if kind == .memory {
                var candidate = presets
                guard let idx = candidate.firstIndex(where: { $0.id == id }) else {
                    throw RelayPresetStoreError.presetNotFound(id)
                }
                candidate[idx].name = validName
                _ = try Self.encodeBounded(candidate)
                presets = candidate
                return candidate[idx].summary
            }
            let dir = try ensurePresetsDirectoryLocked()
            var current = try readPresets(in: dir, failOnArchiveError: true)
            guard let idx = current.firstIndex(where: { $0.id == id }) else {
                throw RelayPresetStoreError.presetNotFound(id)
            }
            current[idx].name = validName
            try writePresets(current, in: dir)
            presets = current
            return current[idx].summary
        }
    }

    @discardableResult
    public func delete(id: UUID) throws -> Bool {
        try lock.withLock {
            if kind == .memory {
                guard let idx = presets.firstIndex(where: { $0.id == id }) else { return false }
                presets.remove(at: idx)
                return true
            }
            guard let dir = try openPresetsDirectoryLocked(create: false) else {
                presets = []
                return false
            }
            var current = try readPresets(in: dir, failOnArchiveError: true)
            guard let idx = current.firstIndex(where: { $0.id == id }) else {
                presets = current
                return false
            }
            current.remove(at: idx)
            try writePresets(current, in: dir)
            presets = current
            return true
        }
    }

    // MARK: - Private Disk Helpers

    private static func sorted(_ list: [RelayPreset]) -> [RelayPreset] {
        list.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func encodeBounded(_ items: [RelayPreset]) throws -> Data {
        let data: Data
        do {
            data = try makeEncoder().encode(FileEnvelope(version: currentVersion, presets: items))
        } catch {
            throw RelayPresetStoreError.ioFailure(error.localizedDescription)
        }
        guard data.count <= maxFileBytes else {
            throw RelayPresetStoreError.capacityExceeded
        }
        return data
    }

    private func loadInitialState() {
        lock.withLock {
            do {
                presets = try readFromDiskLocked(failOnArchiveError: false)
            } catch {
                // Never log raw error contents that could carry unexpected path/file text.
                NSLog("cchouse: relay preset store could not be loaded; starting with empty list")
                presets = []
            }
        }
    }

    private func readFromDiskLocked(failOnArchiveError: Bool) throws -> [RelayPreset] {
        guard let dir = try openPresetsDirectoryLocked(create: false) else {
            return []
        }
        return try readPresets(in: dir, failOnArchiveError: failOnArchiveError)
    }

    private func ensurePresetsDirectoryLocked() throws -> FileOps.PrivateDirectory {
        guard let dir = try openPresetsDirectoryLocked(create: true) else {
            throw RelayPresetStoreError.ioFailure("无法打开预设目录")
        }
        return dir
    }

    private func openPresetsDirectoryLocked(create: Bool) throws -> FileOps.PrivateDirectory? {
        do {
            guard let rootDir = try FileOps.PrivateDirectory.openTrustedRoot(root, create: create) else {
                return nil
            }
            if create {
                let secretsDir = try rootDir.ensureDirectory("secrets", mode: 0o700)
                let presetsDir = try secretsDir.ensureDirectory("relay-presets", mode: 0o700)
                presetsDir.excludeFromBackup()
                return presetsDir
            }
            guard let secretsDir = try rootDir.openDirectory("secrets", mode: 0o700) else {
                return nil
            }
            return try secretsDir.openDirectory("relay-presets", mode: 0o700)
        } catch is FileOps.PrivateDirectoryError {
            throw RelayPresetStoreError.insecureStorage
        } catch {
            throw RelayPresetStoreError.ioFailure(error.localizedDescription)
        }
    }

    private func readPresets(in dir: FileOps.PrivateDirectory, failOnArchiveError: Bool) throws -> [RelayPreset] {
        let data: Data?
        do {
            data = try dir.readPrivate(Self.fileName, limit: Self.maxFileBytes, mode: 0o600)
        } catch is FileOps.PrivateDirectoryError {
            throw RelayPresetStoreError.insecureStorage
        } catch {
            throw RelayPresetStoreError.ioFailure(error.localizedDescription)
        }
        guard let data else { return [] }

        do {
            let envelope = try Self.makeDecoder().decode(FileEnvelope.self, from: data)
            guard envelope.version == Self.currentVersion else {
                try handleCorruptFileLocked(in: dir, failOnArchiveError: failOnArchiveError)
                return []
            }
            var sanitized: [RelayPreset] = []
            sanitized.reserveCapacity(envelope.presets.count)
            for item in envelope.presets {
                let normalizedURI = item.uri.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let name = try? Self.validateName(item.name),
                      case .success(let spec) = NodeURI.parse(normalizedURI),
                      spec.unsupportedReason == nil else {
                    try handleCorruptFileLocked(in: dir, failOnArchiveError: failOnArchiveError)
                    return []
                }
                sanitized.append(RelayPreset(
                    id: item.id,
                    name: name,
                    uri: normalizedURI,
                    proto: Self.protoCode(for: spec.proto),
                    endpointLabel: Self.endpointLabel(for: spec),
                    createdAt: item.createdAt
                ))
            }
            return sanitized
        } catch let error as RelayPresetStoreError {
            throw error
        } catch {
            try handleCorruptFileLocked(in: dir, failOnArchiveError: failOnArchiveError)
            return []
        }
    }

    private func handleCorruptFileLocked(in dir: FileOps.PrivateDirectory, failOnArchiveError: Bool) throws {
        do {
            try preserveCorruptFileLocked(in: dir)
        } catch {
            NSLog("cchouse: corrupt presets.json could not be archived; preserving original file")
            if failOnArchiveError {
                throw RelayPresetStoreError.corruptArchiveFailed
            }
        }
    }

    private func writePresets(_ items: [RelayPreset], in dir: FileOps.PrivateDirectory) throws {
        let data = try Self.encodeBounded(items)
        do {
            try dir.writePrivate(data, to: Self.fileName, mode: 0o600)
        } catch is FileOps.PrivateDirectoryError {
            throw RelayPresetStoreError.insecureStorage
        } catch {
            throw RelayPresetStoreError.ioFailure(error.localizedDescription)
        }
    }

    /// Atomically renames a verified-private `0600` corrupt `presets.json` via the pinned directory
    /// descriptor without overwriting any existing backup (case-insensitive safe on APFS).
    private func preserveCorruptFileLocked(in dir: FileOps.PrivateDirectory) throws {
        let existing = try dir.entries()
        let baseBackup = "\(Self.fileName).corrupt"
        let stamp = Int(Date().timeIntervalSince1970)

        func collides(_ candidate: String) -> Bool {
            existing.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame }
        }

        for attempt in 0..<64 {
            let candidate = attempt == 0
                ? baseBackup
                : "\(baseBackup)-\(stamp)-\(UUID().uuidString.prefix(6))"
            if collides(candidate) { continue }
            do {
                try renameCorruptEntry(dir, Self.fileName, candidate)
                corruptionBackup = directory.appendingPathComponent(candidate)
                NSLog("cchouse: corrupt presets.json preserved as \(candidate); falling back to empty presets")
                return
            } catch let error as FileOps.POSIXError where error.code == EEXIST {
                continue
            }
        }
        throw RelayPresetStoreError.corruptArchiveFailed
    }
}
