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
    func delete(_ id: AccountID) throws
    func stageReplacement(_ secret: ProxySecret, for id: AccountID) throws
    func promoteReplacement(_ id: AccountID) throws
    func discardReplacement(_ id: AccountID) throws
    func accountIDs() throws -> [AccountID]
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
    private var replacements: [AccountID: ProxySecret] = [:]

    public init() {}

    public func save(_ secret: ProxySecret, for id: AccountID) throws { lock.withLock { items[id] = secret } }
    public func load(_ id: AccountID) throws -> ProxySecret? { lock.withLock { items[id] } }
    public func delete(_ id: AccountID) { _ = lock.withLock { items.removeValue(forKey: id) } }
    public func stageReplacement(_ secret: ProxySecret, for id: AccountID) {
        lock.withLock { replacements[id] = secret }
    }
    public func promoteReplacement(_ id: AccountID) {
        lock.withLock {
            if let replacement = replacements.removeValue(forKey: id) { items[id] = replacement }
        }
    }
    public func discardReplacement(_ id: AccountID) { _ = lock.withLock { replacements.removeValue(forKey: id) } }
    public func accountIDs() -> [AccountID] { lock.withLock { Array(items.keys) } }
}

/// Development-mode store: `<root>/secrets/<id>.json`, dir 0700, file 0600, atomic replace.
public final class FileSecretStore: SecretStore, @unchecked Sendable {
    public let kind = SecretStoreKind.file
    public let directory: URL

    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    public init(root: URL) { directory = root.appendingPathComponent("secrets", isDirectory: true) }

    public func file(_ id: AccountID) -> URL { directory.appendingPathComponent("\(id.rawValue).json") }

    public func save(_ secret: ProxySecret, for id: AccountID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(directory.path, 0o700)
        try FileOps.writeAtomically(JSONEncoder().encode(secret), to: file(id), mode: 0o600)
    }

    public func load(_ id: AccountID) throws -> ProxySecret? {
        let url = file(id)
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            if errno == ENOENT { return nil }
            throw FileOps.POSIXError(op: "lstat", code: errno)
        }
        // Refuse anything that is not our own private regular file.
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), (st.st_mode & 0o077) == 0 else {
            throw Failure(description: "密钥文件权限异常：\(url.path)（需为本人所有且 0600）")
        }
        return try JSONDecoder().decode(ProxySecret.self, from: Data(contentsOf: url))
    }

    private func replacement(_ id: AccountID) -> URL {
        directory.appendingPathComponent(".\(id.rawValue).replacement")
    }

    public func stageReplacement(_ secret: ProxySecret, for id: AccountID) throws {
        try FileOps.writeAtomically(JSONEncoder().encode(secret), to: replacement(id), mode: 0o600)
    }

    /// The ready binding intent is written before this rename. ENOENT on replay means it already ran.
    public func promoteReplacement(_ id: AccountID) throws {
        if rename(replacement(id).path, file(id).path) != 0, errno != ENOENT {
            throw FileOps.POSIXError(op: "rename", code: errno)
        }
    }

    public func discardReplacement(_ id: AccountID) throws { try remove(replacement(id)) }
    public func delete(_ id: AccountID) throws { try remove(file(id)) }

    private func remove(_ url: URL) throws {
        if unlink(url.path) != 0, errno != ENOENT { throw FileOps.POSIXError(op: "unlink", code: errno) }
    }

    public func accountIDs() throws -> [AccountID] {
        try entries().compactMap { name in
            guard name.hasSuffix(".json") else { return nil }
            return AccountID(String(name.dropLast(5)))
        }
    }

    /// The app is the only writer during launch recovery. A process killed inside an atomic write
    /// can leave its private scratch file. Keep staged credentials when an intent still owns them.
    public func clearAbandonedWrites(keepingReplacementsFor pending: Set<AccountID>) throws {
        for name in try entries() {
            if name.hasPrefix("."), name.hasSuffix(".replacement"),
               let id = AccountID(String(name.dropFirst().dropLast(".replacement".count))), !pending.contains(id) {
                try discardReplacement(id)
            } else if Self.isAtomicScratchFile(name) {
                try remove(directory.appendingPathComponent(name))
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

    private func entries() throws -> [String] {
        do { return try FileManager.default.contentsOfDirectory(atPath: directory.path) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError { return [] }
    }
}
