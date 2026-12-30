import CCHCore
import Darwin
import Foundation

struct PluginIndexState: Codable {
    let version: Int
    let indexVersion: Int?
    let serial: UInt64
    let payloadSHA256: String
    let issuedAt: String

    var effectiveIndexVersion: Int { indexVersion ?? 1 }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version, indexVersion = "index_version", serial, payloadSHA256 = "payload_sha256", issuedAt = "issued_at"
    }

    init(_ index: PluginIndex) {
        version = 1
        indexVersion = index.version == 1 ? nil : index.version
        serial = index.serial
        payloadSHA256 = index.payloadSHA256
        issuedAt = index.issuedAt
    }

    init(from decoder: Decoder) throws {
        let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        indexVersion = try fields.decodeIfPresent(Int.self, forKey: .indexVersion)
        serial = try fields.decode(UInt64.self, forKey: .serial)
        payloadSHA256 = try fields.decode(String.self, forKey: .payloadSHA256)
        issuedAt = try fields.decode(String.self, forKey: .issuedAt)
        guard version == 1, indexVersion.map({ $0 == 1 || $0 == 2 }) ?? true,
              serial >= 1, PluginRules.validDigest(payloadSHA256), PluginIndex.date(issuedAt) != nil
        else { throw PluginStoreError.indexStateCorrupt }
    }

    func matches(_ index: PluginIndex) -> Bool {
        serial == index.serial && payloadSHA256 == index.payloadSHA256 && effectiveIndexVersion == index.version
    }

    func canAccept(_ index: PluginIndex) -> Bool {
        if index.serial > serial { return true }
        if index.serial < serial { return false }
        if matches(index) { return true }
        guard effectiveIndexVersion == 1, index.version == 2,
              let previousIssued = PluginIndex.date(issuedAt) else { return false }
        return index.issued >= previousIssued
    }
}

struct PluginLibrary: Codable, Equatable, Sendable {
    static let maxBytes = 1024 * 1024
    let version: Int
    var plugins: [Entry]

    private enum CodingKeys: String, CodingKey, CaseIterable { case version, plugins }

    init() { version = 1; plugins = [] }

    init(from decoder: Decoder) throws {
        let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        plugins = try fields.decode([Entry].self, forKey: .plugins)
        guard version == 1, Set(plugins.map(\.id)).count == plugins.count
        else { throw PluginStoreError.settingsUnreadable }
    }

    struct Entry: Codable, Equatable, Sendable {
        enum Source: String, Codable, Sendable { case official, local }
        enum State: String, Codable, Sendable { case installed, removing }

        let id: String
        let version: String
        let name: String
        let description: String?
        let sha256: String
        let treeSHA256: String
        let entry: String
        let source: Source
        var state: State
        let installedAt: String
        var pendingAccounts: [AccountID]?

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case id, version, name, description, sha256, treeSHA256 = "tree_sha256", entry, source, state
            case installedAt = "installed_at", pendingAccounts = "pending_accounts"
        }

        init(manifest: PluginManifest, sha256: String, treeSHA256: String, source: Source, now: Date) {
            id = manifest.id
            version = manifest.version
            name = manifest.name
            description = manifest.description
            self.sha256 = sha256
            self.treeSHA256 = treeSHA256
            entry = manifest.entry
            self.source = source
            state = .installed
            installedAt = PluginIndex.timestamp(now)
        }

        init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            version = try fields.decode(String.self, forKey: .version)
            name = try fields.decode(String.self, forKey: .name)
            description = try fields.decodeIfPresent(String.self, forKey: .description)
            sha256 = try fields.decode(String.self, forKey: .sha256)
            treeSHA256 = try fields.decode(String.self, forKey: .treeSHA256)
            entry = try fields.decode(String.self, forKey: .entry)
            source = try fields.decode(Source.self, forKey: .source)
            state = try fields.decode(State.self, forKey: .state)
            installedAt = try fields.decode(String.self, forKey: .installedAt)
            pendingAccounts = try fields.decodeIfPresent([AccountID].self, forKey: .pendingAccounts)
            guard PluginRules.validMetadata(id: id, name: name, version: version, description: description),
                  PluginRules.validDigest(sha256), PluginRules.validDigest(treeSHA256),
                  PluginRules.pathComponents(entry) != nil, PluginIndex.date(installedAt) != nil,
                  pendingAccounts.map({ state == .removing && Array(Set($0)).sorted() == $0 }) ?? true
            else { throw PluginStoreError.settingsUnreadable }
        }
    }
}

