import CCHCore
import Darwin
import Foundation

struct DesktopDiskIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case device, inode, birthSeconds = "birthtime_sec", birthNanoseconds = "birthtime_nsec"
    }

    init(disk: URL) throws {
        let fd = open(disk.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DesktopAppError.corruptState }
        defer { close(fd) }
        let info = try PluginFiles.stat(fd)
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_ino > 0, info.st_birthtimespec.tv_sec > 0,
              (0..<1_000_000_000).contains(info.st_birthtimespec.tv_nsec)
        else { throw DesktopAppError.corruptState }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = Int64(info.st_birthtimespec.tv_sec)
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    init(from decoder: Decoder) throws {
        let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        device = try c.decode(Int32.self, forKey: .device)
        inode = try c.decode(UInt64.self, forKey: .inode)
        birthSeconds = try c.decode(Int64.self, forKey: .birthSeconds)
        birthNanoseconds = try c.decode(Int.self, forKey: .birthNanoseconds)
        guard inode > 0, birthSeconds > 0, (0..<1_000_000_000).contains(birthNanoseconds)
        else { throw DesktopAppError.corruptState }
    }
}

struct DesktopAppRegistration: Codable, Equatable, Sendable {
    let version: Int
    let accountInstance: UUID
    let diskGeneration: UUID
    var disk: DesktopDiskIdentity
    var neverAdmitted: Bool
    var apps: [Installed]
    var pending: Pending?

    struct Installed: Codable, Equatable, Sendable {
        let id: String
        let version: String
        let digest: String

        enum CodingKeys: String, CodingKey, CaseIterable { case id, version = "app_version", digest = "manifest_sha256" }

        init(version: String, digest: String) {
            self.id = DesktopAppRules.appID
            self.version = version
            self.digest = digest
        }

        init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            version = try c.decode(String.self, forKey: .version)
            digest = try c.decode(String.self, forKey: .digest)
            guard id == DesktopAppRules.appID, DebianVersion(version) != nil, PluginRules.validDigest(digest)
            else { throw DesktopAppError.corruptState }
        }
    }

    struct Pending: Codable, Equatable, Sendable {
        let jobID: String
        let kind: DesktopGuest.Kind
        let id: String

        enum CodingKeys: String, CodingKey, CaseIterable { case jobID = "job_id", kind, id }

        init(jobID: String, kind: DesktopGuest.Kind) {
            self.jobID = jobID
            self.kind = kind
            self.id = DesktopAppRules.appID
        }

        init(from decoder: Decoder) throws {
            let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
            jobID = try c.decode(String.self, forKey: .jobID)
            kind = try c.decode(DesktopGuest.Kind.self, forKey: .kind)
            id = try c.decode(String.self, forKey: .id)
            guard DesktopGuest.validID(jobID), id == DesktopAppRules.appID else { throw DesktopAppError.corruptState }
        }
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case version, accountInstance = "account_instance_uuid", diskGeneration = "disk_generation"
        case disk = "disk_file_identity", neverAdmitted = "never_admitted", apps, pending = "pending_job"
    }

    init(disk: DesktopDiskIdentity, neverAdmitted: Bool, accountInstance: UUID = UUID()) {
        version = 1
        self.accountInstance = accountInstance
        diskGeneration = UUID()
        self.disk = disk
        self.neverAdmitted = neverAdmitted
        apps = []
    }

    init(from decoder: Decoder) throws {
        let c = try PluginJSON.closed(decoder, keys: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        accountInstance = try c.decode(UUID.self, forKey: .accountInstance)
        diskGeneration = try c.decode(UUID.self, forKey: .diskGeneration)
        disk = try c.decode(DesktopDiskIdentity.self, forKey: .disk)
        neverAdmitted = try c.decode(Bool.self, forKey: .neverAdmitted)
        apps = try c.decode([Installed].self, forKey: .apps)
        pending = try c.decodeIfPresent(Pending.self, forKey: .pending)
        guard version == 1, apps.count <= 1, !neverAdmitted || (apps.isEmpty && pending == nil)
        else { throw DesktopAppError.corruptState }
    }

    private static func openDirectory(_ directory: URL, root: URL?) throws -> PluginDirectory {
        guard let root else {
            guard let actual = try PluginDirectory.openRoot(directory, prepare: false) else { throw DesktopAppError.corruptState }
            return actual
        }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard directory.path.hasPrefix(prefix), var actual = try PluginDirectory.openTrustedRoot(root)
        else { throw DesktopAppError.corruptState }
        // The configured data root may be an alias. Everything below it is opened
        // directory-relative without following links.
        for component in directory.path.dropFirst(prefix.count).split(separator: "/") {
            guard component != ".", component != "..",
                  let next = try actual.openDirectory(String(component)) else { throw DesktopAppError.corruptState }
            actual = next
        }
        return actual
    }

    enum Inspection: Equatable {
        case absent
        case matched(DesktopAppRegistration)
        case diskMismatch(DesktopAppRegistration)
        case unreadable
    }

    static func read(in directory: URL, root: URL? = nil) throws -> Self? {
        let fd = try openDirectory(directory, root: root)
        guard let bytes = try fd.readPrivate(CCHPaths.accountDesktopAppsName, limit: 32_768) else { return nil }
        return try PluginJSON.decode(Self.self, from: bytes, limit: 32_768)
    }

    /// Read-only inspection distinguishing a valid registration whose disk identity no longer matches
    /// the current `disk.raw` from an unreadable or corrupt registration/disk. Never rewrites files.
    static func inspect(in directory: URL, disk diskURL: URL, root: URL? = nil) -> Inspection {
        do {
            guard let record = try read(in: directory, root: root) else { return .absent }
            let actual = try DesktopDiskIdentity(disk: diskURL)
            return actual == record.disk ? .matched(record) : .diskMismatch(record)
        } catch {
            return .unreadable
        }
    }

    func write(in directory: URL, root: URL? = nil) throws {
        let fd = try Self.openDirectory(directory, root: root)
        try fd.writePrivate(JSONEncoder().encode(self), to: CCHPaths.accountDesktopAppsName)
    }

    static func recordFreshClone(in directory: URL, root: URL? = nil, accountInstance: UUID = UUID()) throws {
        let identity = try DesktopDiskIdentity(disk: directory.appendingPathComponent("disk.raw"))
        try Self(disk: identity, neverAdmitted: true, accountInstance: accountInstance).write(in: directory, root: root)
    }

    static func admitDevice(in directory: URL, root: URL? = nil, disk: DesktopDiskIdentity) throws -> Self {
        var record = try read(in: directory, root: root) ?? Self(disk: disk, neverAdmitted: false)
        guard record.disk == disk else { throw DesktopAppError.corruptState }
        record.neverAdmitted = false
        try record.write(in: directory, root: root)
        return record
    }

    func matches(_ other: Self) -> Bool {
        accountInstance == other.accountInstance && diskGeneration == other.diskGeneration && disk == other.disk
    }

    /// True when the account currently has a desktop app installed or an install/upgrade in flight.
    /// A pending uninstall alone does not request extra boot resources.
    var requiresDesktopResources: Bool {
        !apps.isEmpty || pending?.kind == .install || pending?.kind == .upgrade
    }
}
