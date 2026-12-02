import Foundation

/// Host storage layout (docs/contracts/storage-layout.md §1).
public struct CCHPaths: Sendable, Equatable {
    public let root: URL

    public init(root: URL) { self.root = root.standardizedFileURL }

    /// `CCHOUSE_HOME` overrides `~/Library/Application Support/cchouse/`.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment) -> CCHPaths {
        if let home = environment["CCHOUSE_HOME"], !home.isEmpty {
            return CCHPaths(root: URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true))
        }
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/cchouse", isDirectory: true)
        return CCHPaths(root: support)
    }

    public var stateFile: URL { root.appendingPathComponent("state.json") }
    public var baseDir: URL { root.appendingPathComponent("base", isDirectory: true) }
    public var baseDisk: URL { baseDir.appendingPathComponent("debian13-arm64.raw") }
    public var baseEFI: URL { baseDir.appendingPathComponent("debian13-arm64.efi") }
    public var baseManifest: URL { baseDir.appendingPathComponent("manifest.json") }
    public var claudeCacheDir: URL { root.appendingPathComponent("claude-bin", isDirectory: true) }
    public var claudeVersionsDir: URL { claudeCacheDir.appendingPathComponent("versions", isDirectory: true) }
    public var claudeCurrentFile: URL { claudeCacheDir.appendingPathComponent("current") }
    public var accountsDir: URL { root.appendingPathComponent("accounts", isDirectory: true) }
    public var runDir: URL { root.appendingPathComponent("run", isDirectory: true) }
    public var controlSocket: URL { runDir.appendingPathComponent("control.sock") }

    public func accountDir(_ id: AccountID) -> URL { accountsDir.appendingPathComponent(id.rawValue, isDirectory: true) }
    public func configFile(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("config.json") }
    public func disk(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("disk.raw") }
    public func efi(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("efi.nvram") }
    /// Irreversible one-way lock (M2a): present once the account has ever been `fixed_node`.
    public func fixedNodeLock(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent(".fixed-node-locked") }
    public func logsDir(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("logs", isDirectory: true) }
    public func accountSocket(_ id: AccountID) -> URL { runDir.appendingPathComponent("\(id.rawValue).sock") }

    /// Convenience link `~/.cchouse/run` → `run/` (only for the default root).
    public static var convenienceRunLink: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cchouse/run")
    }
}

/// `layout-version` marker + refusal to touch an old `cchouse-cli` tree (m1-retake-plan.md §1).
///
/// The default root `~/Library/Application Support/cchouse/` used to belong to the shell-based
/// cchouse-cli (`<id>/instance.env`, `front.env`, …). This app must never read, migrate or overwrite
/// that data, so before anything is created under the root (including an explicit `CCHOUSE_HOME`):
/// - missing or empty root → initialized with `layout-version` = `1`;
/// - root with our marker → used as is;
/// - old CLI traces (`*/instance.env`, `front.env`) or any non-empty root without the marker → refused,
///   and nothing under it is written.
public enum DataLayout {
    public static let markerName = "layout-version"
    public static let currentVersion = "1"
    /// Finder litter that doesn't make a directory "used".
    static let ignorable: Set<String> = [".DS_Store", ".localized"]

    public enum Refusal: Error, Equatable, CustomStringConvertible {
        /// Old cchouse-cli data (the matched relative path).
        case legacyCLI(root: String, evidence: String)
        /// Non-empty, no marker: unknown data, never adopted.
        case unmarked(root: String)
        case unsupportedVersion(root: String, version: String)
        case notDirectory(root: String)
        case io(root: String, reason: String)

        public var description: String {
            switch self {
            case .legacyCLI(let root, let evidence):
                return "数据目录「\(root)」里是旧版 cchouse-cli 的数据（发现 \(evidence)）。为避免读写或覆盖旧数据，cchouse 已停止启动。"
                    + "请先把这个目录备份或移走（例如改名为 cchouse-cli-backup），再重新打开 cchouse；或用环境变量 CCHOUSE_HOME 指定一个新的空目录。"
            case .unmarked(let root):
                return "数据目录「\(root)」不是空目录，也没有 cchouse 的 \(DataLayout.markerName) 标记，无法确认是本应用的数据。"
                    + "为避免覆盖未知数据，cchouse 已停止启动。请先备份或移走该目录，或用环境变量 CCHOUSE_HOME 指定一个新的空目录。"
            case .unsupportedVersion(let root, let v):
                return "数据目录「\(root)」的布局版本是「\(v)」，当前 cchouse 只认识版本 \(DataLayout.currentVersion)。请使用匹配版本的 cchouse，或先备份移走该目录。"
            case .notDirectory(let root):
                return "数据目录「\(root)」不是文件夹，cchouse 无法启动。"
            case .io(let root, let reason):
                return "无法检查数据目录「\(root)」：\(reason)"
            }
        }
    }

    public static func marker(in root: URL) -> URL { root.appendingPathComponent(markerName) }

    /// Read-only verdict for `root`: nil = usable as is (marker present, no legacy traces) or empty/missing.
    /// Never writes anything.
    public static func check(_ root: URL) -> Refusal? {
        let fm = FileManager.default
        let path = root.path
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        guard isDir.boolValue else { return .notDirectory(root: path) }
        let names: [String]
        do { names = try fm.contentsOfDirectory(atPath: path) } catch { return .io(root: path, reason: "\(error.localizedDescription)") }
        if let evidence = legacyEvidence(root: root, names: names) { return .legacyCLI(root: path, evidence: evidence) }
        if names.contains(markerName) {
            let v = (try? String(contentsOf: marker(in: root), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return v == currentVersion ? nil : .unsupportedVersion(root: path, version: v.isEmpty ? "空" : String(v.prefix(16)))
        }
        return names.allSatisfy(ignorable.contains) ? nil : .unmarked(root: path)
    }

    /// Checks `root`, then creates it (0700) and writes the marker if it was missing or empty.
    public static func prepare(_ root: URL) throws {
        if let refusal = check(root) { throw refusal }
        let marker = marker(in: root)
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileOps.writeAtomically(Data((currentVersion + "\n").utf8), to: marker, mode: 0o600)
        } catch {
            throw Refusal.io(root: root.path, reason: "\(error.localizedDescription)")
        }
    }

    /// `front.env` at the root, or `<dir>/instance.env` one level down (the cchouse-cli layout).
    static func legacyEvidence(root: URL, names: [String]) -> String? {
        let fm = FileManager.default
        if names.contains("front.env") { return "front.env" }
        for name in names.sorted() {
            var isDir: ObjCBool = false
            let child = root.appendingPathComponent(name)
            guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
            if fm.fileExists(atPath: child.appendingPathComponent("instance.env").path) { return "\(name)/instance.env" }
        }
        return nil
    }
}
