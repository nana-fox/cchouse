import AppKit
import CCHCore
import Foundation

/// 偏好设置 → 「安装 cch 命令行工具」: a symlink to the `cch` inside this app bundle, in
/// `/usr/local/bin` when writable, else `~/.local/bin` (no admin needed; PATH hint shown).
/// Only symlinks are ever created or removed. A regular file, or a symlink that does not point at a cchouse
/// `cch`, at either path is a conflict: nothing is written and the user is told which path to clear.
struct CLIInstaller {
    enum Status: Equatable {
        /// No bundled `cch` (running from `swift run`, not from cchouse.app).
        case unavailable
        case notInstalled
        case installed(String)
        /// A link that points at another (moved / old) cchouse copy or at nothing: reinstall fixes it.
        case stale(String)
        /// Something that is not our symlink already sits at that path.
        case foreign(String)
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    static let systemLink = "/usr/local/bin/cch"
    static var userLink: String { NSHomeDirectory() + "/.local/bin/cch" }

    /// The executable to link to (nil outside an app bundle).
    var bundled: String?
    /// Candidate link paths, most preferred first.
    var links: [String]

    static var current: CLIInstaller {
        let b = Bundle.main.resourceURL?.appendingPathComponent("bin/cch").path
        return make(bundled: b.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil })
    }

    /// The dev bundle never links, repairs or removes the global `cch`: those links belong to the release.
    static func make(bundled: String?, devBuild: Bool = DevBuild.current) -> CLIInstaller {
        CLIInstaller(bundled: devBuild ? nil : bundled, links: [systemLink, userLink])
    }

    var status: Status {
        guard let bundled else { return .unavailable }
        var fallback: Status = .notInstalled
        for link in links {
            switch Self.classify(link, bundled: bundled) {
            case .ours: return .installed(link)
            case .stale: if case .notInstalled = fallback { fallback = .stale(link) }
            case .foreign: if case .notInstalled = fallback { fallback = .foreign(link) }
            case .absent: break
            }
        }
        return fallback
    }

    /// Links `cch` into the first usable directory (an existing stale link is repaired in place).
    /// Returns the link path.
    @discardableResult
    func install() throws -> String {
        guard let bundled else { throw Failure(description: "只有从 cchouse.app 运行时才能安装 cch") }
        if case .installed(let at) = status { return at }
        if let conflict = Self.conflict(in: links, bundled: bundled) { throw conflict }
        let fm = FileManager.default
        var targets = links.filter { Self.classify($0, bundled: bundled) == .stale }
        targets += links.filter { Self.classify($0, bundled: bundled) == .absent }
        for link in targets {
            let dir = (link as NSString).deletingLastPathComponent
            if !fm.fileExists(atPath: dir) {
                // Only our own per-user dir is created; /usr/local/bin is never created without admin rights.
                guard link != Self.systemLink else { continue }
                try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            }
            guard access(dir, W_OK) == 0 else { continue }
            // Atomic: a temporary link renamed over the old one (never a window without `cch`).
            let tmp = dir + "/.cch-\(UUID().uuidString.prefix(8))"
            guard symlink(bundled, tmp) == 0 else { continue }
            guard rename(tmp, link) == 0 else { unlink(tmp); continue }
            return link
        }
        throw Failure(description: "没有可写的安装目录（\(links.map { ($0 as NSString).deletingLastPathComponent }.joined(separator: "、"))）")
    }

    /// Removes every link of ours (current or stale); returns the paths that could not be removed (need admin).
    @discardableResult
    func uninstall() -> [String] {
        guard let bundled else { return [] }
        var left: [String] = []
        for link in links where [.ours, .stale].contains(Self.classify(link, bundled: bundled)) {
            if unlink(link) != 0 && errno != ENOENT { left.append(link) }
        }
        return left
    }

    /// The first path holding something that is not ours (a regular file, a directory, a foreign symlink).
    static func conflict(in links: [String], bundled: String) -> Failure? {
        guard let at = links.first(where: { classify($0, bundled: bundled) == .foreign }) else { return nil }
        var st = stat()
        let what = lstat(at, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK ? "一个指向其他程序的符号链接" : "一个不属于 cchouse 的文件"
        return Failure(description: "无法安装：\(at) 已存在\(what)，为避免覆盖已保留原文件。请先手动移除或改名后重试")
    }

    /// `/usr/local/bin/cch` through the standard administrator prompt (link or remove only, fixed command).
    /// Linking refuses a foreign `cch` there both before asking and again inside the privileged shell.
    static func runPrivileged(link bundled: String?) throws {
        let cmd: String
        if let bundled {
            if let conflict = conflict(in: [systemLink], bundled: bundled) { throw conflict }
            // Never `ln -sf` over a real file, even if one appeared after the check above.
            cmd = "/bin/mkdir -p /usr/local/bin && { [ ! -e \(systemLink) ] || [ -L \(systemLink) ]; } && "
                + "/bin/ln -sfn \(shellQuote(bundled)) \(systemLink)"
        } else {
            cmd = "[ ! -L \(systemLink) ] || /bin/rm -f \(systemLink)"
        }
        let source = "do shell script \"\(appleScriptEscape(cmd))\" with administrator privileges"
        var err: NSDictionary?
        guard let script = NSAppleScript(source: source) else { throw Failure(description: "无法请求管理员权限") }
        script.executeAndReturnError(&err)
        if let err {
            let code = err[NSAppleScript.errorNumber] as? Int
            if code == -128 { throw Failure(description: "已取消") }
            if bundled != nil, let c = conflict(in: [systemLink], bundled: bundled!) { throw c }
            throw Failure(description: "管理员操作失败：\(err[NSAppleScript.errorMessage] as? String ?? "未知错误")")
        }
    }

    /// The line to add to the shell profile when `cch` lands in `~/.local/bin`.
    static func pathHint(for link: String) -> String? {
        link == userLink ? #"export PATH="$HOME/.local/bin:$PATH""# : nil
    }

    // MARK: -

    enum Kind: Equatable { case absent, ours, stale, foreign }

    static func classify(_ link: String, bundled: String) -> Kind {
        var st = stat()
        guard lstat(link, &st) == 0 else { return .absent }
        guard (st.st_mode & S_IFMT) == S_IFLNK else { return .foreign }
        guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link) else { return .foreign }
        let abs = dest.hasPrefix("/") ? dest : ((link as NSString).deletingLastPathComponent as NSString).appendingPathComponent(dest)
        if realPath(abs) != nil && realPath(abs) == realPath(bundled) { return .ours }
        // Another cchouse copy (moved app, dev build, old install.sh link), live or dangling: ours to replace.
        // Anything else, dangling or not, belongs to someone else.
        if isCchouseBinary(abs) { return .stale }
        return .foreign
    }

    /// `…/cchouse*.app/Contents/Resources/bin/cch` (any copy of the app) or a `cli/.build/…/cch` dev build
    /// (what the old cli/scripts/install.sh linked).
    static func isCchouseBinary(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.last == "cch" else { return false }
        if parts.count >= 5, parts.suffix(4) == ["Contents", "Resources", "bin", "cch"] {
            let app = parts[parts.count - 5].lowercased()
            return app.hasSuffix(".app") && app.hasPrefix("cchouse")
        }
        if let b = parts.firstIndex(of: ".build"), b > 0, parts[b - 1] == "cli" { return true }
        return false
    }

    private static func realPath(_ p: String) -> String? {
        guard let r = Darwin.realpath(p, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

    static func appleScriptEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}
