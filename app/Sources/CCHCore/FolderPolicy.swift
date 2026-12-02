import Darwin
import Foundation

/// st_dev / st_ino of a directory: survives renames of *other* paths, changes if the directory at a
/// path is replaced (or a symlink is re-pointed).
public struct FolderIdentity: Codable, Equatable, Sendable {
    public var dev: UInt64
    public var ino: UInt64
    public init(dev: UInt64, ino: UInt64) { self.dev = dev; self.ino = ino }
}

/// What the user is (or was) actually approving: the resolved real directory and its identity.
public struct FolderSnapshot: Equatable, Sendable {
    public var realPath: String
    public var identity: FolderIdentity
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
    fileprivate init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    /// The pinned vnode is still at `path` (no rename/replace since pinning).
    public var isStillInPlace: Bool {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) != -1, String(cString: buf) == path else { return false }
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return FolderIdentity(dev: UInt64(UInt32(bitPattern: st.st_dev)), ino: UInt64(st.st_ino)) == identity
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
            case .empty: return "请输入虚拟机内目录别名"
            case .invalidChars: return "别名仅支持字母、数字、点、横线或下划线"
            case .reserved: return "非法目录名"
            case .taken(let a): return "别名 \"\(a)\" 已被占用，请换一个名称"
            }
        }
    }

    /// `[A-Za-z0-9._-]+`, not `.`/`..`, at most 64 bytes, unique among `existing` share names.
    public static func validateAlias(_ alias: String, existing: [String]) -> AliasError? {
        if alias.isEmpty { return .empty }
        let ok = alias.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "._-".unicodeScalars.contains($0) }
        if !ok || alias.utf8.count > 64 { return .invalidChars }
        if alias == "." || alias == ".." { return .reserved }
        if existing.contains(alias) { return .taken(alias) }
        return nil
    }

    public enum Warning: Equatable, Sendable {
        case homeDirectory, sensitive(String), systemRoot, dataDirectory

        public var message: String {
            switch self {
            case .dataDirectory: return "这是 cchouse 的数据目录、其中的子目录或包含它的上级目录（内有节点密钥），任何情况下都不能共享给客机。"
            case .homeDirectory: return "这是你的整个家目录，客机将能读写里面所有文件（含密钥与浏览器数据）。建议只添加具体项目文件夹。"
            case .sensitive(let name): return "「\(name)」存放密钥或凭据，挂进客机后账号环境可直接读取。确定要共享吗？"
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

    /// True when `p` (normalized) equals, lies inside, or contains the data directory — under both its
    /// realpath and its lexical spelling (the directory may not exist yet, or be reached via a link).
    public static func overlapsDataRoot(_ p: String, dataRoot: String) -> Bool {
        var lexical = ((dataRoot as NSString).expandingTildeInPath as NSString).standardizingPath
        while lexical.count > 1 && lexical.hasSuffix("/") { lexical.removeLast() }
        for d in Set([normalize(dataRoot), lexical]) where !d.isEmpty {
            if p == d || p.hasPrefix(d + "/") || d.hasPrefix(p == "/" ? "/" : p + "/") { return true }
        }
        return false
    }

    /// Returns a warning when `path` is `/`, overlaps the data directory, is $HOME, or contains/is a
    /// credential dir. The first two are blocking.
    public static func warning(for path: String, home: String = NSHomeDirectory(),
                               dataRoot: String = FolderPolicy.defaultDataRoot) -> Warning? {
        let p = normalize(path), h = normalize(home)
        if p == "/" { return .systemRoot }
        if overlapsDataRoot(p, dataRoot: dataRoot) { return .dataDirectory }
        if p == h { return .homeDirectory }
        if h.hasPrefix(p + "/") { return .homeDirectory } // ancestor of $HOME (e.g. /Users)
        if p.hasPrefix(h + "/") {
            let rel = String(p.dropFirst(h.count + 1))
            if let first = rel.split(separator: "/").first, sensitiveNames.contains(String(first)) {
                return .sensitive("~/" + first)
            }
        }
        return nil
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
        return FolderSnapshot(realPath: real, identity: FolderIdentity(dev: UInt64(UInt32(bitPattern: st.st_dev)), ino: UInt64(st.st_ino)))
    }

    /// The approval moment (confirm dialog): `path` must still resolve to exactly what the user was
    /// shown, and must not have become sensitive. Returns the fresh snapshot.
    public static func revalidate(_ shown: FolderSnapshot, allowWarning: Bool = false, home: String = NSHomeDirectory(),
                                  dataRoot: String = FolderPolicy.defaultDataRoot) throws -> FolderSnapshot {
        let now = try inspect(shown.realPath)
        guard now == shown else { throw FolderCheckError.changed(shown.realPath) }
        try check(now.realPath, acknowledged: allowWarning, home: home, dataRoot: dataRoot)
        return now
    }

    private static func check(_ path: String, acknowledged: Bool, home: String, dataRoot: String) throws {
        guard let w = warning(for: path, home: home, dataRoot: dataRoot) else { return }
        if w.isBlocking { throw FolderCheckError.blocked(w) }
        if !acknowledged { throw FolderCheckError.sensitive(w) }
    }

    /// Boot / hot-mount / save: the stored folder must still be the approved directory. Returns the
    /// kernel's canonical path (see `pin`).
    public static func verify(_ f: AccountConfig.SharedFolder, home: String = NSHomeDirectory(),
                              dataRoot: String = FolderPolicy.defaultDataRoot) throws -> String {
        try pin(f, home: home, dataRoot: dataRoot).path
    }

    /// Opens the approved directory itself and proves it is still the one the user approved:
    /// `open(O_RDONLY|O_DIRECTORY|O_NOFOLLOW)` (a final-component symlink fails), `fstat` identity ==
    /// the stored st_dev/st_ino, and `fcntl(F_GETPATH)` — the kernel's path for *that* vnode, which
    /// exposes any swapped intermediate link — must equal the approved realpath. The sensitivity and
    /// data-directory rules then run again on that kernel path. The returned fd stays open for as long
    /// as the caller keeps the `PinnedFolder`.
    public static func pin(_ f: AccountConfig.SharedFolder, home: String = NSHomeDirectory(),
                           dataRoot: String = FolderPolicy.defaultDataRoot) throws -> PinnedFolder {
        guard let approved = f.identity else { throw FolderCheckError.needsReauth(f.hostPath) }
        let fd = Darwin.open(f.hostPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { throw FolderCheckError.missing(f.hostPath) }
            throw FolderCheckError.changed(f.hostPath) // ELOOP (now a link), ENOTDIR (now a file), …
        }
        let pinned = PinnedFolder(fd: fd)
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw FolderCheckError.changed(f.hostPath) }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) != -1 else { throw FolderCheckError.changed(f.hostPath) }
        let canonical = String(cString: buf)
        let identity = FolderIdentity(dev: UInt64(UInt32(bitPattern: st.st_dev)), ino: UInt64(st.st_ino))
        guard canonical == f.hostPath, identity == approved else { throw FolderCheckError.changed(f.hostPath) }
        try check(canonical, acknowledged: f.sensitiveAck, home: home, dataRoot: dataRoot)
        pinned.path = canonical
        pinned.identity = identity
        return pinned
    }

    /// Default alias under ~/share: the folder's basename, deduplicated (`app`, `app-2`, ...).
    public static func shareName(for hostPath: String, existing: [String]) -> String {
        var base = (normalize(hostPath) as NSString).lastPathComponent
        base = String(base.map { c in (c.isASCII && (c.isLetter || c.isNumber || "-_.".contains(c))) ? c : "-" })
        if base.isEmpty || base == "." || base == ".." { base = "folder" }
        var name = base, n = 2
        let taken = Set(existing)
        while taken.contains(name) { name = "\(base)-\(n)"; n += 1 }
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
                                          identity: snap.identity, sensitiveAck: sensitiveAck)
    }

    /// Maps a host path (e.g. the CLI's cwd) to its guest path if it lies in a shared folder.
    public static func guestPath(forHost path: String, folders: [AccountConfig.SharedFolder]) -> String? {
        let p = normalize(path)
        for f in folders {
            let h = normalize(f.hostPath)
            if p == h { return f.guestMount }
            if p.hasPrefix(h + "/") { return f.guestMount + String(p.dropFirst(h.count)) }
        }
        return nil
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
