import Foundation

/// Where a `cch` session starts (`attach.cwd`), and whether the host directory gets shared on the way.
/// The question itself is asked in the user's terminal by `cch` (「共享当前目录？[Y/n]」): the app never
/// pops a window for it. Credential, home and data directories are never offered from the CLI.
public enum AttachCwd {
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
    }

    public static let skippedNotice = "当前目录未共享，已在账号环境的家目录（~）运行。之后可在 cchouse 的「项目文件夹」里添加。"

    /// - Parameters:
    ///   - folders: the account's usable shared folders (ones with an open issue excluded).
    ///   - inspect: `FolderPolicy.inspect` (injectable for tests).
    public static func resolve(_ cwd: String?, share: AttachShare, folders: [AccountConfig.SharedFolder], shareRoot: String,
                               home: String = NSHomeDirectory(), dataRoot: String = FolderPolicy.defaultDataRoot,
                               inspect: (String) throws -> FolderSnapshot = FolderPolicy.inspect) -> Outcome {
        if share == .skip { return .home(notice: skippedNotice) }
        guard let cwd, !cwd.isEmpty else { return .home(notice: nil) }
        if cwd == FolderPolicy.guestRoot || cwd.hasPrefix(FolderPolicy.guestRoot + "/") || cwd.hasPrefix("/home/") {
            return .guest(FolderPolicy.reroot(cwd, to: shareRoot))
        }
        let snap: FolderSnapshot
        do { snap = try inspect(cwd) } catch {
            return .home(notice: "当前目录无法共享（\(error)），已在账号环境的家目录（~）运行。")
        }
        var warning = FolderPolicy.warning(for: snap, home: home, dataRoot: dataRoot)
        if warning?.isBlocking != true {
            let verified: [(hostPath: String, guestMount: String)] = folders.compactMap { f in
                guard FolderPolicy.guestPath(forResolvedHost: snap.realPath, folders: [(f.hostPath, f.guestMount)]) != nil,
                      let canonical = try? FolderPolicy.verify(f, home: home, dataRoot: dataRoot) else {
                    return nil
                }
                return (canonical, f.guestMount)
            }
            if let g = FolderPolicy.guestPath(forResolvedHost: snap.realPath, folders: verified) { return .guest(g) }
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
        case .allow(let identity):
            guard identity == snap.identity else {
                return .refuse("「\(FolderPolicy.display(snap.realPath, home: home))」在确认后被替换或改为指向别处，已拒绝共享，请重新运行。")
            }
            return .share(snap)
        }
    }

    /// The terminal line for a directory `cch` will not offer to share.
    public static func notice(for w: FolderPolicy.Warning, path: String) -> String {
        let tail = "已在账号环境的家目录（~）运行。"
        switch w {
        case .homeDirectory:
            return "「\(path)」是你的整个家目录（含密钥与浏览器数据），不会共享给账号环境；\(tail)请 cd 到具体项目文件夹再运行。"
        case .sensitive(let name):
            return "「\(path)」位于存放密钥或凭据的「\(name)」中，不会从终端共享；\(tail)如确需共享，请在 cchouse 的「项目文件夹」里手动添加。"
        case .systemRoot:
            return "不能共享系统根目录；\(tail)"
        case .dataDirectory:
            return "「\(path)」与 cchouse 数据目录（内有节点密钥）重叠，任何情况下都不能共享；\(tail)"
        }
    }
}
