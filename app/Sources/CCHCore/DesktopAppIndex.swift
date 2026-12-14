import CryptoKit
import Foundation

public enum DesktopAppError: String, Error {
    case invalidDocument, invalidSignature, expired, rollback, corruptState, authorizationChanged
    case unavailable, invalidArtifact, insufficientSpace, busy, needsRestart, stopUnverified, packageFailed
}

public enum DesktopAppRules {
    public static let appID = "claude-desktop"
    public static let maxInteger: UInt64 = 9_007_199_254_740_991
    public static let maxRevocations = 256

    public static func digest(_ data: Data) -> String { PluginTreeDigest.hex(SHA256.hash(data: data)) }

    public static func keyID(_ key: Curve25519.Signing.PublicKey) -> String {
        String(digest(key.rawRepresentation).prefix(16))
    }

    public static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ value: String) throws -> Data {
        guard !value.isEmpty else { throw DesktopAppError.invalidDocument }
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
        guard let bytes = Data(base64Encoded: base64 + padding), base64URL(bytes) == value else {
            throw DesktopAppError.invalidDocument
        }
        return bytes
    }

    public static func date(_ text: String) -> Date? {
        guard text.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/#) != nil else { return nil }
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
        return date
    }

    static func text(_ value: String, limit: Int) -> Bool {
        (1...limit).contains(value.utf8.count) &&
            !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    static func hostVersion(_ value: String) -> Bool {
        value.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+/#) != nil
    }

    static func packageName(_ value: String) -> Bool {
        value.utf8.count <= 128 && value.wholeMatch(of: #/[a-z0-9][a-z0-9+.-]+/#) != nil
    }

    static func artifactURL(_ raw: String) -> URL? {
        guard raw.utf8.count <= 2048, raw.hasPrefix("https://"),
              raw.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 }),
              let components = URLComponents(string: raw), let host = components.host,
              raw.dropFirst(8).prefix(while: { $0 != "/" }) == host,
              components.query == nil, components.fragment == nil,
              let path = components.percentEncodedPath.removingPercentEncoding,
              path.utf8.allSatisfy({ (33...126).contains($0) && ![35, 37, 63, 92].contains($0) }),
              path.utf8.filter({ $0 == 47 }).count == components.percentEncodedPath.utf8.filter({ $0 == 47 }).count,
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let url = URL(string: raw, encodingInvalidCharacters: false) else { return nil }
        let prefix: String
        switch host {
        case "downloads.claude.ai": prefix = "/claude-desktop/apt/stable/pool/main/c/claude-desktop/"
        case "deb.debian.org": prefix = path.hasPrefix("/debian-security/") ? "/debian-security/pool/" : "/debian/pool/"
        case "security.debian.org": prefix = "/debian-security/pool/"
        default: return nil
        }
        guard path.hasPrefix(prefix), components.percentEncodedPath.hasPrefix(prefix), path.hasSuffix(".deb") else { return nil }
        return url
    }
}

public struct DesktopRevocation: Codable, Equatable, Sendable {
    public let id: String
    public let version: String

    enum CodingKeys: String, CodingKey, CaseIterable { case id, version }

    public init(id: String, version: String) { self.id = id; self.version = version }

    public init(from decoder: Decoder) throws {
        let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        version = try c.decode(String.self, forKey: .version)
        guard id == DesktopAppRules.appID, DebianVersion(version) != nil else { throw DesktopAppError.invalidDocument }
    }

    public func matches(id: String, version: String) -> Bool {
        self.id == id && DebianVersion(self.version) == DebianVersion(version)
    }

    public static func validate(_ items: [Self]) -> Bool {
        guard items.count <= DesktopAppRules.maxRevocations else { return false }
        let versions = items.compactMap { $0.id == DesktopAppRules.appID ? DebianVersion($0.version) : nil }.sorted()
        return versions.count == items.count && !zip(versions, versions.dropFirst()).contains { $0 == $1 }
    }
}

public enum IndexIconCategory: String, Codable, Equatable, Hashable, Sendable {
    case app = "apps"
    case plugin = "plugins"
}

/// Content-addressed icon reference carried by signed index v2 entries.
public struct IndexIconRef: Codable, Equatable, Hashable, Sendable {
    public static let maxBytes: Int64 = 65_536

