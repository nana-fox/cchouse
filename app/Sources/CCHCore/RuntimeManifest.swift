import Foundation

/// Signed runtime inputs encoded by the manifest generator. Validate after decoding, before using any input.
public struct RuntimeManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let manifestVersion: String
    public let diskID: String
    /// Optional earlier disk IDs from which this manifest is a known forward upgrade
    /// (used when two revisions share the same `manifest_version`).
    public let supersedesDiskIDs: [String]?
    public let requiredFreeBytes: UInt64
    public let mirrors: Mirrors
    public let debianImage: DebianCloudImage
    public let packagesIndex: PackagesIndex
    public let debPackages: [DebPackage]
    public let claudeCode: ClaudeCodePinned

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case manifestVersion = "manifest_version"
        case diskID = "disk_id"
        case supersedesDiskIDs = "supersedes_disk_ids"
        case requiredFreeBytes = "required_free_bytes"
        case mirrors
        case debianImage = "debian_image"
        case packagesIndex = "packages_index"
        case debPackages = "deb_packages"
        case claudeCode = "claude_code"
    }

    public enum ValidationError: Error, Equatable, Sendable {
        case unsupportedSchemaVersion(Int)
        case invalidSHA256(String)
        case invalidSize(String)
        case invalidRelativePath(String)
        case invalidURL(String)
        case emptyAllowedHosts(String)
        case emptyMirrors(String)
        case invalidSnapshotTimestamp
        case invalidSnapshotConcurrency(Int)
        case emptyDebPackages
        case invalidDebArchitecture(String)
        case duplicateFilename(String)
        case invalidClaudeVersion
    }

    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw ValidationError.unsupportedSchemaVersion(schemaVersion)
        }
        try Self.validateSHA256(diskID, field: "disk_id")
        if let supersedesDiskIDs {
            for (index, id) in supersedesDiskIDs.enumerated() {
                try Self.validateSHA256(id, field: "supersedes_disk_ids[\(index)]")
            }
        }
        try Self.validateSize(requiredFreeBytes, field: "required_free_bytes")
        for (field, sources) in [("mirrors.debian_cloud", mirrors.debianCloud),
                                 ("mirrors.debian_main", mirrors.debianMain),
                                 ("mirrors.debian_security", mirrors.debianSecurity)] {
            guard !sources.isEmpty else { throw ValidationError.emptyMirrors(field) }
            for (index, source) in sources.enumerated() {
                try Self.validateURL(source.baseURL, allowedHosts: source.allowedHosts, field: "\(field)[\(index)]")
            }
        }
        let snapshot = mirrors.snapshot
        try Self.validateURL(snapshot.baseURL, allowedHosts: snapshot.allowedHosts, field: "mirrors.snapshot")
        guard snapshot.timestamp.range(of: #"\A[0-9]{8}T[0-9]{6}Z\z"#, options: .regularExpression) != nil else {
            throw ValidationError.invalidSnapshotTimestamp
        }
        guard (1...2).contains(snapshot.maxConcurrency) else {
            throw ValidationError.invalidSnapshotConcurrency(snapshot.maxConcurrency)
        }

        try Self.validateRelativePath(debianImage.relativePath, field: "debian_image.relative_path")
        try Self.validateSize(debianImage.sizeBytes, field: "debian_image.size_bytes")
        try Self.validateSHA256(debianImage.sha256, field: "debian_image.sha256")
        try Self.validateRelativePath(packagesIndex.resource, field: "packages_index.resource")
        try Self.validateSHA256(packagesIndex.sha256, field: "packages_index.sha256")

        guard !debPackages.isEmpty else { throw ValidationError.emptyDebPackages }
        var filenames = Set<String>()
        for (index, package) in debPackages.enumerated() {
            let field = "deb_packages[\(index)]"
            guard package.arch == "arm64" || package.arch == "all" else {
                throw ValidationError.invalidDebArchitecture(package.arch)
            }
            try Self.validateRelativePath(package.poolPath, field: "\(field).pool_path")
            try Self.validateRelativePath(package.filename, field: "\(field).filename", filename: true)
            try Self.validateSize(package.sizeBytes, field: "\(field).size_bytes")
            try Self.validateSHA256(package.sha256, field: "\(field).sha256")
            guard filenames.insert(package.filename.lowercased()).inserted else {
                throw ValidationError.duplicateFilename(package.filename)
            }
        }

        guard ClaudeCodePinned.isValidVersion(claudeCode.version) else { throw ValidationError.invalidClaudeVersion }
        try Self.validateURL(claudeCode.zstURL, allowedHosts: claudeCode.allowedHosts, field: "claude_code.zst_url")
        try Self.validateURL(claudeCode.rawURL, allowedHosts: claudeCode.allowedHosts, field: "claude_code.raw_url")
        try Self.validateSize(claudeCode.zstSizeBytes, field: "claude_code.zst_size_bytes")
        try Self.validateSize(claudeCode.rawSizeBytes, field: "claude_code.raw_size_bytes")
        try Self.validateSHA256(claudeCode.zstSHA256, field: "claude_code.zst_sha256")
        try Self.validateSHA256(claudeCode.rawSHA256, field: "claude_code.raw_sha256")
    }

    private static func validateSHA256(_ value: String, field: String) throws {
        let bytes = value.utf8
        guard bytes.count == 64, bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ValidationError.invalidSHA256(field)
        }
    }

    private static func validateSize(_ size: UInt64, field: String) throws {
        guard size > 0 else { throw ValidationError.invalidSize(field) }
    }

    private static func validateRelativePath(_ value: String, field: String, filename: Bool = false) throws {
        guard let decoded = value.removingPercentEncoding else { throw ValidationError.invalidRelativePath(field) }
        for path in [value, decoded] {
            guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(".."), !path.contains("\0"),
                  !path.contains("\\"), URLComponents(string: path)?.scheme == nil,
                  !filename || (!path.contains("/") && path != ".") else {
                throw ValidationError.invalidRelativePath(field)
            }
        }
    }

    private static func validateURL(_ url: URL, allowedHosts: [String], field: String) throws {
        guard !allowedHosts.isEmpty else { throw ValidationError.emptyAllowedHosts(field) }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              parts.query?.isEmpty != false, parts.fragment?.isEmpty != false,
              let host = parts.host, !host.isEmpty,
              allowedHosts.contains(where: { $0.lowercased() == host.lowercased() }) else {
            throw ValidationError.invalidURL(field)
        }
    }
}

