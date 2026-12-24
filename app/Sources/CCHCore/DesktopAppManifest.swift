import Foundation

public struct DesktopAppManifest: Decodable, Equatable, Sendable {
    public static let maxBytes = 262_144
    public let appID: String
    public let appVersion: String
    public let baseDiskID: String
    public let architecture: String
    public let packages: [Package]
    public let basePackages: [Package]
    public let ext4PeakBytes: UInt64
    public let ext4PeakInodes: UInt64
    public let apfsGrowthBytes: UInt64
    public let keyringDigest: String

    public struct Package: Equatable, Sendable {
        public let name: String
        public let version: String
        public let architecture: String
        public let size: UInt64?
        public let sha256: String?

        enum Keys: String, CodingKey, CaseIterable { case name, version, architecture, size, sha256 }

        init(from decoder: Decoder, artifact: Bool) throws {
            let c = try PluginJSON.closed(decoder, keys: Keys.self)
            name = try c.decode(String.self, forKey: .name)
            version = try c.decode(String.self, forKey: .version)
            architecture = try c.decode(String.self, forKey: .architecture)
            guard DesktopAppRules.packageName(name), DebianVersion(version) != nil,
                  ["arm64", "all"].contains(architecture) else { throw DesktopAppError.invalidDocument }
            if artifact {
                let size = try c.decode(UInt64.self, forKey: .size)
                let digest = try c.decode(String.self, forKey: .sha256)
                guard (1...512 * 1024 * 1024).contains(size), PluginRules.validDigest(digest) else {
                    throw DesktopAppError.invalidDocument
                }
                self.size = size
                self.sha256 = digest
            } else {
                guard !c.contains(.size), !c.contains(.sha256) else { throw DesktopAppError.invalidDocument }
                self.size = nil
                self.sha256 = nil
            }
        }
    }

    private struct Downloaded: Decodable {
        let package: Package
        init(from decoder: Decoder) throws { package = try .init(from: decoder, artifact: true) }
    }

    private struct Satisfied: Decodable {
        let package: Package
        init(from decoder: Decoder) throws { package = try .init(from: decoder, artifact: false) }
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case version, appID = "app_id", appVersion = "app_version", baseDiskID = "base_disk_id", architecture
        case packages, basePackages = "base_packages", ext4PeakBytes = "ext4_peak_bytes"
        case ext4PeakInodes = "ext4_peak_inodes", apfsGrowthBytes = "apfs_growth_bytes", keyringDigest = "keyring_sha256"
    }

    public init(from decoder: Decoder) throws {
        let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .version) == 1 else { throw DesktopAppError.invalidDocument }
        appID = try c.decode(String.self, forKey: .appID)
        appVersion = try c.decode(String.self, forKey: .appVersion)
        baseDiskID = try c.decode(String.self, forKey: .baseDiskID)
        architecture = try c.decode(String.self, forKey: .architecture)
        packages = try c.decode([Downloaded].self, forKey: .packages).map(\.package)
        basePackages = try c.decode([Satisfied].self, forKey: .basePackages).map(\.package)
        ext4PeakBytes = try c.decode(UInt64.self, forKey: .ext4PeakBytes)
        ext4PeakInodes = try c.decode(UInt64.self, forKey: .ext4PeakInodes)
        apfsGrowthBytes = try c.decode(UInt64.self, forKey: .apfsGrowthBytes)
        keyringDigest = try c.decode(String.self, forKey: .keyringDigest)
        guard appID == DesktopAppRules.appID, DebianVersion(appVersion) != nil,
              PluginRules.validDigest(baseDiskID), architecture == "arm64", PluginRules.validDigest(keyringDigest),
              (1...256).contains(packages.count), basePackages.count <= 512,
              Set((packages + basePackages).map(\.name)).count == packages.count + basePackages.count,
              Set(packages.map(\.sha256)).count == packages.count,
              packages.contains(where: { $0.name == appID && $0.version == appVersion && $0.architecture == architecture }),
              ext4PeakBytes > 0, ext4PeakInodes > 0, apfsGrowthBytes > 0 else { throw DesktopAppError.invalidDocument }
    }

    public static func decode(_ data: Data) throws -> Self {
        try PluginJSON.decode(Self.self, from: data, limit: maxBytes)
    }

    public static func verify(_ data: Data, app: DesktopAppIndex.Entry, variant: DesktopAppIndex.Variant) throws -> Self {
        guard data.count == variant.manifestSize, DesktopAppRules.digest(data) == variant.manifestDigest else {
            throw DesktopAppError.invalidArtifact
        }
        let manifest = try decode(data)
        let artifacts = Dictionary(uniqueKeysWithValues: variant.artifacts.map { ($0.sha256, $0) })
        guard manifest.appID == app.id, manifest.appVersion == app.version, manifest.baseDiskID == variant.baseDiskID,
              manifest.architecture == variant.architecture, manifest.packages.count == artifacts.count,
              manifest.packages.allSatisfy({ package in
                  guard let artifact = package.sha256.flatMap({ artifacts[$0] }), artifact.size == package.size else { return false }
                  let vendorArchive = artifact.url.host == "downloads.claude.ai"
                  return vendorArchive == (package.name == app.id)
              }) else { throw DesktopAppError.invalidArtifact }
        return manifest
    }
}

public struct DesktopSpaceBudget: Equatable, Sendable {
    public static let hostHeadroomBytes: UInt64 = 2 << 30
    public static let minimumBytes: UInt64 = 1_342_177_280
    public static let minimumInodes: UInt64 = 5_120
    public let guestBytes: UInt64
    public let guestInodes: UInt64
    public let hostGrowth: UInt64

    public init(new: DesktopAppManifest, coexisting old: DesktopAppManifest?) throws {
        guestBytes = try Self.sum(max(Self.minimumBytes, new.ext4PeakBytes), old?.ext4PeakBytes ?? 0)
        guestInodes = try Self.sum(max(Self.minimumInodes, new.ext4PeakInodes), old?.ext4PeakInodes ?? 0)
        hostGrowth = try Self.sum(max(Self.minimumBytes, new.ext4PeakBytes, new.apfsGrowthBytes),
                                  max(old?.ext4PeakBytes ?? 0, old?.apfsGrowthBytes ?? 0))
    }

    public static func sum(_ lhs: UInt64, _ rhs: UInt64) throws -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw DesktopAppError.insufficientSpace }
        return sum
    }
}
