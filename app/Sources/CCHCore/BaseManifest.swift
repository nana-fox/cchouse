import Foundation

/// Features a guest image declares in `base/manifest.json` → `"capabilities"` (guest-image/scripts/write-manifest.py).
public enum GuestCapability: String, Codable, Sendable, CaseIterable {
    /// guestd + fstab bind `/mnt/share` → `/home/claude/share` (folders appear as `~/share/<alias>`).
    case shareBind = "share_bind"
    /// `cch-netmode.service`: DHCP on the VZNAT NIC when the `cchnat` marker share is attached (host_direct).
    case netmodeDHCP = "netmode_dhcp"
    /// v0.1.1: guestd applies `display_scale` (1x / 2x: Xft.dpi + Chromium scale) for non-Retina screens.
    case displayScale = "display_scale"
}

public enum BaseManifest {
    /// Capabilities of a manifest; a missing / unreadable manifest or field means a pre-M2a image (none).
    public static func capabilities(_ data: Data?) -> Set<GuestCapability> {
        guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let caps = obj["capabilities"] as? [String] else { return [] }
        return Set(caps.compactMap(GuestCapability.init))
    }

    public static func capabilities(at url: URL) -> Set<GuestCapability> {
        capabilities(try? Data(contentsOf: url))
    }
}

extension BaseManifest {
    /// What this app needs from a base it installs: `~/share` folders, host_direct accounts and 1x / 2x
    /// display scale. A base without all of them is 「版本过旧」 (offered an update; accounts on it an upgrade).
    public static let required: Set<GuestCapability> = [.shareBind, .netmodeDHCP, .displayScale]

    /// The checkable facts of a release base (`write-manifest.py`): what the staged files must hash to.
    public struct Release: Equatable, Sendable {
        public var version: String
        public var diskSHA256: String
        public var diskSize: UInt64
        public var efiSHA256: String
        public var capabilities: Set<GuestCapability>
    }

    public enum ManifestError: Error, Equatable, CustomStringConvertible {
        case unreadable
        case missing(String)
        case lacksCapabilities([String])

        public var description: String {
            switch self {
            case .unreadable: return "运行环境里的 manifest.json 无法解析"
            case .missing(let field): return "运行环境 manifest.json 缺少校验信息（\(field)）"
            case .lacksCapabilities(let names):
                return "运行环境版本过旧，缺少必需能力（\(names.joined(separator: "、"))），请使用新版运行环境"
            }
        }
    }

    /// Parses and checks a manifest: hashes present and well-formed, every `required` capability declared.
    public static func release(_ data: Data) throws -> Release {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ManifestError.unreadable }
        let disk = obj["disk"] as? [String: Any], efi = obj["efi"] as? [String: Any]
        guard let diskHash = (disk?["sha256"] as? String).flatMap(normalizeSHA256) else { throw ManifestError.missing("disk.sha256") }
        guard let size = (disk?["size_bytes"] as? NSNumber)?.int64Value, size > 0 else { throw ManifestError.missing("disk.size_bytes") }
        guard let efiHash = (efi?["sha256"] as? String).flatMap(normalizeSHA256) else { throw ManifestError.missing("efi.sha256") }
        let caps = capabilities(data)
        let lacking = required.subtracting(caps).map(\.rawValue).sorted()
        guard lacking.isEmpty else { throw ManifestError.lacksCapabilities(lacking) }
        return Release(version: obj["version"] as? String ?? "未知版本", diskSHA256: diskHash, diskSize: UInt64(size),
                       efiSHA256: efiHash, capabilities: caps)
    }

    /// A SHA-256 as typed or pasted by a user (`ABC…`, `sha256:abc…`, `abc…  file.tar.zst`) → 64 lowercase hex, else nil.
    public static func normalizeSHA256(_ input: String) -> String? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("sha256:") { s.removeFirst(7) }
        if let first = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).first { s = String(first) }
        guard s.count == 64, s.allSatisfy({ $0.isHexDigit }) else { return nil }
        return s
    }
}