    public let url: String
    public let sha256: String
    public let size: Int64

    enum CodingKeys: String, CodingKey, CaseIterable { case url, sha256, size }

    public init(url: String, sha256: String, size: Int64) {
        self.url = url
        self.sha256 = sha256
        self.size = size
    }

    public init(from decoder: Decoder) throws {
        let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        url = try c.decode(String.self, forKey: .url)
        sha256 = try c.decode(String.self, forKey: .sha256)
        size = try c.decode(Int64.self, forKey: .size)
    }

    public func validatedURL(category: IndexIconCategory) -> URL? {
        guard PluginRules.validDigest(sha256),
              (1...Self.maxBytes).contains(size) else { return nil }
        let expected = "https://cchouse.app/\(category.rawValue)/icons/\(sha256).png"
        guard url == expected,
              let parsed = URL(string: expected, encodingInvalidCharacters: false),
              parsed.absoluteString == expected else { return nil }
        return parsed
    }

    public func isValid(for category: IndexIconCategory) -> Bool {
        validatedURL(category: category) != nil
    }
}

public struct DesktopAppIndex: Sendable {
    public static let maxBytes = 1024 * 1024
    public static let officialURL = URL(string: "https://cchouse.app/apps/index.json")!
    public static let officialV2URL = URL(string: "https://cchouse.app/apps/index-v2.json")!

    // Offline Ed25519 signers for the official index: primary, then backup.
    public static let productionKeys: [Curve25519.Signing.PublicKey] = [
        try! .init(rawRepresentation: Data(base64Encoded: "5098ie1hpe9WmBrGJMBHWYhSSKu9e4x78bmrt2/e+Oo=")!),
        try! .init(rawRepresentation: Data(base64Encoded: "xNOZyYhEC19xwHS55nGqepWNJgqwlqq/TntUyiZbWC8=")!),
    ]

    public let version: Int
    public let serial: UInt64
    public let issuedAt: String
    public let expiresAt: String
    public let expires: Date
    public let payloadDigest: String
    public let apps: [Entry]
    public let revoked: [DesktopRevocation]

    public struct Artifact: Decodable, Equatable, Sendable {
        public let sha256: String
        public let size: UInt64
        public let url: URL

        enum CodingKeys: String, CodingKey, CaseIterable { case sha256, size, url }

