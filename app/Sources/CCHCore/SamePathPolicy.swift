import Darwin
import Foundation

/// The host-side form of guestd's same-path target policy. The guest verifies the actual mounts.
public enum SamePathPolicy {
    public enum Issue: Error, Equatable, CustomStringConvertible {
        case unsupportedPath(String)
        case overlappingFolders(parent: String, child: String)

        public var description: String {
            switch self {
            case .unsupportedPath(let path):
                return "无法启用「沿用 Mac 路径」：「\(path)」不支持同路径挂载（仅支持个人目录下的子文件夹或 /Volumes 外置卷目录）。"
            case .overlappingFolders(let parent, let child):
                return "无法启用「沿用 Mac 路径」：「\(child)」与已共享的「\(parent)」重叠。请只保留父目录，或拆分为互不重叠的兄弟目录。"
            }
        }
    }

    public static func validate(folders: [AccountConfig.SharedFolder], home: String = NSHomeDirectory()) -> Issue? {
        validate(paths: folders.map(\.hostPath), home: home)
    }

    public static func validateCandidate(_ hostPath: String, existing: [AccountConfig.SharedFolder],
                                         home: String = NSHomeDirectory()) -> Issue? {
        validate(paths: existing.map(\.hostPath) + [hostPath], home: home)
    }

    static func validate(paths: [String], home: String = NSHomeDirectory()) -> Issue? {
        let display = { (path: String) in FolderPolicy.display(path, home: home) }
        var seen = Set<Data>()
        for path in paths {
            guard validPath(path) else { return .unsupportedPath(display(path)) }
            guard seen.insert(Data(path.utf8)).inserted else {
                return .overlappingFolders(parent: display(path), child: display(path))
            }
        }
        // Compare UTF-8 bytes as guestd does, and only at directory separators.
        for child in paths {
            let bytes = Data(child.utf8)
            for separator in bytes.indices.dropFirst() where bytes[separator] == 0x2F {
                let prefix = bytes.prefix(separator)
                if seen.contains(prefix) {
                    return .overlappingFolders(parent: display(String(decoding: prefix, as: UTF8.self)), child: display(child))
                }
            }
        }
        return nil
    }

    private static func validPath(_ path: String) -> Bool {
        guard path.utf8.count < Int(PATH_MAX) else { return false }
        let parts = path.utf8.split(separator: 0x2F, omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[0].isEmpty else { return false }
        let anchor = String(decoding: parts[1], as: UTF8.self)
        guard anchor == "Volumes" || (anchor == "Users" && parts.count >= 4) else { return false }
        return parts.dropFirst(2).allSatisfy { AttachCwd.validComponent(String(decoding: $0, as: UTF8.self)) }
    }
}
