import CCHCore
import Darwin
import Foundation
import Security

struct PluginCredential: Codable, Equatable, Sendable {
    let version: Int
    let accountInstanceUUID: UUID
    let pluginID: String
    let hostPort: UInt16
    let token: String
    let tokenVersion: UInt64

    private enum Keys: String, CodingKey, CaseIterable {
        case version, accountInstanceUUID = "account_instance_uuid", pluginID = "plugin_id"
        case hostPort = "host_port", token, tokenVersion = "token_version"
    }

    init(instance: UUID, plugin: String, port: UInt16) throws {
        var random = Data(count: 32)
        guard random.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess
        else { throw PluginControlError.writeFailed }
        version = 1
        accountInstanceUUID = instance
        pluginID = plugin
        hostPort = port
        token = PluginHostActivation.tokenPrefix + random.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        tokenVersion = 1
    }

    init(from decoder: Decoder) throws {
        let fields = try PluginJSON.closed(decoder, keys: Keys.self)
        version = try fields.decode(Int.self, forKey: .version)
        accountInstanceUUID = try fields.decode(UUID.self, forKey: .accountInstanceUUID)
        pluginID = try fields.decode(String.self, forKey: .pluginID)
        hostPort = try fields.decode(UInt16.self, forKey: .hostPort)
        token = try fields.decode(String.self, forKey: .token)
        tokenVersion = try fields.decode(UInt64.self, forKey: .tokenVersion)
        guard version == 1, PluginRules.validID(pluginID), hostPort != 0, tokenVersion > 0, PluginHTTP.validToken(token)
        else { throw PluginJSON.Invalid.document }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        try fields.encode(version, forKey: .version)
        try fields.encode(accountInstanceUUID, forKey: .accountInstanceUUID)
        try fields.encode(pluginID, forKey: .pluginID)
        try fields.encode(hostPort, forKey: .hostPort)
        try fields.encode(token, forKey: .token)
        try fields.encode(tokenVersion, forKey: .tokenVersion)
    }
}

/// Plugin credentials stay separate from the proxy credential store and are never transmitted.
struct PluginSecrets {
    let paths: CCHPaths

    private func root(create: Bool = false) throws -> PluginDirectory? {
        guard let data = try PluginDirectory.openTrustedRoot(paths.root) else { return nil }
        if create {
            return try data.ensureDirectory("secrets", mode: 0o700).ensureDirectory("plugins", mode: 0o700)
        }
        return try data.openDirectory("secrets", mode: 0o700)?.openDirectory("plugins", mode: 0o700)
    }

    private func load(_ plugin: String, in directory: PluginDirectory) throws -> PluginCredential? {
        guard PluginRules.validID(plugin) else { throw PluginControlError.invalid }
        guard let data = try directory.readPrivate("\(plugin).json", limit: 1024) else { return nil }
        let credential = try PluginJSON.decode(PluginCredential.self, from: data, limit: 1024)
        guard credential.pluginID == plugin else { throw PluginJSON.Invalid.document }
        return credential
    }

    func load(_ account: AccountID, plugin: String) throws -> PluginCredential? {
        guard let directory = try root()?.openDirectory(account.rawValue, mode: 0o700) else { return nil }
        return try load(plugin, in: directory)
    }

    private func accounts(in directory: PluginDirectory) throws -> [AccountID] {
        try directory.names(limit: 65_536).compactMap { String(data: $0, encoding: .utf8).flatMap(AccountID.init) }.sorted()
    }

    private func plugins(in directory: PluginDirectory) throws -> [String] {
        try directory.names(limit: 65_536).compactMap {
            guard let name = String(data: $0, encoding: .utf8), name.hasSuffix(".json") else { return nil }
            let plugin = String(name.dropLast(5))
            return PluginRules.validID(plugin) ? plugin : nil
        }
    }

    func accountIDs() throws -> [AccountID] {
        guard let root = try root() else { return [] }
        return try accounts(in: root)
    }

