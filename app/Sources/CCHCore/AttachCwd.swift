import Darwin
import Foundation

/// Where a `cch` session starts (`attach.cwd`), and whether the host directory gets shared on the way.
/// The question itself is asked in the user's terminal by `cch` (「共享当前目录？[Y/n]」): the app never
/// pops a window for it. Credential, home and data directories are never offered from the CLI.
public enum AttachCwd {
    public static let interruptWarning = "其他终端里正在跑的命令可能会读写文件失败。请先保存文件，或等命令跑完再共享。"
    public static let reopenNotice = "已共享。如果原来的终端读写失败，请重新进入项目并重新打开文件。"

    public static let reservedShare = "__cchouse_transfer__"

    public static func containsReservedShare(_ path: String) -> Bool {
        path.utf8.split(separator: 0x2F).contains { $0.elementsEqual(reservedShare.utf8) }
    }

    public static func validAbsolutePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.utf8.contains(0) && !containsReservedShare(path)
    }

    public static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name != reservedShare &&
            name.utf8.count <= 255 && !name.utf8.contains(0) && !name.utf8.contains(0x2F)
    }

    public enum StrictOutcome: Equatable, Sendable {
        case home(notice: String?)
        case guestPath(String)
        case mounted(name: String, components: [String], displayPath: String, root: FolderSnapshot)
        case ask(FolderSnapshot)
        case share(FolderSnapshot)
        case unavailable
        case changed
    }

    public static func strict(_ cwd: AttachV2.Cwd, share: AttachShare, tty: Bool,
                              folders: [AccountConfig.SharedFolder], home: String = NSHomeDirectory(),
                              dataRoot: String) -> StrictOutcome {
        switch cwd {
        case .guestHome: return .home(notice: nil)
        case .guestPath(let path): return validAbsolutePath(path) ? .guestPath(path) : .unavailable
        case .host(let path):
            guard validAbsolutePath(path) else { return .unavailable }
            if share == .skip && tty { return .home(notice: skippedNotice) }
            // Keep the identity verified now: the device number in the record may predate a restart.
            let verifiedFolders = folders.compactMap { folder -> (folder: AccountConfig.SharedFolder, root: FolderSnapshot)? in
                guard let pin = try? FolderPolicy.pin(folder, home: home, dataRoot: dataRoot),
                      pin.path.utf8.elementsEqual(folder.hostPath.utf8) else { return nil }
                return (folder, pin.snapshot)
            }
            guard !hasInvalidSharedTail(path, folders: verifiedFolders.map(\.folder)) else { return .unavailable }
            guard let snap = try? FolderPolicy.inspect(path), validAbsolutePath(snap.realPath),
                  FolderPolicy.isReadableDirectory(snap),
                  FolderPolicy.warning(for: snap, home: home, dataRoot: dataRoot) == nil else { return .unavailable }
            let candidates = verifiedFolders.compactMap { folder, root -> (AccountConfig.SharedFolder, [String], FolderSnapshot)? in
                guard let parts = FolderPolicy.relativeComponents(of: snap.realPath, in: folder.hostPath) else { return nil }
                return (folder, parts, root)
            }
            if let (folder, parts, root) = candidates.min(by: {
                $0.1.count == $1.1.count ? $0.0.guestMount < $1.0.guestMount : $0.1.count < $1.1.count
            }) {
                guard validComponent(folder.shareName), parts.allSatisfy(validComponent) else { return .unavailable }
                // A concurrent mount must not bypass the identity or read-only limit of the retry.
                if case .allow(let identity, let readOnly) = share {
                    guard identity == snap.identity, !readOnly || (folder.readOnly && parts.isEmpty) else { return .changed }
                }
                let display = ([folder.guestMount] + parts).joined(separator: "/")
                return .mounted(name: folder.shareName, components: parts, displayPath: display, root: root)
            }
            if case .allow(let identity, _) = share, tty {
                return identity == snap.identity ? .share(snap) : .changed
            }
            return .ask(snap)
        }
    }

    private static func hasInvalidSharedTail(_ path: String, folders: [AccountConfig.SharedFolder]) -> Bool {
        guard !folders.isEmpty else { return false }
        let components = path.utf8.split(separator: 0x2F).map { String(decoding: $0, as: UTF8.self) }
        var prefix = ""
        for index in components.indices {
            prefix += "/" + components[index]
            // Resolve aliases above the share (such as /tmp), then check the original
            // components below it. The guest opens those directories with O_NOFOLLOW.
            guard var directory = FolderPolicy.realPath(prefix) else { break }
            guard folders.contains(where: {
                FolderPolicy.relativeComponents(of: directory, in: $0.hostPath) != nil
            }) else { continue }
            for component in components.dropFirst(index + 1) {
                guard validComponent(component) else { return true }
                directory += "/" + component
                var metadata = stat()
                guard lstat(directory, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFDIR else { return true }
            }
            return false
        }
        return false
    }

    public enum Outcome: Equatable, Sendable {
        /// Start in this guest directory (already shared, or a guest path).
        case guest(String)
        /// Start in the account home (`~`); `notice` (if any) is printed by `cch`.
        case home(notice: String?)
        /// Not shared yet: `cch` should ask, then re-send with `.allow(identity)` / `.skip`.
        case ask(FolderSnapshot)
        /// The user said yes and the directory is still the one they were asked about: share it.
        case share(FolderSnapshot)
        /// The directory changed between the question and the answer: nothing is shared.
        case refuse(String)
        case unavailable
    }

    public static let approvalChanged = "目录或共享权限已变化，请重新运行。"
    public static let skippedNotice = "当前目录未共享，已在环境的家目录（~）运行。之后可在 cchouse 的「文件夹访问」里添加。"

    /// - Parameters:
    ///   - folders: the account's usable shared folders (ones with an open issue excluded).
    ///   - inspect: `FolderPolicy.inspect` (injectable for tests).
    public static func resolve(_ cwd: String?, share: AttachShare, folders: [AccountConfig.SharedFolder], shareRoot: String,
                               home: String = NSHomeDirectory(), dataRoot: String = FolderPolicy.defaultDataRoot,
                               inspect: (String) throws -> FolderSnapshot = FolderPolicy.inspect) -> Outcome {
        if let cwd, containsReservedShare(cwd) { return .unavailable }
        if share == .skip { return .home(notice: skippedNotice) }
        guard let cwd, !cwd.isEmpty else { return .home(notice: nil) }
        if cwd == FolderPolicy.guestRoot || cwd.hasPrefix(FolderPolicy.guestRoot + "/") || cwd.hasPrefix("/home/") {
            return .guest(FolderPolicy.reroot(cwd, to: shareRoot))
        }
        let snap: FolderSnapshot
        do { snap = try inspect(cwd) } catch {
            return .home(notice: "当前目录无法共享（\(error)），已在环境的家目录（~）运行。")
        }
        if containsReservedShare(snap.realPath) { return .unavailable }
        var warning = FolderPolicy.warning(for: snap, home: home, dataRoot: dataRoot)
        if warning?.isBlocking != true {
            let verified: [(hostPath: String, guestMount: String)] = folders.compactMap { f in
                guard FolderPolicy.guestPath(forResolvedHost: snap.realPath, folders: [(f.hostPath, f.guestMount)]) != nil,
                      let canonical = try? FolderPolicy.verify(f, home: home, dataRoot: dataRoot) else {
                    return nil
                }
                return (canonical, f.guestMount)
            }
            if let g = FolderPolicy.guestPath(forResolvedHost: snap.realPath, folders: verified) {
                if case .allow(let identity, let readOnly) = share {
                    guard identity == snap.identity, !readOnly || folders.contains(where: {
                        $0.readOnly && $0.guestMount == g && $0.hostPath.utf8.elementsEqual(snap.realPath.utf8) && $0.approves(snap)
                    }) else { return .refuse(approvalChanged) }
                }
                return containsReservedShare(g) ? .unavailable : .guest(g)
            }
        }
        if warning == .dataDirectory, FolderPolicy.isHomeOrAncestor(snap, home: home) {
            // `~` (or above it) also contains the data directory; the home wording is the useful one
            // there. Either way nothing is shared.
            warning = .homeDirectory
        }
        if let w = warning {
            return .home(notice: notice(for: w, path: FolderPolicy.display(snap.realPath, home: home)))
        }
        switch share {
        case .ask: return .ask(snap)
        case .skip: return .home(notice: skippedNotice)
        case .allow(let identity, _):
            guard identity == snap.identity else {
                return .refuse("「\(FolderPolicy.display(snap.realPath, home: home))」在确认后被替换或改为指向别处，已拒绝共享，请重新运行。")
            }
            return .share(snap)
        }
    }

    /// The terminal line for a directory `cch` will not offer to share.
    public static func notice(for w: FolderPolicy.Warning, path: String) -> String {
        let tail = "已在环境的家目录（~）运行。"
        switch w {
        case .homeDirectory:
            return "「\(path)」是你的整个家目录（含密钥与浏览器数据），不会共享给环境；\(tail)请 cd 到具体项目文件夹再运行。"
        case .sensitive(let name):
            return "「\(path)」位于存放密钥或凭据的「\(name)」中，不会从终端共享；\(tail)如确需共享，请在 cchouse 的「文件夹访问」里手动添加。"
        case .systemRoot:
            return "不能共享系统根目录；\(tail)"
        case .dataDirectory:
            return "「\(path)」与 cchouse 数据目录（内有代理密钥）重叠，任何情况下都不能共享；\(tail)"
        }
    }
}
