import CCHCore
import Foundation

struct DesktopAppLibrary: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case cached, removing }

    struct Bundle: Codable, Equatable, Sendable {
        let version: String
        let baseDiskID: String
        let digest: String

        enum CodingKeys: String, CodingKey, CaseIterable {
            case version = "app_version", baseDiskID = "base_disk_id", digest = "manifest_sha256"
        }

        init(app: DesktopAppIndex.Entry, variant: DesktopAppIndex.Variant) {
            version = app.version
            baseDiskID = variant.baseDiskID
            digest = variant.manifestDigest
        }

        init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            version = try c.decode(String.self, forKey: .version)
            baseDiskID = try c.decode(String.self, forKey: .baseDiskID)
            digest = try c.decode(String.self, forKey: .digest)
            guard DebianVersion(version) != nil, PluginRules.validDigest(baseDiskID), PluginRules.validDigest(digest)
            else { throw DesktopAppError.corruptState }
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        let id: String
        var name: String
        var description: String?
        var state: State
        var bundles: [Bundle]
        var pendingAccounts: [AccountID]?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, name, description, state, bundles, pendingAccounts = "pending_accounts"
        }

        init(app: DesktopAppIndex.Entry) {
            id = app.id
            name = app.name
            description = app.description
            state = .cached
            bundles = []
        }

        init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decode(String.self, forKey: .name)
            description = try c.decodeIfPresent(String.self, forKey: .description)
            state = try c.decode(State.self, forKey: .state)
            bundles = try c.decode([Bundle].self, forKey: .bundles)
            pendingAccounts = try c.decodeIfPresent([AccountID].self, forKey: .pendingAccounts)
            guard id == DesktopAppRules.appID, (1...80).contains(name.utf8.count),
                  description.map({ (1...240).contains($0.utf8.count) }) ?? true,
                  !bundles.isEmpty, Set(bundles.map(\.digest)).count == bundles.count,
                  pendingAccounts.map({ Set($0).count == $0.count && state == .removing }) ?? true
            else { throw DesktopAppError.corruptState }
        }
    }

    let version: Int
    var entries: [Entry]

    enum CodingKeys: String, CodingKey, CaseIterable { case version, entries }

    init() { version = 1; entries = [] }

    init(from decoder: Decoder) throws {
        let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        entries = try c.decode([Entry].self, forKey: .entries)
        guard version == 1, entries.count <= 1 else { throw DesktopAppError.corruptState }
    }
}

/// Pure presentation input for account and Extensions views.
struct DesktopAppProjection: Equatable {
    enum Admission: Equatable {
        case unavailable, restartRequired, offline, memoryRequired, busy, revoked, available
    }
    var admission: Admission = .unavailable
    var installed: DesktopGuest.Entry?
    var guest: DesktopGuest.State?
    var focus: DesktopGuest.Focus = .none
    var job: DesktopGuest.Job?
    var fetching = false
    var removing = false
}
