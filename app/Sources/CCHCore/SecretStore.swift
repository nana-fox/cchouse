import Darwin
import Foundation

/// Where node secrets (`ProxySecret`) live (storage-layout.md). Chosen once at launch by `SecretStorePolicy`:
/// - `file` (runtime default): `$CCHOUSE_HOME/secrets/<id>.json`, dir 0700, file 0600, atomic writes.
///   Never mounted into a VM and never in Git. Plain text at rest, protected by file permissions only.
/// - `memory`: unit tests and smoke runs (`CCH_SECRET_STORE=memory`). Nothing leaves the process.
/// There is deliberately no login-Keychain store: ad-hoc signatures change on every build and would
/// re-prompt for access each time (a Data Protection Keychain store may come with Developer ID signing).
public enum SecretStoreKind: String, Sendable, Equatable {
    case memory, file

    /// Shown in 偏好设置 and logged at launch.
    public var label: String {
        switch self {
        case .memory: return "内存（测试模式，不落盘）"
        case .file: return "本地文件（仅本人可读）"
        }
    }
}

public protocol SecretStore: AnyObject, Sendable {
    var kind: SecretStoreKind { get }
    func save(_ secret: ProxySecret, for id: AccountID) throws
    func load(_ id: AccountID) throws -> ProxySecret?
    func credentialID(_ id: AccountID, assigningIfMissing: Bool) throws -> UUID?
    func delete(_ id: AccountID) throws
    func stageReplacement(_ secret: ProxySecret, for id: AccountID, transaction: UUID) throws
    func promoteReplacement(_ id: AccountID, transaction: UUID) throws
    func discardReplacement(_ id: AccountID) throws
    func accountIDs() throws -> [AccountID]
}

/// A replacement's random transaction identity travels with the credential through the rename.
private struct StoredNodeSecret: Codable {
    let exit: String
    let front: String?
    let replacementID: UUID?

    init(_ secret: ProxySecret, replacementID: UUID) {
        exit = secret.exit
        front = secret.front
        self.replacementID = replacementID
    }

    var secret: ProxySecret { .init(exit: exit, front: front) }
}

public enum SecretStorePolicy {
    public static let envKey = "CCH_SECRET_STORE"

    /// XCTest or (Debug builds only) `CCH_SECRET_STORE=memory` → memory; everything else → file.
    /// Release builds ignore every `CCH_*` variable.
    public static func choose(environment env: [String: String] = ProcessInfo.processInfo.environment,
                              isUnderTest: Bool = SecretStorePolicy.isUnderTest) -> SecretStoreKind {
        if isUnderTest { return .memory }
        #if DEBUG
        if env[envKey]?.lowercased() == "memory" { return .memory }
        #endif
        return .file
    }

    public static func make(root: URL, kind: SecretStoreKind = SecretStorePolicy.choose()) -> SecretStore {
        switch kind {
        case .memory: return MemorySecretStore()
        case .file: return FileSecretStore(root: root)
        }
    }

    /// XCTest (swift test / xcodebuild test) is loaded into this process.
    public static var isUnderTest: Bool {
        NSClassFromString("XCTestCase") != nil || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}

/// Test / smoke store. Thread-safe.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    public let kind = SecretStoreKind.memory
    private let lock = NSLock()
    private var items: [AccountID: ProxySecret] = [:]
    private var replacements: [AccountID: StoredNodeSecret] = [:]
    private var promoted: [AccountID: UUID] = [:]

    public init() {}

