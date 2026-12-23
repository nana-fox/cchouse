import Darwin
import Foundation

/// st_dev / st_ino of a directory: survives renames of *other* paths, changes if the directory at a
/// path is replaced (or a symlink is re-pointed).
public struct FolderIdentity: Codable, Hashable, Sendable {
    public var dev: UInt64
    public var ino: UInt64
    public init(dev: UInt64, ino: UInt64) { self.dev = dev; self.ino = ino }
}

/// What the user is (or was) actually approving: the resolved real directory and its identity.
public struct FolderSnapshot: Equatable, Sendable {
    public var realPath: String
    public var identity: FolderIdentity
    /// Recorded with the approval. Nil when the volume offers no lasting identity or could not be read.
    public var volume: UUID?
    public init(realPath: String, identity: FolderIdentity, volume: UUID? = nil) {
        self.realPath = realPath; self.identity = identity; self.volume = volume
    }
}

public enum FolderCheckError: Error, Equatable, CustomStringConvertible {
    case missing(String), notDirectory(String), changed(String), needsReauth(String), blocked(FolderPolicy.Warning), sensitive(FolderPolicy.Warning)
    public var description: String {
        switch self {
        case .missing(let p): return "文件夹不存在：\(p)"
        case .notDirectory(let p): return "不是文件夹：\(p)"
        case .changed(let p): return "文件夹「\((p as NSString).lastPathComponent)」已被替换或改为指向别处，已拒绝共享，请重新授权。"
        case .needsReauth(let p): return "文件夹「\((p as NSString).lastPathComponent)」需要重新授权后才能共享。"
        case .blocked(let w): return w.message
        case .sensitive(let w): return "该目录属于敏感位置，未经确认不能共享。" + w.message
        }
    }
}

/// An open, verified directory fd (see `FolderPolicy.pin`). Closed on deinit.
public final class PinnedFolder: @unchecked Sendable {
    public let fd: Int32
    public fileprivate(set) var path = ""
    public fileprivate(set) var identity = FolderIdentity(dev: 0, ino: 0)
    public fileprivate(set) var volume: UUID?
    fileprivate var sensitiveAck = false
    fileprivate init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    public var snapshot: FolderSnapshot { FolderSnapshot(realPath: path, identity: identity, volume: volume) }

    /// The pinned vnode is still at `path` (no rename/replace since pinning).
    public var isStillInPlace: Bool {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) != -1, String(cString: buf) == path else { return false }
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return FolderIdentity(dev: UInt64(UInt32(bitPattern: st.st_dev)), ino: UInt64(st.st_ino)) == identity
    }

    public func isStillShareable(dataRoot: String) -> Bool {
        guard isStillInPlace else { return false }
        return (try? FolderPolicy.revalidate(snapshot, allowWarning: sensitiveAck, dataRoot: dataRoot)) != nil
    }
}

/// Project-folder rules (storage-layout.md §3): VirtioFS only carries source trees.
public enum FolderPolicy {
    /// VirtioFS mount point in the guest (kept for compatibility with the M1 authorization chain).
    public static let guestRoot = "/mnt/share"
    /// Bind mount of `guestRoot` in the guest user's home (M2a canonical path, shown as `~/share`).
    public static let guestShareRoot = "/home/claude/share"
    static let guestHome = "/home/claude"

    /// Moves a path under either share root (`/mnt/share`, `/home/claude/share`) to `root`; other values pass through.
    public static func reroot(_ m: String, to root: String) -> String {
        for r in [guestRoot, guestShareRoot] where r != root {
            if m == r { return root }
            if m.hasPrefix(r + "/") { return root + m.dropFirst(r.count) }
        }
        return m
    }

    /// `~/share/x` form of a guest path under the claude user's home (legacy `/mnt/share/x` stays as is).
    public static func guestDisplay(_ guestPath: String) -> String {
        let p = guestPath
        if p == guestHome { return "~" }
        return p.hasPrefix(guestHome + "/") ? "~" + p.dropFirst(guestHome.count) : p
    }

    public enum AliasError: Error, Equatable, CustomStringConvertible {
        case empty, invalidChars, reserved, taken(String)
        public var description: String {
            switch self {
            case .empty: return "请输入环境内目录别名"
            case .invalidChars: return "别名仅支持字母、数字、点、横线或下划线"
            case .reserved: return "非法目录名"
            case .taken(let a): return "别名 \"\(a)\" 已被占用，请换一个名称"
            }
        }
    }

