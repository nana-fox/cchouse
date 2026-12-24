import Darwin
import Foundation

/// Checks whether a shared working directory can reach its Git metadata in the guest.
public enum GitWorktreeDiagnostic {
    public static func notice(hostCwd: String, sharedRoots: [String], samePathActive: Bool = false,
                              home: String = NSHomeDirectory()) -> String? {
        guard let (worktree, gitFile) = findGitEntry(from: hostCwd),
              let line = firstLine(of: gitFile), line.hasPrefix("gitdir:") else { return nil }
        let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty, !target.utf8.contains(0) else { return nil }
        let absolute = target.hasPrefix("/")
        let resolvedWorktree = resolve(worktree, in: "/")
        let gitDir = resolve(target, in: worktree)
        let parent = ((gitDir as NSString).deletingLastPathComponent as NSString)
        let commonDir: String
        var commonIsAbsolute = false
        if let common = firstLine(of: (gitDir as NSString).appendingPathComponent("commondir"))?
            .trimmingCharacters(in: .whitespaces), !common.isEmpty, !common.utf8.contains(0) {
            commonIsAbsolute = common.hasPrefix("/")
            commonDir = resolve(common, in: gitDir)
        } else if parent.lastPathComponent == "worktrees" {
            commonDir = parent.deletingLastPathComponent
        } else {
            commonDir = gitDir
        }
        let usesAbsoluteHostPath = absolute || commonIsAbsolute

        let mainRepo = commonDir as NSString
        let displayMain = FolderPolicy.display(mainRepo.lastPathComponent == ".git"
                                               ? mainRepo.deletingLastPathComponent : commonDir, home: home)
        let roots = sharedRoots.map { resolve($0, in: "/") }
        func covers(_ root: String, _ path: String) -> Bool {
            path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
        }
        func isShared(_ path: String) -> Bool {
            roots.contains { covers($0, path) }
        }
        if !isShared(gitDir) || !isShared(commonDir) {
            return "提示：当前目录是 Git worktree，主仓库（\(displayMain)）不在当前环境的共享目录内，环境中 Git 操作可能受限；请将主仓库目录一并加入共享（若 .git 使用 Mac 绝对路径，还需开启「沿用 Mac 路径」或改用相对 worktree 路径）。"
        }
        guard !samePathActive else { return nil }
        // Independent mounts need not preserve the paths between their host directories.
        let inSingleSharedRoot = roots.contains { covers($0, resolvedWorktree) && covers($0, gitDir) && covers($0, commonDir) }
        if !inSingleSharedRoot {
            return "提示：当前目录是 Git worktree，与主仓库（\(displayMain)）位于不同共享目录；未开启「沿用 Mac 路径」时环境中 Git 可能无法定位主仓库（请为该环境开启「沿用 Mac 路径」，或改为共享二者的共同父目录并使用相对 worktree 路径）。"
        }
        if usesAbsoluteHostPath {
            return "提示：当前目录是 Git worktree，.git 指向 Mac 绝对路径（\(displayMain)）；未开启「沿用 Mac 路径」时环境中 Git 可能无法定位主仓库（可在 Mac 上运行 git worktree repair --relative-paths，或为该环境开启「沿用 Mac 路径」）。"
        }
        return nil
    }

    private static func resolve(_ path: String, in directory: String) -> String {
        let absolute = path.hasPrefix("/") ? path : (directory as NSString).appendingPathComponent(path)
        return FolderPolicy.realPath(absolute) ?? URL(fileURLWithPath: absolute).standardized.path
    }

    private static func findGitEntry(from cwd: String) -> (directory: String, path: String)? {
        var directory = (cwd as NSString).standardizingPath
        while directory.hasPrefix("/") {
            let candidate = (directory as NSString).appendingPathComponent(".git")
            var st = stat()
            if lstat(candidate, &st) == 0 { return (directory, candidate) }
            if errno != ENOENT || directory == "/" { break }
            directory = (directory as NSString).deletingLastPathComponent
        }
        return nil
    }

    private static func firstLine(of path: String) -> String? {
        let limit = 4096
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= limit else { return nil }
        // A FIFO could replace the entry between lstat and open.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= limit,
              let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        let line = data.prefix { $0 != 0x0A && $0 != 0x0D }
        return String(bytes: line, encoding: .utf8)
    }
}