public struct Mirrors: Codable, Equatable, Sendable {
    public let debianCloud: [MirrorSource]
    public let debianMain: [MirrorSource]
    public let debianSecurity: [MirrorSource]
    public let snapshot: SnapshotMirror

    private enum CodingKeys: String, CodingKey {
        case debianCloud = "debian_cloud"
        case debianMain = "debian_main"
        case debianSecurity = "debian_security"
        case snapshot
    }
}

public struct MirrorSource: Codable, Equatable, Sendable {
    public let baseURL: URL
    public let allowedHosts: [String]

    private enum CodingKeys: String, CodingKey {
        case baseURL = "base_url"
        case allowedHosts = "allowed_hosts"
    }
}

public struct SnapshotMirror: Codable, Equatable, Sendable {
    public let baseURL: URL
    public let allowedHosts: [String]
    /// Archive timestamp shared by the Debian main and security snapshots.
    public let timestamp: String
    public let maxConcurrency: Int

    private enum CodingKeys: String, CodingKey {
        case baseURL = "base_url"
        case allowedHosts = "allowed_hosts"
        case timestamp
        case maxConcurrency = "max_concurrency"
    }
}

public struct DebianCloudImage: Codable, Equatable, Sendable {
    public let build: String
    public let relativePath: String
    public let sizeBytes: UInt64
    public let sha256: String

    private enum CodingKeys: String, CodingKey {
        case build
        case relativePath = "relative_path"
        case sizeBytes = "size_bytes"
        case sha256
    }
}

public struct PackagesIndex: Codable, Equatable, Sendable {
    public let resource: String
    public let sha256: String
}

public enum DebArchive: String, Codable, Equatable, Sendable {
    case debianMain = "debian_main"
    case debianSecurity = "debian_security"
}

public struct DebPackage: Codable, Equatable, Sendable {
    public let name: String
    public let version: String
    public let arch: String
    public let archive: DebArchive
    public let poolPath: String
    public let filename: String
    public let sizeBytes: UInt64
    public let sha256: String

    private enum CodingKeys: String, CodingKey {
        case name, version, arch, archive
        case poolPath = "pool_path"
        case filename
        case sizeBytes = "size_bytes"
        case sha256
    }
}

public struct ClaudeCodePinned: Codable, Equatable, Sendable {
    public let version: String
    public let zstURL: URL
    public let zstSizeBytes: UInt64
    public let zstSHA256: String
    public let rawURL: URL
    public let rawSizeBytes: UInt64
    public let rawSHA256: String
    public let allowedHosts: [String]

    /// Valid both in the signed manifest and as a cache directory name.
    public static func isValidVersion(_ version: String) -> Bool {
        version.range(of: #"\A[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,6}(-[A-Za-z0-9._-]+)?\z"#,
                      options: .regularExpression) != nil
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case zstURL = "zst_url"
        case zstSizeBytes = "zst_size_bytes"
        case zstSHA256 = "zst_sha256"
        case rawURL = "raw_url"
        case rawSizeBytes = "raw_size_bytes"
        case rawSHA256 = "raw_sha256"
        case allowedHosts = "allowed_hosts"
    }
}
