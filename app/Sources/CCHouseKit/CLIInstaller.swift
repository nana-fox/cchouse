import CCHCore
import Foundation
import os

/// 偏好设置 → 「安装 cch 命令行工具」: two symlinks to the `cch` inside this app bundle, in
/// `/usr/local/bin` when writable, else `~/.local/bin` (no admin needed; PATH hint shown).
/// A regular file, directory, or foreign symlink at either path blocks installation.
struct CLIInstaller {
    enum Status: Equatable {
        /// No bundled `cch` (running from `swift run`, not from cchouse.app).
        case unavailable
        case notInstalled
        case installed(String)
        /// An incomplete pair or a link to another (moved / old) cchouse copy.
        case stale(String)
        /// Something that is not our symlink already sits at that path.
        case foreign(String)
    }

    struct Failure: Error, CustomStringConvertible { let description: String }

    static let systemLink = "/usr/local/bin/cch"
    static var userLink: String { NSHomeDirectory() + "/.local/bin/cch" }
    static let systemClaudeLink = "/usr/local/bin/cch-claude"
    static var userClaudeLink: String { NSHomeDirectory() + "/.local/bin/cch-claude" }

    static func claudeLink(for cchLink: String) -> String {
        ((cchLink as NSString).deletingLastPathComponent as NSString).appendingPathComponent("cch-claude")
    }

    static func pairedLinks(for links: [String]) -> [String] {
        links.flatMap { [$0, claudeLink(for: $0)] }
    }

    /// The executable to link to (nil outside an app bundle).
    var bundled: String?
    /// Candidate link paths, most preferred first.
    var links: [String]

