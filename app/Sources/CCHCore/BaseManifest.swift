import Foundation

/// Identity and integrity metadata for a locally provisioned system disk.
public struct BaseManifest: Codable, Equatable, Sendable {
    public struct Disk: Codable, Equatable, Sendable {
        public let sha256: String
        public let sizeBytes: UInt64

        enum CodingKeys: String, CodingKey {
            case sha256
            case sizeBytes = "size_bytes"
        }
    }

    public struct EFI: Codable, Equatable, Sendable {
        public let sha256: String
    }

    public static let diskName = "debian13-arm64.raw"
    public static let efiName = "debian13-arm64.efi"
    public static let stagingPrefix = "base-staging-"
    public static let manifestName = "manifest.json"

    public let version: String
    public let builtAt: Date
    public let diskID: String
    public let disk: Disk
    public let efi: EFI

    enum CodingKeys: String, CodingKey {
        case version, disk, efi
        case builtAt = "built_at"
        case diskID = "disk_id"
    }

    public init(version: String, diskID: String, diskSHA256: String, diskSize: UInt64, efiSHA256: String) {
        self.version = version
        self.builtAt = Date()
        self.diskID = diskID
        self.disk = Disk(sha256: diskSHA256, sizeBytes: diskSize)
        self.efi = EFI(sha256: efiSHA256)
    }

    public static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(Self.self, from: data)
        guard !manifest.version.isEmpty, manifest.disk.sizeBytes > 0,
              [manifest.diskID, manifest.disk.sha256, manifest.efi.sha256].allSatisfy({ $0 == normalizeSHA256($0) }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid system disk metadata"))
        }
        return manifest
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func normalizeSHA256(_ input: String) -> String? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("sha256:") { s.removeFirst(7) }
        if let first = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).first { s = String(first) }
        guard s.count == 64, s.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return s
    }
}