struct AccountPluginSettings: Codable, Equatable, Sendable {
    enum ReadResult: Equatable, Sendable {
        case missing
        case available(AccountPluginSettings)
        case unreadable
    }

    struct Intent: Codable, Equatable, Sendable {
        let enabled: Bool

        private enum CodingKeys: String, CodingKey, CaseIterable { case enabled }

        init(enabled: Bool) { self.enabled = enabled }

        init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            enabled = try fields.decode(Bool.self, forKey: .enabled)
        }
    }

    let version: Int
    let accountInstanceUUID: UUID
    var plugins: [String: Intent]

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version, accountInstanceUUID = "account_instance_uuid", plugins
    }

    init(accountInstanceUUID: UUID = UUID()) {
        version = 1
        self.accountInstanceUUID = accountInstanceUUID
        plugins = [:]
    }

    init(from decoder: Decoder) throws {
        let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        let rawUUID = try fields.decode(String.self, forKey: .accountInstanceUUID)
        plugins = try fields.decode([String: Intent].self, forKey: .plugins)
        guard version == 1, rawUUID.utf8.count == 36, let uuid = UUID(uuidString: rawUUID),
              plugins.keys.allSatisfy(PluginRules.validID) else { throw PluginStoreError.settingsUnreadable }
        accountInstanceUUID = uuid
    }

    /// The two unreadable cases keep every file. Only ENOENT is absence.
    enum Inspection: Equatable, Sendable {
        case missing
        case available(AccountPluginSettings)
        /// The file or a directory above it cannot be opened or read, or has another owner or mode.
        case permissionDenied
        /// The bytes of a private regular file, or nil for another file type or an oversized file.
        case corrupt(Data?)
    }

    static func read(_ account: AccountID, in paths: CCHPaths) -> ReadResult {
        switch inspect(account, in: paths) {
        case .missing: return .missing
        case .available(let settings): return .available(settings)
        case .permissionDenied, .corrupt: return .unreadable
        }
    }

    static func inspect(_ account: AccountID, in paths: CCHPaths) -> Inspection {
        let directory: PluginDirectory
        do {
            guard let root = try PluginDirectory.openTrustedRoot(paths.root),
                  let accounts = try root.openDirectory(paths.accountsDir.lastPathComponent),
                  let opened = try accounts.openDirectory(account.rawValue) else { return .missing }
            directory = opened
        } catch { return .permissionDenied }
        let name = paths.accountPluginsFile(account).lastPathComponent
        let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: return .missing
            case ELOOP: return .corrupt(nil)
            default: return .permissionDenied
            }
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let info = try? PluginFiles.stat(fd) else { return .permissionDenied }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return .corrupt(nil) }
        guard info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600 else { return .permissionDenied }
        guard info.st_size <= PluginLibrary.maxBytes else { return .corrupt(nil) }
        guard let data = try? file.read(upToCount: PluginLibrary.maxBytes + 1) ?? Data(),
              data.count == info.st_size else { return .permissionDenied }
        guard let settings = try? PluginJSON.decode(Self.self, from: data, limit: PluginLibrary.maxBytes) else {
            return .corrupt(data)
        }
        return .available(settings)
    }

    /// A damaged file may still name its instance. This is a claim, which the account store
    /// accepts only when every credential of the account agrees with it.
    static func claimedInstance(in data: Data) -> UUID? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object[CodingKeys.accountInstanceUUID.rawValue] as? String, raw.utf8.count == 36 else { return nil }
        return UUID(uuidString: raw)
    }

    /// Keeps the confirmed damaged bytes in the account directory under a name nothing reads.
    static func preserveDamaged(_ data: Data, account: AccountID, in paths: CCHPaths) throws {
        guard let root = try PluginDirectory.openTrustedRoot(paths.root),
              let accounts = try root.openDirectory(paths.accountsDir.lastPathComponent),
              let directory = try accounts.openDirectory(account.rawValue) else {
            throw PluginControlError.writeFailed
        }
        let name = paths.accountPluginsFile(account).lastPathComponent + ".damaged-" + UUID().uuidString
        try directory.writePrivate(data, to: name)
    }

    func write(_ account: AccountID, in paths: CCHPaths) throws {
        guard let root = try PluginDirectory.openTrustedRoot(paths.root),
              let accounts = try root.openDirectory(paths.accountsDir.lastPathComponent),
              let directory = try accounts.openDirectory(account.rawValue) else {
            throw PluginControlError.writeFailed
        }
        let encoded = try JSONEncoder().encode(self)
        guard encoded.count <= PluginLibrary.maxBytes else { throw PluginControlError.writeFailed }
        try directory.writePrivate(encoded, to: paths.accountPluginsFile(account).lastPathComponent)
    }
}