    static var current: CLIInstaller {
        let b = Bundle.main.resourceURL?.appendingPathComponent("bin/cch").path
        return make(bundled: b.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil })
    }

    /// The dev bundle never manages the CLI links installed by the release.
    static func make(bundled: String?, devBuild: Bool = DevBuild.current) -> CLIInstaller {
        CLIInstaller(bundled: devBuild ? nil : bundled, links: [systemLink, userLink])
    }

    var status: Status {
        guard let bundled else { return .unavailable }
        var fallback: Status = .notInstalled
        for link in links {
            let claude = Self.claudeLink(for: link)
            let cchKind = Self.classify(link, bundled: bundled)
            let claudeKind = Self.classify(claude, bundled: bundled)
            if cchKind == .ours && claudeKind == .ours { return .installed(link) }
            if case .notInstalled = fallback {
                if cchKind == .foreign { fallback = .foreign(link) }
                else if claudeKind == .foreign { fallback = .foreign(claude) }
                else if cchKind != .absent || claudeKind != .absent { fallback = .stale(link) }
            }
        }
        return fallback
    }

    /// Links both command names, repairing an existing installation first. Returns the `cch` path.
    @discardableResult
    func install() throws -> String {
        guard let bundled else { throw Failure(description: "只有从 cchouse.app 运行时才能安装 cch") }
        if case .installed(let at) = status { return at }
        if let conflict = Self.conflict(in: links, bundled: bundled) { throw conflict }
        let fm = FileManager.default
        var repairs: [String] = [], fresh: [String] = []
        for link in links {
            let kinds = Self.pairedLinks(for: [link]).map { Self.classify($0, bundled: bundled) }
            if kinds.contains(.ours) || kinds.contains(.stale) { repairs.append(link) }
            else { fresh.append(link) }
        }
        for link in repairs + fresh {
            let dir = (link as NSString).deletingLastPathComponent
            if !fm.fileExists(atPath: dir) {
                // Only our own per-user dir is created; /usr/local/bin is never created without admin rights.
                guard link != Self.systemLink else { continue }
                try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            }
            guard access(dir, W_OK) == 0 else { continue }
            if let conflict = Self.conflict(in: [link], bundled: bundled) { throw conflict }
            var st = stat()
            let hadCch = lstat(link, &st) == 0
            guard Self.publishLink(link, to: bundled, in: dir) else { continue }
            guard Self.publishLink(Self.claudeLink(for: link), to: bundled, in: dir) else {
                if !hadCch, (try? fm.destinationOfSymbolicLink(atPath: link)) == bundled { unlink(link) }
                continue
            }
            return link
        }
        throw Failure(description: "没有可写的安装目录（\(links.map { ($0 as NSString).deletingLastPathComponent }.joined(separator: "、"))）")
    }

    /// Removes every link of ours (current or stale); returns the paths that could not be removed (need admin).
    @discardableResult
    func uninstall() -> [String] {
        guard let bundled else { return [] }
        var left: [String] = []
        for link in Self.pairedLinks(for: links) where [.ours, .stale].contains(Self.classify(link, bundled: bundled)) {
            if unlink(link) != 0 && errno != ENOENT { left.append(link) }
        }
        return left
    }

    /// The first path holding something that is not ours (a regular file, a directory, a foreign symlink).
    static func conflict(in links: [String], bundled: String) -> Failure? {
        guard let at = pairedLinks(for: links).first(where: { classify($0, bundled: bundled) == .foreign }) else { return nil }
        var st = stat()
        let what = lstat(at, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK ? "一个指向其他程序的符号链接" : "一个不属于 cchouse 的文件"
        return Failure(description: "无法安装：\(at) 已存在\(what)，为避免覆盖已保留原文件。请先手动移除或改名后重试")
    }

    private static func publishLink(_ link: String, to bundled: String, in dir: String) -> Bool {
        let temporary = dir + "/.cch-tmp-\(UUID().uuidString)"
        guard symlink(bundled, temporary) == 0 else { return false }
        if rename(temporary, link) == 0 { return true }
        unlink(temporary)
        return false
    }

    /// Verify both names after the administrator prompt and before publishing either link.
    static func privilegedShellCommand(link bundled: String?,
                                       systemLinks: [String] = [systemLink, systemClaudeLink]) -> String {
        guard let first = systemLinks.first else { return ":" }
        let paths = systemLinks.map(shellQuote).joined(separator: " ")
        let readTarget = #"""
        read_target() {
            [ -L "$1" ] || return 1
            target=$(/usr/bin/readlink -n "$1" && printf '.') || return 1
            target=${target%.}
            case "$target" in
                /*) abs=$target ;;
                *) abs="${1%/*}/$target" ;;
            esac
        }
        managed_target() {
            case "$abs" in
                */[Cc][Cc][Hh][Oo][Uu][Ss][Ee]*.[Aa][Pp][Pp]/Contents/Resources/bin/cch|*/cli/.build/*/cch) return 0 ;;
                *) return 1 ;;
            esac
        }
        """#
        guard let bundled else {
            return """
            set -e
            \(readTarget)
            for p in \(paths); do
                if read_target "$p" && managed_target; then /bin/rm -f "$p"; fi
            done
            """
        }
        let dir = shellQuote((first as NSString).deletingLastPathComponent)
        return """
        set -e
        \(readTarget)
        bundled=\(shellQuote(bundled))
        dir=\(dir)
        /bin/mkdir -p "$dir"
        for p in \(paths); do
            if [ ! -e "$p" ] && [ ! -L "$p" ]; then continue; fi
            read_target "$p" && { [ "$abs" = "$bundled" ] || managed_target; } || exit 17
        done
        stage=$(/usr/bin/mktemp -d "$dir/.cch-tmp-$$-XXXXXX")
        trap '/bin/rm -rf "$stage"' EXIT
        trap 'exit 1' HUP INT TERM
        index=0
        for p in \(paths); do
            index=$((index + 1))
            /bin/ln -s "$bundled" "$stage/$index"
        done
        index=0
        for p in \(paths); do
            index=$((index + 1))
            /bin/mv -fh "$stage/$index" "$p"
        done
        """
    }

    struct OsascriptResult: Equatable, Sendable {
        let exitCode: Int32
        let stderr: String
    }

    static func isUserCanceled(stderr: String) -> Bool {
        stderr.contains("(-128)")
    }

    /// Runs `/usr/bin/osascript` asynchronously off `@MainActor` (and off the Swift cooperative thread pool),
    /// feeding `source` via stdin so the privileged shell command never appears in process `argv`.
    static func runOsascript(
        _ source: String,
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/osascript")
    ) async throws -> OsascriptResult {
        final class ProcessBox: @unchecked Sendable {
            private let lock = NSLock()
            private var process: Process?
            private var cancelled = false

            func attach(_ p: Process) -> Bool {
                lock.withLock {
                    if cancelled { return false }
                    process = p
                    return true
                }
            }

            var isCancelled: Bool { lock.withLock { cancelled } }

            func cancel() {
                let target: Process? = lock.withLock {
                    cancelled = true
                    return process
                }
                if let target, target.isRunning { target.terminate() }
            }
        }

        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    guard !box.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let process = Process()
                    process.executableURL = executableURL
                    let inPipe = Pipe()
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    process.standardInput = inPipe
                    process.standardOutput = outPipe
                    process.standardError = errPipe
                    do {
                        try process.run()
                    } catch {
                        try? inPipe.fileHandleForWriting.close()
                        continuation.resume(throwing: Failure(description: "无法请求管理员权限"))
                        return
                    }
                    guard box.attach(process) else {
                        if process.isRunning { process.terminate() }
                        try? inPipe.fileHandleForWriting.close()
                        process.waitUntilExit()
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    // Drain stdout & stderr concurrently so child output can never fill a pipe buffer and deadlock.
                    let stderrBox = OSAllocatedUnfairLock(initialState: Data())
                    let drainGroup = DispatchGroup()
                    drainGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        defer { drainGroup.leave() }
                        _ = try? outPipe.fileHandleForReading.readToEnd()
                    }
                    drainGroup.enter()
                    DispatchQueue.global(qos: .utility).async {
                        defer { drainGroup.leave() }
                        let data = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
                        stderrBox.withLock { $0 = data }
                    }

                    try? inPipe.fileHandleForWriting.write(contentsOf: Data(source.utf8))
                    try? inPipe.fileHandleForWriting.close()

                    process.waitUntilExit()
                    drainGroup.wait()
                    if box.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let errText = String(data: stderrBox.withLock { $0 }, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(returning: OsascriptResult(exitCode: process.terminationStatus, stderr: errText))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// Link or remove both system commands through the standard administrator prompt without blocking `@MainActor`.
    static func runPrivileged(
        link bundled: String?,
        systemLink: String = Self.systemLink,
        runScript: @escaping @Sendable (String) async throws -> OsascriptResult = { try await runOsascript($0) }
    ) async throws {
        if let bundled, let conflict = conflict(in: [systemLink], bundled: bundled) { throw conflict }
        let cmd = privilegedShellCommand(link: bundled, systemLinks: [systemLink, claudeLink(for: systemLink)])
        let source = "do shell script \"\(appleScriptEscape(cmd))\" with administrator privileges"
        let result = try await runScript(source)
        if result.exitCode != 0 {
            if isUserCanceled(stderr: result.stderr) { throw Failure(description: "已取消") }
            if let bundled, let conflict = conflict(in: [systemLink], bundled: bundled) { throw conflict }
            let detail = result.stderr.isEmpty ? "未知错误" : result.stderr
            throw Failure(description: "管理员操作失败：\(detail)")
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