        public init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            sha256 = try c.decode(String.self, forKey: .sha256)
            size = try c.decode(UInt64.self, forKey: .size)
            guard PluginRules.validDigest(sha256), (1...512 * 1024 * 1024).contains(size),
                  let url = DesktopAppRules.artifactURL(try c.decode(String.self, forKey: .url))
            else { throw DesktopAppError.invalidDocument }
            self.url = url
        }
    }

    public struct Variant: Decodable, Equatable, Sendable {
        public let baseDiskID: String
        public let architecture: String
        public let manifestDigest: String
        public let manifestSize: UInt64
        public let artifacts: [Artifact]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case baseDiskID = "base_disk_id", architecture, manifestDigest = "manifest_sha256"
            case manifestSize = "manifest_size", artifacts
        }

        public init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            baseDiskID = try c.decode(String.self, forKey: .baseDiskID)
            architecture = try c.decode(String.self, forKey: .architecture)
            manifestDigest = try c.decode(String.self, forKey: .manifestDigest)
            manifestSize = try c.decode(UInt64.self, forKey: .manifestSize)
            artifacts = try c.decode([Artifact].self, forKey: .artifacts)
            guard PluginRules.validDigest(baseDiskID), architecture == "arm64", PluginRules.validDigest(manifestDigest),
                  (1...262_144).contains(manifestSize), (1...256).contains(artifacts.count),
                  Set(artifacts.map(\.sha256)).count == artifacts.count,
                  artifacts.reduce(UInt64(0), { $0 + $1.size }) <= 1024 * 1024 * 1024
            else { throw DesktopAppError.invalidDocument }
        }
    }

    public struct Entry: Decodable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let version: String
        public let minAppVersion: String
        public let description: String?
        public let icon: IndexIconRef?
        public let variants: [Variant]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, name, version, minAppVersion = "min_app_version", description, icon, variants
        }

        public init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            version = try c.decode(String.self, forKey: .version)
            minAppVersion = try c.decode(String.self, forKey: .minAppVersion)
            description = try c.decodeIfPresent(String.self, forKey: .description)
            icon = try c.decodeIfPresent(IndexIconRef.self, forKey: .icon)
            variants = try c.decode([Variant].self, forKey: .variants)
            guard id == DesktopAppRules.appID, DesktopAppRules.text(name, limit: 80), DebianVersion(version) != nil,
                  DesktopAppRules.hostVersion(minAppVersion),
                  description.map({ DesktopAppRules.text($0, limit: 240) }) ?? true,
                  icon.map({ $0.isValid(for: .app) }) ?? true,
                  (1...16).contains(variants.count), Set(variants.map(\.baseDiskID)).count == variants.count
            else { throw DesktopAppError.invalidDocument }
        }

        public func supports(hostVersion: String) -> Bool {
            guard DesktopAppRules.hostVersion(hostVersion) else { return false }
            let current = hostVersion.split(separator: ".").map { $0.drop(while: { $0 == "0" }) }
            let minimum = minAppVersion.split(separator: ".").map { $0.drop(while: { $0 == "0" }) }
            return !current.lexicographicallyPrecedes(minimum) {
                $0.count == $1.count ? $0 < $1 : $0.count < $1.count
            }
        }
    }

    private struct Signature: Decodable {
        let keyID: String
        let bytes: Data

        enum CodingKeys: String, CodingKey, CaseIterable { case keyID = "key_id", sig }

        init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            keyID = try c.decode(String.self, forKey: .keyID)
            bytes = try DesktopAppRules.decodeBase64URL(c.decode(String.self, forKey: .sig))
            guard keyID.wholeMatch(of: #/[0-9a-f]{16}/#) != nil, bytes.count == 64 else {
                throw DesktopAppError.invalidDocument
            }
        }
    }

    private struct Envelope: Decodable {
        let payload: Data
        let signatures: [Signature]

        enum CodingKeys: String, CodingKey, CaseIterable { case payload, signatures }

        init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            payload = try DesktopAppRules.decodeBase64URL(c.decode(String.self, forKey: .payload))
            signatures = try c.decode([Signature].self, forKey: .signatures)
            guard (1...4).contains(signatures.count), Set(signatures.map(\.keyID)).count == signatures.count
            else { throw DesktopAppError.invalidDocument }
        }
    }

    private struct Payload: Decodable {
        let version: Int
        let serial: UInt64
        let issuedAt: String
        let expiresAt: String
        let apps: [Entry]
        let revoked: [DesktopRevocation]

        enum CodingKeys: String, CodingKey, CaseIterable {
            case format, version, serial, issuedAt = "issued_at", expiresAt = "expires_at", apps, revoked
        }

        init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            guard try c.decode(String.self, forKey: .format) == "cchouse-desktop-app-index" else {
                throw DesktopAppError.invalidDocument
            }
            version = try c.decode(Int.self, forKey: .version)
            guard version == 1 || version == 2 else { throw DesktopAppError.invalidDocument }
            serial = try c.decode(UInt64.self, forKey: .serial)
            issuedAt = try c.decode(String.self, forKey: .issuedAt)
            expiresAt = try c.decode(String.self, forKey: .expiresAt)
            apps = try c.decode([Entry].self, forKey: .apps)
            revoked = try c.decode([DesktopRevocation].self, forKey: .revoked)
            guard (1...DesktopAppRules.maxInteger).contains(serial), apps.count <= 32,
                  Set(apps.map(\.id)).count == apps.count, DesktopRevocation.validate(revoked),
                  version == 2 || apps.allSatisfy({ $0.icon == nil }),
                  !apps.contains(where: { app in revoked.contains { $0.matches(id: app.id, version: app.version) } })
            else { throw DesktopAppError.invalidDocument }
        }
    }

    public static func verify(_ data: Data, keys: [Curve25519.Signing.PublicKey] = productionKeys,
                              now: Date = Date()) throws -> Self {
        let envelope = try PluginJSON.decode(Envelope.self, from: data, limit: maxBytes)
        guard (1...2).contains(keys.count) else { throw DesktopAppError.invalidSignature }
        let messageV1 = Data("cchouse-desktop-app-index-v1\0".utf8) + envelope.payload
        let messageV2 = Data("cchouse-desktop-app-index-v2\0".utf8) + envelope.payload
        func hasValidSignature(for message: Data) -> Bool {
            keys.contains { key in
                let id = DesktopAppRules.keyID(key)
                return envelope.signatures.contains { $0.keyID == id && key.isValidSignature($0.bytes, for: message) }
            }
        }
        let validV2 = hasValidSignature(for: messageV2)
        let validV1 = hasValidSignature(for: messageV1)
        guard validV1 || validV2 else { throw DesktopAppError.invalidSignature }

        let payload = try PluginJSON.decode(Payload.self, from: envelope.payload, limit: maxBytes)
        guard (payload.version == 2 && validV2) || (payload.version == 1 && validV1) else {
            throw DesktopAppError.invalidSignature
        }
        guard let issued = DesktopAppRules.date(payload.issuedAt), let expires = DesktopAppRules.date(payload.expiresAt),
              issued < expires, expires.timeIntervalSince(issued) <= 90 * 86_400,
              now >= issued.addingTimeInterval(-300) else { throw DesktopAppError.invalidDocument }
        guard now < expires else { throw DesktopAppError.expired }
        return .init(version: payload.version, serial: payload.serial, issuedAt: payload.issuedAt,
                     expiresAt: payload.expiresAt, expires: expires,
                     payloadDigest: DesktopAppRules.digest(envelope.payload),
                     apps: payload.apps, revoked: payload.revoked)
    }
}

