import Foundation

public struct PluginManifest: Equatable, Sendable {
    public static let maxBytes = 16 * 1024
    public let schema: Int
    public let id: String
    public let name: String
    public let version: String
    public let description: String?
    public let arch: String
    public let entry: String
    public let args: [String]
    public let health: Health
    public let http: HTTP
    public let capabilities: [String]
    public let resources: Resources

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schema, id, name, version, description, arch, entry, args, health, http, capabilities, resources
    }

    public static func decode(_ data: Data) throws -> Self {
        try PluginJSON.decode(Document.self, from: data, limit: maxBytes).manifest
    }

    private struct Document: Decodable {
        let manifest: PluginManifest
        init(from decoder: Decoder) throws { manifest = try PluginManifest(from: decoder) }
    }

    private init(from decoder: Decoder) throws {
        let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        schema = try fields.decode(Int.self, forKey: .schema)
        id = try fields.decode(String.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        version = try fields.decode(String.self, forKey: .version)
        description = try fields.decodeIfPresent(String.self, forKey: .description)
        arch = try fields.decode(String.self, forKey: .arch)
        entry = try fields.decode(String.self, forKey: .entry)
        args = try fields.decodeIfPresent([String].self, forKey: .args) ?? []
        health = try fields.decode(Health.self, forKey: .health)
        http = try fields.decode(HTTP.self, forKey: .http)
        capabilities = try fields.decode([String].self, forKey: .capabilities)
        resources = try fields.decodeIfPresent(Resources.self, forKey: .resources) ?? Resources()
        guard schema == 0, arch == "linux-arm64",
              PluginRules.validMetadata(id: id, name: name, version: version, description: description),
              PluginRules.pathComponents(entry) != nil,
              args.count <= 32, args.allSatisfy({ $0.utf8.count <= 256 && !$0.utf8.contains(0) }),
              Self.isSubset(capabilities, of: ["http", "sse"]),
              !http.responseTypes.contains("text/event-stream") || capabilities.contains("sse") else {
            throw PluginJSON.Invalid.document
        }
    }

    public struct Health: Decodable, Equatable, Sendable {
        public let path: String
        public let intervalMS: Int

        private enum CodingKeys: String, CodingKey, CaseIterable { case path, intervalMS = "interval_ms" }

        public init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            path = try fields.decode(String.self, forKey: .path)
            intervalMS = try fields.decodeIfPresent(Int.self, forKey: .intervalMS) ?? 5000
            guard PluginRules.validHTTPPath(path), (1000...60000).contains(intervalMS) else {
                throw PluginJSON.Invalid.document
            }
        }
    }

    public struct HTTP: Decodable, Equatable, Sendable {
        public let methods: [String]
        public let pathPrefixes: [String]
        public let extraRequestHeaders: [String]
        public let responseTypes: [String]

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case methods, pathPrefixes = "path_prefixes", extraRequestHeaders = "extra_request_headers"
            case responseTypes = "response_types"
        }

        public init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            methods = try fields.decode([String].self, forKey: .methods)
            pathPrefixes = try fields.decode([String].self, forKey: .pathPrefixes)
            extraRequestHeaders = try fields.decodeIfPresent([String].self, forKey: .extraRequestHeaders) ?? []
            responseTypes = try fields.decode([String].self, forKey: .responseTypes)
            guard PluginManifest.isSubset(methods, of: ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"]),
                  (1...16).contains(pathPrefixes.count),
                  pathPrefixes.allSatisfy({ $0.hasSuffix("/") && PluginRules.validHTTPPath($0) }),
                  extraRequestHeaders.count <= 16, extraRequestHeaders.allSatisfy(PluginRules.validExtraHeader),
                  PluginManifest.isSubset(responseTypes, of: [
                      "application/json", "application/x-ndjson", "text/event-stream", "text/plain"
                  ]) else { throw PluginJSON.Invalid.document }
        }
    }

    public struct Resources: Decodable, Equatable, Sendable {
        public let memoryMaxMiB: Int
        public let cpuMaxPct: Int
        public let pidsMax: Int

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case memoryMaxMiB = "memory_max_mib", cpuMaxPct = "cpu_max_pct", pidsMax = "pids_max"
        }

        fileprivate init() { memoryMaxMiB = 256; cpuMaxPct = 100; pidsMax = 128 }

        public init(from decoder: Decoder) throws {
            let fields = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            memoryMaxMiB = try fields.decodeIfPresent(Int.self, forKey: .memoryMaxMiB) ?? 256
            cpuMaxPct = try fields.decodeIfPresent(Int.self, forKey: .cpuMaxPct) ?? 100
            pidsMax = try fields.decodeIfPresent(Int.self, forKey: .pidsMax) ?? 128
            guard (32...1024).contains(memoryMaxMiB), (10...200).contains(cpuMaxPct),
                  (16...512).contains(pidsMax) else { throw PluginJSON.Invalid.document }
        }
    }

    private static func isSubset(_ values: [String], of allowed: Set<String>) -> Bool {
        let unique = Set(values)
        return !unique.isEmpty && unique.count == values.count && unique.isSubset(of: allowed)
    }
}

