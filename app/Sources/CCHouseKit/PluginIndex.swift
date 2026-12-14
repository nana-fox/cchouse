import CCHCore
import CryptoKit
import Foundation

enum PluginStoreError: String, Error {
    case pluginInvalid = "plugin_invalid"
    case invalidDownload = "invalid_download"
    case indexRollback = "index_rollback"
    case indexStateCorrupt = "index_state_corrupt"
    case indexUpdated = "index_updated"
    case indexExpired = "index_expired"
    case storeUnavailable = "store_unavailable"
    case settingsUnreadable = "plugin_settings_unreadable"
    case alreadyInstalled = "already_installed"
    case pluginBusy = "plugin_busy"
    case pluginNotFound = "plugin_not_found"
    case appUpdateRequired = "app_update_required"
}

struct PluginIndex: Sendable {
    static let maxBytes = 1024 * 1024
    static let maxArchiveBytes = 64 * 1024 * 1024
    static let officialURL = URL(string: "https://cchouse.app/plugins/index.json")!
    static let officialV2URL = URL(string: "https://cchouse.app/plugins/index-v2.json")!

    let version: Int
    let serial: UInt64
    let issuedAt: String
    let issued: Date
    let expiresAt: Date
    let payloadSHA256: String
    let plugins: [Entry]

    struct Entry: Decodable, Sendable {
        let id: String
        let name: String
        let version: String
        let description: String?
        let sha256: String
        let size: Int
        let url: URL
        let minAppVersion: String?
        let icon: IndexIconRef?

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case id, name, version, description, sha256, size, url, minAppVersion = "min_app_version", icon
        }