    public func save(_ secret: ProxySecret, for id: AccountID) throws {
        lock.withLock {
            items[id] = secret
            promoted[id] = UUID()
        }
    }
    public func load(_ id: AccountID) throws -> ProxySecret? { lock.withLock { items[id] } }
    public func credentialID(_ id: AccountID, assigningIfMissing: Bool) -> UUID? { lock.withLock { promoted[id] } }
    public func delete(_ id: AccountID) {
        lock.withLock {
            items[id] = nil
            promoted[id] = nil
        }
    }
    public func stageReplacement(_ secret: ProxySecret, for id: AccountID, transaction: UUID) {
        lock.withLock { replacements[id] = StoredNodeSecret(secret, replacementID: transaction) }
    }
    public func promoteReplacement(_ id: AccountID, transaction: UUID) throws {
        try lock.withLock {
            if let replacement = replacements[id] {
                guard replacement.replacementID == transaction else { throw FileSecretStore.unverifiedReplacement }
                items[id] = replacement.secret
                replacements[id] = nil
                promoted[id] = transaction
            } else if promoted[id] != transaction {
                throw FileSecretStore.unverifiedReplacement
            }
        }
    }
    public func discardReplacement(_ id: AccountID) { _ = lock.withLock { replacements.removeValue(forKey: id) } }
    public func accountIDs() -> [AccountID] { lock.withLock { Array(items.keys) } }
}

/// Development-mode store: `<root>/secrets/<id>.json`, dir 0700, file 0600, fd-pinned atomic replace.
public final class FileSecretStore: SecretStore, @unchecked Sendable {
    public let kind = SecretStoreKind.file
    private let root: URL
    public let directory: URL
    private static let maxSecretBytes = 64 * 1024

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    public init(root: URL) {
        self.root = root
        directory = root.appendingPathComponent("secrets", isDirectory: true)
    }

    public func file(_ id: AccountID) -> URL { directory.appendingPathComponent("\(id.rawValue).json") }

    private func fileName(_ id: AccountID) -> String { "\(id.rawValue).json" }
    private func replacementName(_ id: AccountID) -> String { ".\(id.rawValue).replacement" }

    public func save(_ secret: ProxySecret, for id: AccountID) throws {
        let dir = try ensureSecretsDirectory()
        let record = StoredNodeSecret(secret, replacementID: UUID())
        try dir.writePrivate(JSONEncoder().encode(record), to: fileName(id), mode: 0o600)
    }

    public func load(_ id: AccountID) throws -> ProxySecret? {
        guard let dir = try openSecretsDirectory(create: false) else { return nil }
        return try read(fileName(id), in: dir)?.secret
    }

    public func credentialID(_ id: AccountID, assigningIfMissing: Bool) throws -> UUID? {
        guard let dir = try openSecretsDirectory(create: false) else { return nil }
        let name = fileName(id)
        guard let record = try read(name, in: dir) else { return nil }
        if let identity = record.replacementID { return identity }
        guard assigningIfMissing else { return nil }
        let identity = UUID()
        try dir.writePrivate(JSONEncoder().encode(StoredNodeSecret(record.secret, replacementID: identity)), to: name, mode: 0o600)
        return identity
    }

    private func ensureSecretsDirectory() throws -> FileOps.PrivateDirectory {
        guard let dir = try openSecretsDirectory(create: true) else {
            throw FileOps.POSIXError(op: "open", code: ENOENT)
        }
        return dir
    }

    private func openSecretsDirectory(create: Bool) throws -> FileOps.PrivateDirectory? {
        do {
            guard let rootDir = try FileOps.PrivateDirectory.openTrustedRoot(root, create: create) else {
                return nil
            }
            if create {
                return try rootDir.ensureDirectory("secrets", mode: 0o700)
            }
            return try rootDir.openDirectory("secrets", mode: 0o700)
        } catch let error as FileOps.PrivateDirectoryError {
            throw Self.permissionFailure(for: directory.path, reason: error)
        }
    }

    private func read(_ name: String, in dir: FileOps.PrivateDirectory) throws -> StoredNodeSecret? {
        let data: Data?
        do {
            data = try dir.readPrivate(name, limit: Self.maxSecretBytes, mode: 0o600)
        } catch let error as FileOps.PrivateDirectoryError {
            throw Self.permissionFailure(for: directory.appendingPathComponent(name).path, reason: error)
        }
        guard let data else { return nil }
        do {
            return try JSONDecoder().decode(StoredNodeSecret.self, from: data)
        } catch {
            throw Failure(description: "密钥文件格式损坏：\(name)")
        }
    }