public enum PluginRules {
    /// Guest system users are named `cchp-<id>` and Linux caps usernames at 32 bytes (`5 + 27 = 32`).
    public static let maxIDLength = 27

    public static func validID(_ raw: String) -> Bool {
        raw.utf8.count <= maxIDLength && AccountID.isValid(raw)
    }

    public static func validMetadata(id: String, name: String, version: String, description: String?) -> Bool {
        validID(id) && displayText(name, length: 1...64) && validVersion(version)
            && (description.map { displayText($0, length: 0...200) } ?? true)
    }

    private static func displayText(_ text: String, length: ClosedRange<Int>) -> Bool {
        length.contains(text.unicodeScalars.count) && text.unicodeScalars.allSatisfy {
            let value = $0.value
            return $0.properties.generalCategory != .control && value != 0x061c
                && !(0x200e...0x200f).contains(value) && !(0x202a...0x202e).contains(value)
                && !(0x2066...0x2069).contains(value)
        }
    }

    public static func validVersion(_ value: String) -> Bool {
        value.utf8.count <= 32 && value.wholeMatch(of: #/(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)/#) != nil
    }

    public static func validDigest(_ value: String) -> Bool {
        value.wholeMatch(of: #/[0-9a-f]{64}/#) != nil
    }

    public static func pathComponents(_ value: String) -> [String]? {
        guard value.utf8.count <= 1024, value.utf8.elementsEqual(value.precomposedStringWithCanonicalMapping.utf8),
              !value.utf8.contains(92), !value.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control
              }) else { return nil }
        let components = value.utf8.split(separator: 47, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard (1...8).contains(components.count),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }) else {
            return nil
        }
        return components
    }

    public static func validHTTPPath(_ value: String, maxBytes: Int = 128) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count <= maxBytes, bytes.first == 47, !value.contains("//"),
              !value.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@/".utf8)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count,
                      let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]),
                      ![0, 0x2f, 0x5c, 0x2e].contains(high * 16 + low) else { return false }
                index += 3
            } else {
                guard allowed.contains(bytes[index]) else { return false }
                index += 1
            }
        }
        return true
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    private static let headerBytes = Set("abcdefghijklmnopqrstuvwxyz0123456789!#$%&'*+-.^_\u{60}|~".utf8)
    private static let reservedHeaders: Set<String> = [
        "host", "authorization", "proxy-authorization", "proxy-authenticate", "proxy-connection",
        "cookie", "cookie2", "set-cookie", "x-api-key", "origin", "referer", "forwarded", "via",
        "x-real-ip", "connection", "keep-alive", "te", "trailer", "transfer-encoding", "upgrade",
        "http2-settings", "expect", "content-length", "content-encoding", "accept-encoding",
        "www-authenticate", "alt-used"
    ]

    fileprivate static func validExtraHeader(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy(headerBytes.contains)
            && !reservedHeaders.contains(value)
            && !["sec-", "proxy-", "x-forwarded-", "cch-"].contains(where: value.hasPrefix)
    }
}