    /// The account instances named by an account's credentials. Nil when any credential cannot be read.
    func instances(_ account: AccountID) throws -> Set<UUID>? {
        guard let directory = try root()?.openDirectory(account.rawValue, mode: 0o700) else { return [] }
        var result: Set<UUID> = []
        for plugin in try plugins(in: directory) {
            guard let credential = try? load(plugin, in: directory) else { return nil }
            result.insert(credential.accountInstanceUUID)
        }
        return result
    }

    /// Includes credentials of stopped or disabled accounts and credentials awaiting cleanup.
    func portCounts() throws -> [UInt16: Int] {
        guard let root = try root() else { return [:] }
        var result: [UInt16: Int] = [:]
        for account in try accounts(in: root) {
            guard let directory = try root.openDirectory(account.rawValue, mode: 0o700) else { continue }
            for plugin in try plugins(in: directory) {
                if let data = try? directory.readPrivate("\(plugin).json", limit: 1024),
                   let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let raw = fields["host_port"].flatMap({ SendableJSON($0).uint64 }),
                   let port = UInt16(exactly: raw), port != 0 {
                    // A damaged token can still hold a stable port reference. Count the port
                    // without granting the credential any authority to listen.
                    result[port, default: 0] += 1
                }
            }
        }
        return result
    }

    /// Hold the port through the atomic write while the library and account are locked. An
    /// inactive account releases the socket afterwards and retains its port number on disk.
    func create(_ account: AccountID, plugin: String, instance: UUID) throws -> PluginCredential {
        guard let root = try root(create: true) else { throw PluginControlError.writeFailed }
        let directory = try root.ensureDirectory(account.rawValue, mode: 0o700)
        if let existing = try load(plugin, in: directory), existing.accountInstanceUUID == instance { return existing }
        let ports = try portCounts()
        var reserved: [PluginSocket] = []
        defer { reserved.forEach { $0.close() } }
        for _ in 0..<256 {
            let bound = try PluginSocket.bindLoopback(port: 0)
            reserved.append(bound.socket)
            if ports[bound.port] != nil { continue }
            let credential = try PluginCredential(instance: instance, plugin: plugin, port: bound.port)
            try directory.writePrivate(JSONEncoder().encode(credential), to: "\(plugin).json")
            return credential
        }
        throw PluginControlError.portInUse
    }

    func uninstall(_ account: AccountID, plugin: String) throws {
        guard let root = try root(), let directory = try root.openDirectory(account.rawValue, mode: 0o700) else { return }
        let name = "\(plugin).json"
        // Unlink only the named entry in the private directory; never follow a link.
        guard unlinkat(directory.fd, name, 0) == 0 || errno == ENOENT else { throw PluginControlError.writeFailed }
        try syncRemoval(account, directory: directory, root: root)
    }

    func sweep(_ account: AccountID, removing shouldRemove: (PluginCredential) -> Bool) throws {
        guard let root = try root(), let directory = try root.openDirectory(account.rawValue, mode: 0o700) else { return }
        for plugin in try plugins(in: directory) {
            let entry: PluginCredential?
            do { entry = try load(plugin, in: directory) }
            catch {
                NSLog("cchouse: unreadable plugin credential retained")
                continue
            }
            guard let entry, shouldRemove(entry) else { continue }
            guard unlinkat(directory.fd, "\(plugin).json", 0) == 0 || errno == ENOENT else {
                throw PluginControlError.writeFailed
            }
        }
        try syncRemoval(account, directory: directory, root: root)
    }

    private func syncRemoval(_ account: AccountID, directory: PluginDirectory, root: PluginDirectory) throws {
        guard fsync(directory.fd) == 0 else { throw PluginControlError.writeFailed }
        if unlinkat(root.fd, account.rawValue, AT_REMOVEDIR) == 0 {
            guard fsync(root.fd) == 0 else { throw PluginControlError.writeFailed }
        } else if errno != ENOTEMPTY && errno != ENOENT {
            throw PluginControlError.writeFailed
        }
    }
}
