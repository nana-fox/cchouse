import CCHCore
import Darwin
import Foundation

struct DesktopDiskIdentity: Codable, Equatable, Sendable {
    private(set) var device: Int32
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int
    /// Not part of the JSON: released versions refuse unknown keys here. Every record that outlives a
    /// mount stores it alongside; a freshly decoded identity has none.
    var volume: UUID?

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
        volume = VolumeIdentity.uuid(of: fd)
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

    /// Expresses a stored identity in terms of the current mount, so that callers keep comparing exactly.
    /// A recorded volume UUID proves which device number is meant now. Without one, only an unchanged
    /// device number is accepted, as in earlier releases.
    func rebased(onto live: Self) -> Self {
        var result = self
        if let volume {
            if volume == live.volume { result.device = live.device }
        } else if device == live.device {
            result.volume = live.volume
        }
        return result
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

        var permitsDevice: Bool {
            switch self {
            case .absent, .matched: true
            case .diskMismatch, .unreadable: false
            }
        }

        var matchedRecord: DesktopAppRegistration? {
            if case .matched(let record) = self { return record }
            return nil
        }
    }

    /// A possible NEW grant for this disk. Matching file numbers across volumes do not prove continuity.
    struct Grant: Equatable {
        let previous: DesktopAppRegistration
        let current: DesktopDiskIdentity

        init?(_ inspection: Inspection, current: DesktopDiskIdentity) {
            guard case .diskMismatch(let old) = inspection, old.pending == nil,
                  old.disk.volume == nil, current.volume != nil, old.disk.device != current.device,
                  old.disk.inode == current.inode, old.disk.birthSeconds == current.birthSeconds,
                  old.disk.birthNanoseconds == current.birthNanoseconds else { return nil }
            self.previous = old
            self.current = current
        }
    }

    /// Kept on the registration file itself: it is replaced atomically with the contents, and a release
    /// that does not know it drops it with its next write.
    private static let volumeAttribute = "com.cchouse.disk-volume-uuid"

    /// Nil only when there is no evidence to read. Damaged or unreadable evidence must not make the record
    /// look like one from an earlier release, which would be trusted by device number and then rewritten.
    private static func recordedVolume(_ file: Int32) throws -> UUID? {
        var bytes = [UInt8](repeating: 0, count: 36)
        let count = fgetxattr(file, volumeAttribute, &bytes, bytes.count, 0, 0)
        if count < 0, errno == ENOATTR || errno == ENOTSUP { return nil }
        guard count == bytes.count, let volume = UUID(uuidString: String(decoding: bytes, as: UTF8.self))
        else { throw DesktopAppError.corruptState }
        return volume
    }

    private static func load(in directory: URL, root: URL?) throws -> (record: Self, hasVolume: Bool)? {
        let fd = try openDirectory(directory, root: root)
        var volume: UUID?
        guard let bytes = try fd.readPrivate(CCHPaths.accountDesktopAppsName, limit: 32_768,
                                             inspect: { volume = try recordedVolume($0) }) else { return nil }
        var record = try PluginJSON.decode(Self.self, from: bytes, limit: 32_768)
        record.disk.volume = volume
        if let live = try? DesktopDiskIdentity(disk: directory.appendingPathComponent("disk.raw")) {
            record.disk = record.disk.rebased(onto: live)
        }
        return (record, volume != nil)
    }

    static func read(in directory: URL, root: URL? = nil) throws -> Self? {
        try load(in: directory, root: root)?.record
    }

    /// Adds the volume UUID to a registration written without one, only while it still matches the disk.
    @discardableResult
    static func recordVolume(in directory: URL, root: URL? = nil) throws -> Inspection {
        guard let (record, hasVolume) = try load(in: directory, root: root) else { return .absent }
        let disk = directory.appendingPathComponent("disk.raw")
        guard try record.disk == DesktopDiskIdentity(disk: disk) else { return .diskMismatch(record) }
        if !hasVolume, record.disk.volume != nil {
            try record.write(in: directory, root: root) {
                guard let prior = try load(in: directory, root: root), !prior.hasVolume, prior.record == record,
                      try DesktopDiskIdentity(disk: disk) == record.disk else { throw DesktopAppError.corruptState }
            }
        }
        return .matched(record)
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

    func write(in directory: URL, root: URL? = nil, beforeRename: () throws -> Void = {}) throws {
        let fd = try Self.openDirectory(directory, root: root)
        try fd.writePrivate(JSONEncoder().encode(self), to: CCHPaths.accountDesktopAppsName, beforeRename: beforeRename) { file in
            guard let volume = disk.volume else { return }
            let bytes = Array(volume.uuidString.utf8)
            guard fsetxattr(file, Self.volumeAttribute, bytes, bytes.count, 0, 0) == 0
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard try Self.recordedVolume(file) == volume else { throw DesktopAppError.corruptState }
        }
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