        init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            name = try fields.decode(String.self, forKey: .name)
            version = try fields.decode(String.self, forKey: .version)
            description = try fields.decodeIfPresent(String.self, forKey: .description)
            sha256 = try fields.decode(String.self, forKey: .sha256)
            size = try fields.decode(Int.self, forKey: .size)
            minAppVersion = try fields.decodeIfPresent(String.self, forKey: .minAppVersion)
            icon = try fields.decodeIfPresent(IndexIconRef.self, forKey: .icon)
            guard PluginRules.validMetadata(id: id, name: name, version: version, description: description),
                  PluginRules.validDigest(sha256), (1...PluginIndex.maxArchiveBytes).contains(size),
                  minAppVersion.map(PluginRules.validVersion) ?? true,
                  icon.map({ $0.isValid(for: .plugin) }) ?? true,
                  let url = PluginHTTPS.validURL(try fields.decode(String.self, forKey: .url)) else {
                throw PluginStoreError.pluginInvalid
            }
            self.url = url
        }

        func isInstallable(appVersion: String) -> Bool {
            guard let minAppVersion else { return true }
            guard PluginRules.validVersion(appVersion) else { return false }
            let required = minAppVersion.split(separator: ".").map(String.init)
            let current = appVersion.split(separator: ".").map(String.init)
            return !current.lexicographicallyPrecedes(required) { left, right in
                left.count == right.count ? left < right : left.count < right.count
            }
        }
    }

    private struct Envelope: Decodable {
        let payload: String
        let signatures: [Signature]

        private enum CodingKeys: String, CodingKey, CaseIterable { case payload, signatures }

        init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            payload = try fields.decode(String.self, forKey: .payload)
            signatures = try fields.decode([Signature].self, forKey: .signatures)
            guard (1...4).contains(signatures.count) else { throw PluginStoreError.pluginInvalid }
        }
    }

    private struct Signature: Decodable {
        let keyID: String
        let bytes: Data

        private enum CodingKeys: String, CodingKey, CaseIterable { case keyID = "key_id", sig }

        init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            keyID = try fields.decode(String.self, forKey: .keyID)
            guard keyID.wholeMatch(of: #/[0-9a-f]{16}/#) != nil,
                  let bytes = PluginIndex.decodeBase64URL(try fields.decode(String.self, forKey: .sig)),
                  bytes.count == 64 else { throw PluginStoreError.pluginInvalid }
            self.bytes = bytes
        }
    }

    private struct Payload: Decodable {
        let version: Int
        let serial: UInt64
        let issuedAt: String
        let expiresAt: String
        let plugins: [Entry]

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case format, version, serial, issuedAt = "issued_at", expiresAt = "expires_at", plugins
        }

        init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            guard try fields.decode(String.self, forKey: .format) == "cchouse-plugin-index" else {
                throw PluginStoreError.pluginInvalid
            }
            version = try fields.decode(Int.self, forKey: .version)
            guard version == 1 || version == 2 else { throw PluginStoreError.pluginInvalid }
            serial = try fields.decode(UInt64.self, forKey: .serial)
            issuedAt = try fields.decode(String.self, forKey: .issuedAt)
            expiresAt = try fields.decode(String.self, forKey: .expiresAt)
            plugins = try fields.decode([Entry].self, forKey: .plugins)
            guard serial >= 1, plugins.count <= 256, Set(plugins.map(\.id)).count == plugins.count,
                  version == 2 || plugins.allSatisfy({ $0.icon == nil }) else {
                throw PluginStoreError.pluginInvalid
            }
        }
    }

    // Public keys provisioned for the official offline signer.
    static let officialKeys: [Curve25519.Signing.PublicKey] = [
        try! .init(rawRepresentation: Data(base64Encoded: "/Ls+qJ7lGrylIhjcUIt1j0f3LP0toRwQytE8i/CIcwg=")!),
    ]

    static func verify(_ data: Data, keys: [Curve25519.Signing.PublicKey], now: Date) throws -> Self {
        let envelope: Envelope
        let payload: Payload
        let raw: Data
        do {
            envelope = try PluginJSON.decode(Envelope.self, from: data, limit: maxBytes)
            guard let decoded = decodeBase64URL(envelope.payload) else { throw PluginStoreError.pluginInvalid }
            raw = decoded
            let messageV1 = Data("cchouse-plugin-index-v1\0".utf8) + raw
            let messageV2 = Data("cchouse-plugin-index-v2\0".utf8) + raw
            func hasValidSignature(for message: Data) -> Bool {
                keys.contains { key in
                    let id = String(PluginTreeDigest.hex(SHA256.hash(data: key.rawRepresentation)).prefix(16))
                    return envelope.signatures.contains { $0.keyID == id && key.isValidSignature($0.bytes, for: message) }
                }
            }
            let validV2 = hasValidSignature(for: messageV2)
            let validV1 = hasValidSignature(for: messageV1)
            guard validV1 || validV2 else { throw PluginStoreError.pluginInvalid }
            payload = try PluginJSON.decode(Payload.self, from: raw, limit: maxBytes)
            guard (payload.version == 2 && validV2) || (payload.version == 1 && validV1) else {
                throw PluginStoreError.pluginInvalid
            }
        } catch {
            throw PluginStoreError.pluginInvalid
        }

        guard let issued = date(payload.issuedAt), let expires = date(payload.expiresAt),
              issued < expires, expires.timeIntervalSince(issued) <= 90 * 24 * 60 * 60,
              now >= issued.addingTimeInterval(-300) else { throw PluginStoreError.pluginInvalid }
        guard now <= expires else { throw PluginStoreError.indexExpired }
        return Self(version: payload.version, serial: payload.serial, issuedAt: payload.issuedAt, issued: issued,
                    expiresAt: expires, payloadSHA256: PluginTreeDigest.hex(SHA256.hash(data: raw)),
                    plugins: payload.plugins)
    }

    private init(version: Int, serial: UInt64, issuedAt: String, issued: Date, expiresAt: Date, payloadSHA256: String,
                 plugins: [Entry]) {
        self.version = version
        self.serial = serial
        self.issuedAt = issuedAt
        self.issued = issued
        self.expiresAt = expiresAt
        self.payloadSHA256 = payloadSHA256
        self.plugins = plugins
    }

    private static func decodeBase64URL(_ text: String) -> Data? {
        guard !text.isEmpty, text.utf8.allSatisfy({
            switch $0 {
            case 45, 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }) else { return nil }
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: base64 + padding),
              data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") == text else { return nil }
        return data
    }

    static func date(_ text: String) -> Date? {
        guard text.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/#) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
        return date
    }

    static func timestamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