/// Why an account with unreadable extension settings cannot be deleted yet.
enum PluginSettingsFault: Error, Equatable, LocalizedError {
    case permissionDenied
    case unprovable
    case repairRequired
    case changed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "此环境的扩展设置没有读取权限。原文件已保留，未清理任何扩展数据。"
                + "请在访达中将该文件恢复为仅本人可读写后重试。"
        case .unprovable:
            return "此环境的扩展设置已损坏，且无法确认剩余的扩展凭据属于此环境。"
                + "原文件已保留，未清理任何扩展数据。请用备份替换该文件后重试。"
        case .repairRequired: return "此环境的扩展设置已损坏，请先修复再删除。"
        case .changed: return "扩展设置在确认后发生了变化，未做修复。请重新删除。"
        }
    }

    var deleteFailure: String { "删除失败：" + (errorDescription ?? "") }
}

/// Separate from the strict v1 library. All reads and writes share its lease.
struct PluginRollbackStore: Codable, Sendable {
    struct Record: Codable, Equatable, Sendable {
        let replacedSHA256: String
        let previous: PluginLibrary.Entry
        let updatedAt: String

        enum CodingKeys: String, CodingKey {
            case replacedSHA256 = "replaced_sha256", previous, updatedAt = "updated_at"
        }

        func matches(_ current: PluginLibrary.Entry) -> Bool {
            current.state == .installed && current.source == .official && current.sha256 == replacedSHA256
                && previous.id == current.id && previous.state == .installed && previous.sha256 != replacedSHA256
                && PluginIndex.date(updatedAt) != nil
        }
    }

    private static let file = "rollback.json"
    private var version = 1
    var entries: [String: Record] = [:]

    static func read(_ lease: PluginArtifactStore.LibraryLease) throws -> Self {
        guard let data = try lease.directory.readPrivate(file, limit: PluginLibrary.maxBytes) else { return Self() }
        if let store = try? PluginJSON.decode(Self.self, from: data, limit: PluginLibrary.maxBytes),
           store.version == 1 { return store }

        // Only a complete, private read can establish invalid content. Keep the latest
        // unreadable format under the same library lease before allowing a fresh record.
        let fd = lease.directory.fd
        guard renameat(fd, file, fd, "rollback.json.invalid") == 0, fsync(fd) == 0 else {
            throw PluginStoreError.storeUnavailable
        }
        return Self()
    }

    func write(_ lease: PluginArtifactStore.LibraryLease) throws {
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= PluginLibrary.maxBytes else { throw PluginStoreError.storeUnavailable }
        try lease.directory.writePrivate(bytes, to: Self.file)
    }

    static func protectedArtifacts(for library: PluginLibrary, paths: CCHPaths,
                                   lease: PluginArtifactStore.LibraryLease) throws -> Set<String> {
        var rollback = try read(lease)
        let ids = Set(library.plugins.map(\.id))
        if !rollback.entries.keys.allSatisfy(ids.contains) {
            rollback.entries = rollback.entries.filter { ids.contains($0.key) }
            try rollback.write(lease)
        }
        return try Set(library.plugins.compactMap {
            try rollback.validated($0, paths: paths, lease: lease)?.previous.sha256
        })
    }

    mutating func validated(_ current: PluginLibrary.Entry, paths: CCHPaths,
                            lease: PluginArtifactStore.LibraryLease) throws -> Record? {
        guard let record = entries[current.id] else { return nil }
        do {
            guard record.matches(current) else { throw PluginStoreError.pluginInvalid }
            try PluginArtifactStore.verifyRollback(record.previous, in: paths)
            return record
        } catch PluginStoreError.pluginInvalid {
            // I/O errors propagate, so a failed read cannot authorize a destructive sweep.
            entries[current.id] = nil
            try write(lease)
            return nil
        }
    }
}