    private static func permissionFailure(for path: String, reason: FileOps.PrivateDirectoryError) -> Failure {
        switch reason {
        case .oversized:
            return Failure(description: "密钥文件大小超出限制：\(path)")
        case .invalidDirectory:
            return Failure(description: "密钥目录权限或类型异常：\(path)（需为本人所有、非符号链接且 0700）")
        case .invalidFile, .invalidComponent:
            return Failure(description: "密钥文件权限异常：\(path)（需为本人所有且 0600）")
        }
    }

    public func stageReplacement(_ secret: ProxySecret, for id: AccountID, transaction: UUID) throws {
        let dir = try ensureSecretsDirectory()
        let record = StoredNodeSecret(secret, replacementID: transaction)
        try dir.writePrivate(JSONEncoder().encode(record), to: replacementName(id), mode: 0o600)
    }

    fileprivate static var unverifiedReplacement: Failure {
        Failure(description: "无法确认替换凭据属于本次代理变更，已保留账号原件")
    }

    public func promoteReplacement(_ id: AccountID, transaction: UUID) throws {
        guard let dir = try openSecretsDirectory(create: false) else { throw Self.unverifiedReplacement }
        let pending = replacementName(id), active = fileName(id)
        if let staged = try read(pending, in: dir) {
            guard staged.replacementID == transaction else { throw Self.unverifiedReplacement }
            try dir.renameEntry(from: pending, to: active)
        } else {
            // Absence can also mean data loss. Only the matching active record proves replay.
            guard try read(active, in: dir)?.replacementID == transaction else { throw Self.unverifiedReplacement }
        }
    }

    public func discardReplacement(_ id: AccountID) throws {
        guard let dir = try openSecretsDirectory(create: false) else { return }
        try dir.unlinkEntry(replacementName(id))
    }

    public func delete(_ id: AccountID) throws {
        guard let dir = try openSecretsDirectory(create: false) else { return }
        try dir.unlinkEntry(fileName(id))
    }

    public func accountIDs() throws -> [AccountID] {
        guard let dir = try openSecretsDirectory(create: false) else { return [] }
        return try dir.entries().compactMap { name in
            guard name.hasSuffix(".json") else { return nil }
            return AccountID(String(name.dropLast(5)))
        }
    }

    /// The app is the only writer during launch recovery. A process killed inside an atomic write
    /// can leave its private scratch file. Keep staged credentials when an intent still owns them.
    public func clearAbandonedWrites(keepReplacement: (AccountID) -> Bool, removed: () -> Void = {}) throws {
        guard let dir = try openSecretsDirectory(create: false) else { return }
        for name in try dir.entries() {
            if name.hasPrefix("."), name.hasSuffix(".replacement"),
               let id = AccountID(String(name.dropFirst().dropLast(".replacement".count))), !keepReplacement(id) {
                try dir.unlinkEntry(name)
                removed()
            } else if Self.isAtomicScratchFile(name) {
                try dir.unlinkEntry(name)
                removed()
            }
        }
    }

    private static func isAtomicScratchFile(_ name: String) -> Bool {
        let chunks = name.split(separator: ".", omittingEmptySubsequences: false)
        guard chunks.count >= 6, chunks[0].isEmpty,
              chunks.last == "tmp", Int32(chunks[chunks.count - 3]) != nil,
              UInt32(chunks[chunks.count - 2]) != nil else { return false }
        if chunks.count == 6 { return AccountID(String(chunks[1])) != nil && chunks[2] == "json" }
        return chunks.count == 7 && chunks[1].isEmpty && AccountID(String(chunks[2])) != nil && chunks[3] == "replacement"
    }
}
