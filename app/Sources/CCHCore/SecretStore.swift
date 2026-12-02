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
    func delete(_ id: AccountID)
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

    public init() {}

    public func save(_ secret: ProxySecret, for id: AccountID) throws { lock.withLock { items[id] = secret } }
    public func load(_ id: AccountID) throws -> ProxySecret? { lock.withLock { items[id] } }
    public func delete(_ id: AccountID) { _ = lock.withLock { items.removeValue(forKey: id) } }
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

    public func delete(_ id: AccountID) { unlink(file(id).path) }
}