public struct DesktopIndexState: Codable, Equatable, Sendable {
    public let version: Int
    public let indexVersion: Int?
    public let serial: UInt64
    public let payloadDigest: String
    public let issuedAt: String
    public let revoked: [DesktopRevocation]

    public var effectiveIndexVersion: Int { indexVersion ?? 1 }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case version, indexVersion = "index_version", serial, payloadDigest = "payload_sha256", issuedAt = "issued_at", revoked
    }

    public init(from decoder: Decoder) throws {
        let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        indexVersion = try c.decodeIfPresent(Int.self, forKey: .indexVersion)
        serial = try c.decode(UInt64.self, forKey: .serial)
        payloadDigest = try c.decode(String.self, forKey: .payloadDigest)
        issuedAt = try c.decode(String.self, forKey: .issuedAt)
        revoked = try c.decode([DesktopRevocation].self, forKey: .revoked)
        guard version == 1, indexVersion.map({ $0 == 1 || $0 == 2 }) ?? true,
              (1...DesktopAppRules.maxInteger).contains(serial), PluginRules.validDigest(payloadDigest),
              DesktopAppRules.date(issuedAt) != nil, DesktopRevocation.validate(revoked) else {
            throw DesktopAppError.corruptState
        }
    }

    public init(accepting index: DesktopAppIndex, after previous: Self?) throws {
        if let previous {
            guard index.serial >= previous.serial else { throw DesktopAppError.rollback }
            if index.serial == previous.serial {
                if !previous.matches(index) {
                    guard previous.effectiveIndexVersion == 1, index.version == 2,
                          let previousIssued = DesktopAppRules.date(previous.issuedAt),
                          let nextIssued = DesktopAppRules.date(index.issuedAt),
                          nextIssued >= previousIssued,
                          previous.revoked.allSatisfy({ item in
                              index.revoked.contains { $0.matches(id: item.id, version: item.version) }
                          }) else { throw DesktopAppError.rollback }
                }
            } else {
                guard previous.revoked.allSatisfy({ item in
                    index.revoked.contains { $0.matches(id: item.id, version: item.version) }
                }) else { throw DesktopAppError.rollback }
            }
        }
        version = 1
        indexVersion = index.version == 1 ? nil : index.version
        serial = index.serial
        payloadDigest = index.payloadDigest
        issuedAt = index.issuedAt
        revoked = index.revoked
    }

    public func matches(_ index: DesktopAppIndex) -> Bool {
        serial == index.serial && payloadDigest == index.payloadDigest &&
            issuedAt == index.issuedAt && revoked == index.revoked &&
            effectiveIndexVersion == index.version
    }
}