    private static let aliasByteLimit = 64

    /// `[A-Za-z0-9._-]+`, not `.`/`..`, at most 64 bytes, unique among `existing` share names.
    public static func validateAlias(_ alias: String, existing: [String]) -> AliasError? {
        if alias.isEmpty { return .empty }
        let ok = alias.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "._-".unicodeScalars.contains($0) }
        if !ok || alias.utf8.count > aliasByteLimit { return .invalidChars }
        if !AttachCwd.validComponent(alias) { return .reserved }
        if existing.contains(where: { $0.lowercased() == alias.lowercased() }) { return .taken(alias) }
        return nil
    }

    public enum Warning: Equatable, Sendable {
        case homeDirectory, sensitive(String), systemRoot, dataDirectory

        public var message: String {
            switch self {
            case .dataDirectory: return "这是 cchouse 的数据目录、其中的子目录或包含它的上级目录（内有网络凭据），任何情况下都不能共享给环境。"
            case .homeDirectory: return "将可读写整个家目录，含密钥与浏览器数据。"
            case .sensitive(let name): return "「\(name)」存放密钥或凭据，共享后环境可直接读取。确定要共享吗？"
            case .systemRoot: return "不能共享系统根目录。"
            }
        }

        /// Hard refusals: no confirmation (`sensitive_ack`) can override these.
        public var isBlocking: Bool { self == .systemRoot || self == .dataDirectory }
    }

    static let sensitiveNames: Set<String> = [".ssh", ".aws", ".gnupg", ".kube", ".docker", ".config", "Library", ".password-store", ".netrc"]

    /// The data directory (CCHOUSE_HOME, default ~/Library/Application Support/cchouse): holds
    /// `secrets/`, disks and the control socket.
    public static var defaultDataRoot: String { CCHPaths.resolve().root.path }

    private static func includes(_ parent: String, _ path: String) -> Bool {
        parent == path || path.hasPrefix(parent == "/" ? "/" : parent + "/")
    }

    private static func identity(_ st: stat) -> FolderIdentity {
        FolderIdentity(dev: UInt64(UInt32(bitPattern: st.st_dev)), ino: UInt64(st.st_ino))
    }

    private static func directoryIdentity(_ path: String) -> FolderIdentity? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return identity(st)
    }

    /// Walk both spellings: macOS firmlinks can present the same vnode under different parents,
    /// and realpath/F_GETPATH need not rewrite either spelling to the other.
    private static func ancestors(_ path: String) -> Set<FolderIdentity> {
        var result: Set<FolderIdentity> = []
        for spelling in Set([path, normalize(path)]) {
            var ancestor = spelling
            while !ancestor.isEmpty {
                if let id = directoryIdentity(ancestor) { result.insert(id) }
                let parent = (ancestor as NSString).deletingLastPathComponent
                if parent == ancestor { break }
                ancestor = parent
            }
        }
        return result
    }

    private static func contains(_ parent: String, identity parentID: FolderIdentity?, path: String) -> Bool {
        let lexical = ((path as NSString).expandingTildeInPath as NSString).standardizingPath
        if includes(parent, lexical) || includes(parent, normalize(path)) { return true }
        return parentID.map { ancestors(lexical).contains($0) } ?? false
    }

    /// True when a directory is inside, equal to, or contains the data root, including firmlink aliases.
    public static func overlapsDataRoot(_ p: String, dataRoot: String) -> Bool {
        overlapsDataRoot(normalize(p), identity: directoryIdentity(p), dataRoot: dataRoot)
    }

    private static func overlapsDataRoot(_ p: String, identity id: FolderIdentity?, dataRoot: String) -> Bool {
        let data = normalize(dataRoot)
        return contains(p, identity: id, path: dataRoot)
            || contains(data, identity: directoryIdentity(data), path: p)
    }

    /// System paths are blocked even with an acknowledgement. Every system volume is mounted
    /// under /System (or is / itself); compare vnode identity for the roots as well.
    public static func warning(for path: String, home: String = NSHomeDirectory(),
                               dataRoot: String = FolderPolicy.defaultDataRoot) -> Warning? {
        let p = normalize(path)
        return warning(for: p, identity: directoryIdentity(p), home: home, dataRoot: dataRoot)
    }

    public static func warning(for snapshot: FolderSnapshot, home: String = NSHomeDirectory(),
                               dataRoot: String = FolderPolicy.defaultDataRoot) -> Warning? {
        warning(for: snapshot.realPath, identity: snapshot.identity, home: home, dataRoot: dataRoot)
    }

    private static func warning(for p: String, identity id: FolderIdentity?, home: String, dataRoot: String) -> Warning? {
        if p == "/" || includes("/System", p) { return .systemRoot }
        if let id {
            var volume = statfs()
            if statfs(p, &volume) == 0 {
                let mount = withUnsafeBytes(of: volume.f_mntonname) {
                    String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
                }
                if (mount == "/" || includes("/System", mount)), id == directoryIdentity(mount) {
                    return .systemRoot
                }
            }
            if id == directoryIdentity("/System") { return .systemRoot }
        }
        let defaultRoot = CCHPaths.defaultRoot(home: URL(fileURLWithPath: home, isDirectory: true)).path
        if overlapsDataRoot(p, identity: id, dataRoot: dataRoot)
            || (defaultRoot != dataRoot && overlapsDataRoot(p, identity: id, dataRoot: defaultRoot)) {
            return .dataDirectory
        }
        if isHomeOrAncestor(p, identity: id, home: home) { return .homeDirectory }
        let h = normalize(home)
        for name in sensitiveNames.sorted() {
            let sensitive = h + "/" + name
            if contains(normalize(sensitive), identity: directoryIdentity(sensitive), path: p)
                || contains(p, identity: id, path: sensitive) {
                return .sensitive("~/" + name)
            }
        }
        return nil
    }

    static func isHomeOrAncestor(_ snapshot: FolderSnapshot, home: String) -> Bool {
        isHomeOrAncestor(snapshot.realPath, identity: snapshot.identity, home: home)
    }

    private static func isHomeOrAncestor(_ path: String, identity id: FolderIdentity?, home: String) -> Bool {
        contains(path, identity: id, path: home)
    }

    /// realpath(3) for existing paths (the kernel's view, `/tmp` → `/private/tmp`); a lexical
    /// fallback for paths that do not exist.
    public static func normalize(_ path: String) -> String {
        var p = (path as NSString).expandingTildeInPath
        if let real = realPath(p) { return real }
        p = (p as NSString).standardizingPath
        p = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    public static func realPath(_ path: String) -> String? {
        guard let r = Darwin.realpath((path as NSString).expandingTildeInPath, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    /// Resolves `path` and records the identity of the directory it names *right now*.
    public static func inspect(_ path: String) throws -> FolderSnapshot {
        guard let real = realPath(path) else { throw FolderCheckError.missing(path) }
        var st = stat()
        // lstat on the resolved path: it must itself be a directory, not another link.
        guard lstat(real, &st) == 0 else { throw FolderCheckError.missing(real) }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw FolderCheckError.notDirectory(real) }
        // An unreadable directory can still be described, only without volume evidence.
        let fd = Darwin.open(real, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return FolderSnapshot(realPath: real, identity: identity(st)) }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, identity(opened) == identity(st) else { throw FolderCheckError.changed(real) }
        return FolderSnapshot(realPath: real, identity: identity(st), volume: VolumeIdentity.uuid(of: fd))
    }

    static func isReadableDirectory(_ snapshot: FolderSnapshot) -> Bool {
        let fd = Darwin.open(snapshot.realPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var metadata = stat()
        return fstat(fd, &metadata) == 0 && identity(metadata) == snapshot.identity
            && access(snapshot.realPath, R_OK | X_OK) == 0
    }

    /// The approval moment (confirm dialog): `path` must still resolve to exactly what the user was
    /// shown, and must not have become sensitive. Returns the fresh snapshot.
    public static func revalidate(_ shown: FolderSnapshot, allowWarning: Bool = false, home: String = NSHomeDirectory(),
                                  dataRoot: String = FolderPolicy.defaultDataRoot) throws -> FolderSnapshot {
        let now = try inspect(shown.realPath)
        guard now.realPath == shown.realPath, now.identity == shown.identity,
              shown.volume == nil || now.volume == shown.volume else { throw FolderCheckError.changed(shown.realPath) }
        try check(now, acknowledged: allowWarning, home: home, dataRoot: dataRoot)
        return now
    }

    private static func check(_ snapshot: FolderSnapshot, acknowledged: Bool, home: String, dataRoot: String) throws {
        guard let w = warning(for: snapshot, home: home, dataRoot: dataRoot) else { return }
        if w.isBlocking { throw FolderCheckError.blocked(w) }
        if !acknowledged { throw FolderCheckError.sensitive(w) }
    }

    /// Boot / hot-mount / save: the stored folder must still be the approved directory. Returns the
    /// kernel's canonical path (see `pin`).
    public static func verify(_ f: AccountConfig.SharedFolder, home: String = NSHomeDirectory(),
                              dataRoot: String = FolderPolicy.defaultDataRoot) throws -> String {
        try pin(f, home: home, dataRoot: dataRoot).path
    }

    /// A stored path was canonical at approval. Refuse links in every component before
    /// realpath can follow them, then compare both kernel spellings to the stored bytes.
    public static func inspectInPlace(rawPath: String) throws -> FolderSnapshot {
        let pinned = try openCanonical(rawPath)
        guard pinned.path.utf8.elementsEqual(normalize(rawPath).utf8) else {
            throw FolderCheckError.changed(rawPath)
        }
        return pinned.snapshot
    }

    private static func openCanonical(_ path: String) throws -> PinnedFolder {
        guard path.utf8.first == 0x2F, !path.utf8.contains(0) else { throw FolderCheckError.changed(path) }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { throw FolderCheckError.missing(path) }
            throw FolderCheckError.changed(path)
        }
        let pinned = PinnedFolder(fd: fd)
        var st = stat()
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
              fcntl(fd, F_GETPATH, &buf) != -1,
              String(cString: buf).utf8.elementsEqual(path.utf8) else { throw FolderCheckError.changed(path) }
        pinned.path = path
        pinned.identity = identity(st)
        pinned.volume = VolumeIdentity.uuid(of: fd)
        return pinned
    }

    /// Reopen without following links, verify the approved identity, and recheck policy
    /// on the kernel path. The returned fd stays open for the lifetime of the pin.
    public static func pin(_ f: AccountConfig.SharedFolder, home: String = NSHomeDirectory(),
                           dataRoot: String = FolderPolicy.defaultDataRoot) throws -> PinnedFolder {
        guard f.identity != nil else { throw FolderCheckError.needsReauth(f.hostPath) }
        let pinned = try openCanonical(f.hostPath)
        guard f.approves(pinned.snapshot) else { throw FolderCheckError.changed(f.hostPath) }
        try check(pinned.snapshot, acknowledged: f.sensitiveAck, home: home, dataRoot: dataRoot)
        pinned.sensitiveAck = f.sensitiveAck
        return pinned
    }

    /// A record without a volume UUID gains one only while its original dev/ino check still passes.
    public static func recordingVolume(_ f: AccountConfig.SharedFolder, home: String = NSHomeDirectory(),
                                       dataRoot: String = FolderPolicy.defaultDataRoot) -> AccountConfig.SharedFolder {
        guard f.hostVolume == nil, let pinned = try? pin(f, home: home, dataRoot: dataRoot) else { return f }
        var updated = f
        updated.hostVolume = pinned.volume
        return updated
    }

    /// Default alias under ~/share: the folder's basename, deduplicated (`app`, `app-2`, ...).
    public static func shareName(for hostPath: String, existing: [String]) -> String {
        var base = (normalize(hostPath) as NSString).lastPathComponent
        base = String(base.map { c in (c.isASCII && (c.isLetter || c.isNumber || "-_.".contains(c))) ? c : "-" })
        if !AttachCwd.validComponent(base) { base = "folder" }
        // Every character is ASCII after sanitizing, so character and UTF-8 byte counts agree.
        base = String(base.prefix(aliasByteLimit))
        var name = base
        var n = 2
        let taken = Set(existing.map { $0.lowercased() })
        while taken.contains(name.lowercased()) {
            let suffix = "-\(n)"
            name = base.prefix(aliasByteLimit - suffix.utf8.count) + suffix
            n += 1
        }
        return name
    }

    /// A folder entry for an approved snapshot (identity captured at approval time).
    public static func makeFolder(_ snap: FolderSnapshot, existing: [AccountConfig.SharedFolder], readOnly: Bool = false,
                                  sensitiveAck: Bool = false, alias: String? = nil,
                                  root: String = guestShareRoot) -> AccountConfig.SharedFolder {
        let taken = existing.map(\.shareName)
        let name = alias.flatMap { validateAlias($0, existing: taken) == nil ? $0 : nil }
            ?? shareName(for: snap.realPath, existing: taken)
        return AccountConfig.SharedFolder(id: "proj-" + randomToken(6).lowercased(), hostPath: snap.realPath,
                                          guestMount: "\(root)/\(name)", readOnly: readOnly,
                                          identity: snap.identity, volume: snap.volume, sensitiveAck: sensitiveAck)
    }

    private static func pathComponents(_ normalized: String) -> [ArraySlice<UInt8>] {
        Array(normalized.utf8).split(separator: 0x2F, omittingEmptySubsequences: true)
    }

    static func relativeComponents(of path: String, in directory: String) -> [String]? {
        let parts = pathComponents(path), ancestor = pathComponents(directory)
        guard parts.starts(with: ancestor) else { return nil }
        return parts.dropFirst(ancestor.count).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Pure component-based selection on already-resolved canonical paths.
    static func guestPath(forResolvedHost realPath: String, folders: [(hostPath: String, guestMount: String)]) -> String? {
        let pComponents = pathComponents(realPath)
        var best: (components: Int, mount: String, guest: String)?
        for f in folders {
            let matchedGuest: String
            let matchedComponents: Int
            if f.hostPath == "/" {
                guard realPath == "/" else { continue }
                matchedGuest = f.guestMount
                matchedComponents = 0
            } else {
                let hComponents = pathComponents(f.hostPath)
                guard !hComponents.isEmpty,
                      pComponents.count >= hComponents.count,
                      pComponents.starts(with: hComponents) else { continue }
                let tail = pComponents.dropFirst(hComponents.count)
                let suffix = tail.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/")
                matchedGuest = suffix.isEmpty ? f.guestMount : f.guestMount + "/" + suffix
                matchedComponents = hComponents.count
            }
            if best == nil || matchedComponents > best!.components
                || (matchedComponents == best!.components && f.guestMount < best!.mount) {
                best = (matchedComponents, f.guestMount, matchedGuest)
            }
        }
        return best?.guest
    }

    /// Maps a host path (e.g. the CLI's cwd) to its guest path if it lies in a shared folder.
    /// When nested shared folders cover the same path, selects the most specific match by real path components.
    public static func guestPath(forHost path: String, folders: [AccountConfig.SharedFolder]) -> String? {
        guestPath(forResolvedHost: normalize(path),
                  folders: folders.map { (normalize($0.hostPath), $0.guestMount) })
    }

    /// `~/projects/x` display form.
    public static func display(_ path: String, home: String = NSHomeDirectory()) -> String {
        let p = normalize(path), h = normalize(home)
        if p == h { return "~" }
        return p.hasPrefix(h + "/") ? "~" + p.dropFirst(h.count) : p
    }
}

/// Host↔guest clipboard rules: vsock only, foreground account only, toggle, 1 MiB cap.
public enum ClipboardPolicy {
    public struct Context: Equatable, Sendable {
        public var syncEnabled: Bool
        public var appActive: Bool
        public var windowKey: Bool
        public var isSelectedAccount: Bool
        public var browserVisible: Bool
        public init(syncEnabled: Bool, appActive: Bool, windowKey: Bool, isSelectedAccount: Bool, browserVisible: Bool) {
            self.syncEnabled = syncEnabled; self.appActive = appActive; self.windowKey = windowKey
            self.isSelectedAccount = isSelectedAccount; self.browserVisible = browserVisible
        }
    }

    public static func mayExchange(_ c: Context) -> Bool {
        c.syncEnabled && c.appActive && c.windowKey && c.isSelectedAccount && c.browserVisible
    }

    /// Guest → host: raw text size (written to the host pasteboard, never re-encoded).
    public static func fits(_ text: String) -> Bool { text.utf8.count <= GuestProtocol.clipboardMax }

    /// Host → guest: the *encoded* `clipboard_set` NDJSON line must stay ≤ 1 MiB (JSON escaping can
    /// grow text up to 6×; the guest drops any line over its 2 MiB vsock-1024 limit).
    public static func fitsHostToGuest(_ text: String) -> Bool { GuestProtocol.clipboardLineFits(text) }
}
