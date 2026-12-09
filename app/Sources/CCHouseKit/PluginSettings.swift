import CCHCore
import Foundation

struct PluginIndexState: Codable {
    let version: Int
    let serial: UInt64
    let payloadSHA256: String
    let issuedAt: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case version, serial, payloadSHA256 = "payload_sha256", issuedAt = "issued_at"
    }

    init(_ index: PluginIndex) {
        version = 1
        serial = index.serial
        payloadSHA256 = index.payloadSHA256
        issuedAt = index.issuedAt
    }

    init(from decoder: Decoder) throws {
        let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        serial = try fields.decode(UInt64.self, forKey: .serial)
        payloadSHA256 = try fields.decode(String.self, forKey: .payloadSHA256)
        issuedAt = try fields.decode(String.self, forKey: .issuedAt)
        guard version == 1, serial >= 1, PluginRules.validDigest(payloadSHA256), PluginIndex.date(issuedAt) != nil
        else { throw PluginStoreError.indexStateCorrupt }
    }

    func matches(_ index: PluginIndex) -> Bool { serial == index.serial && payloadSHA256 == index.payloadSHA256 }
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

    init() {
        version = 1
        accountInstanceUUID = UUID()
        plugins = [:]
    }

    init(from decoder: Decoder) throws {
        let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        let rawUUID = try fields.decode(String.self, forKey: .accountInstanceUUID)
        plugins = try fields.decode([String: Intent].self, forKey: .plugins)
        guard version == 1, rawUUID.utf8.count == 36, let uuid = UUID(uuidString: rawUUID),
              plugins.keys.allSatisfy(AccountID.isValid) else { throw PluginStoreError.settingsUnreadable }
        accountInstanceUUID = uuid
    }

    static func read(_ account: AccountID, in paths: CCHPaths) -> ReadResult {
        do {
            guard let root = try PluginDirectory.openTrustedRoot(paths.root),
                  let accounts = try root.openDirectory(paths.accountsDir.lastPathComponent),
                  let directory = try accounts.openDirectory(account.rawValue),
                  let data = try directory.readPrivate(paths.accountPluginsFile(account).lastPathComponent,
                                                       limit: PluginLibrary.maxBytes)
            else { return .missing }
            return .available(try PluginJSON.decode(Self.self, from: data, limit: PluginLibrary.maxBytes))
        } catch { return .unreadable }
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
