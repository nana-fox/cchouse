import Foundation

/// Host storage layout (docs/contracts/storage-layout.md §1).
public struct CCHPaths: Sendable, Equatable {
    public let root: URL

    public init(root: URL) { self.root = root.standardizedFileURL }

    /// `CCHOUSE_HOME` overrides `~/Library/Application Support/cchouse/`. The dev bundle (and its `cch`)
    /// defaults to `cchouse-dev/` instead and never falls back to the release root.
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment,
                               devBuild: Bool = DevBuild.current) -> CCHPaths {
        if let home = environment["CCHOUSE_HOME"], !home.isEmpty {
            return CCHPaths(root: URL(fileURLWithPath: (home as NSString).expandingTildeInPath, isDirectory: true))
        }
        return CCHPaths(root: devBuild ? devRoot() : defaultRoot())
    }

    /// The release default root.
    public static func defaultRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/cchouse", isDirectory: true)
    }

    /// The dev bundle's default root (scripts/dev-run.sh uses the same one).
    public static func devRoot(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/cchouse-dev", isDirectory: true)
    }

    /// Why the dev bundle must not use its default root, checked before anything under it is opened: it is a
    /// symlink (live or dangling, wherever it points) or the release root itself. nil for the release build,
    /// an explicit CCHOUSE_HOME, a missing dev root or a real directory of its own.
    public static func devRootRefusal(environment: [String: String] = ProcessInfo.processInfo.environment,
                                      devBuild: Bool = DevBuild.current,
                                      home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        guard devBuild, (environment["CCHOUSE_HOME"] ?? "").isEmpty else { return nil }
        let dev = devRoot(home: home).path
        var st = stat()
        guard lstat(dev, &st) == 0 else { return nil }
        let message = "开发版数据目录「\(dev)」是符号链接或指向正式数据目录，已拒绝使用。请移走它，或用 CCHOUSE_HOME 指定独立目录。"
        if (st.st_mode & S_IFMT) == S_IFLNK { return message }
        var release = stat()
        if stat(defaultRoot(home: home).path, &release) == 0, release.st_dev == st.st_dev, release.st_ino == st.st_ino {
            return message
        }
        return nil
    }

    public var stateFile: URL { root.appendingPathComponent("state.json") }
    public var flaggedExitsFile: URL { root.appendingPathComponent("flagged-exits.json") }
    public var baseDir: URL { root.appendingPathComponent("base", isDirectory: true) }
    public var baseDisk: URL { baseDir.appendingPathComponent(BaseManifest.diskName) }
    public var baseEFI: URL { baseDir.appendingPathComponent(BaseManifest.efiName) }
    public var baseManifest: URL { baseDir.appendingPathComponent(BaseManifest.manifestName) }
    public var downloadsDir: URL { root.appendingPathComponent("downloads", isDirectory: true) }
    public var downloadsSHA256Dir: URL { downloadsDir.appendingPathComponent("sha256", isDirectory: true) }
    public var downloadsPartDir: URL { downloadsDir.appendingPathComponent("part", isDirectory: true) }
    public var guestBinDir: URL { root.appendingPathComponent("guest-bin", isDirectory: true) }
    public var appsDir: URL { root.appendingPathComponent("apps", isDirectory: true) }
    public var appSHA256Dir: URL { appsDir.appendingPathComponent("sha256", isDirectory: true) }
    public var appIconsDir: URL { appsDir.appendingPathComponent("icons", isDirectory: true) }
    public var appPartDir: URL { appsDir.appendingPathComponent("part", isDirectory: true) }
    public var appIndexFile: URL { appsDir.appendingPathComponent("index.json") }
    public var appIndexStateFile: URL { appsDir.appendingPathComponent("index-state.json") }
    public var appLibraryFile: URL { appsDir.appendingPathComponent("library.json") }
    public var pluginsDir: URL { root.appendingPathComponent("plugins", isDirectory: true) }
    public var pluginSHA256Dir: URL { pluginsDir.appendingPathComponent("sha256", isDirectory: true) }
    public var pluginIconsDir: URL { pluginsDir.appendingPathComponent("icons", isDirectory: true) }
    public var pluginPartDir: URL { pluginsDir.appendingPathComponent("part", isDirectory: true) }
    public var pluginIndexFile: URL { pluginsDir.appendingPathComponent("index.json") }
    public var pluginIndexStateFile: URL { pluginsDir.appendingPathComponent("index-state.json") }
    public var pluginLibraryFile: URL { pluginsDir.appendingPathComponent("library.json") }
    public var pluginLibraryLock: URL { pluginsDir.appendingPathComponent(".lock") }
    public var secretsDir: URL { root.appendingPathComponent("secrets", isDirectory: true) }
    public var pluginSecretsDir: URL { secretsDir.appendingPathComponent("plugins", isDirectory: true) }
    public var pluginHostActivationDir: URL { secretsDir.appendingPathComponent("host-activation", isDirectory: true) }
    public var pluginHostActivationFile: URL { pluginHostActivationDir.appendingPathComponent("state.json") }
    public var backupLinkSecretsDir: URL { secretsDir.appendingPathComponent("backup-links", isDirectory: true) }
    public var relayPresetsDir: URL { secretsDir.appendingPathComponent("relay-presets", isDirectory: true) }
    public var relayPresetsFile: URL { relayPresetsDir.appendingPathComponent("presets.json") }

    public func backupLinkSecret(_ account: AccountID) -> URL {
        backupLinkSecretsDir.appendingPathComponent("\(account.rawValue).json")
    }

    public func pluginArtifact(_ sha256: String) -> URL? {
        guard PluginRules.validDigest(sha256) else { return nil }
        return pluginSHA256Dir.appendingPathComponent(sha256, isDirectory: true)
    }

    public func pluginSecret(_ account: AccountID, pluginID: String) -> URL? {
        guard PluginRules.validID(pluginID) else { return nil }
        return pluginSecretsDir.appendingPathComponent(account.rawValue, isDirectory: true)
            .appendingPathComponent("\(pluginID).json")
    }
    public var claudeCacheDir: URL { root.appendingPathComponent("claude-bin", isDirectory: true) }
    public var claudeVersionsDir: URL { claudeCacheDir.appendingPathComponent("versions", isDirectory: true) }
    public var claudeCurrentFile: URL { claudeCacheDir.appendingPathComponent("current") }
    public var accountsDir: URL { root.appendingPathComponent("accounts", isDirectory: true) }
    public var runDir: URL { root.appendingPathComponent("run", isDirectory: true) }
    public var controlSocket: URL { runDir.appendingPathComponent("control.sock") }

    /// Keep staging outside base/ and on its volume for atomic publication.
    public func baseStagingDir(_ id: UUID) -> URL {
        runDir.appendingPathComponent("base-staging-\(id.uuidString)", isDirectory: true)
    }

    public func accountDir(_ id: AccountID) -> URL { accountsDir.appendingPathComponent(id.rawValue, isDirectory: true) }
    public func configFile(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("config.json") }
    public func accountPluginsFile(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("plugins.json") }
    public static let accountDesktopAppsName = "desktop-apps.json"
    public func accountDesktopAppsFile(_ id: AccountID) -> URL {
        accountDir(id).appendingPathComponent(Self.accountDesktopAppsName)
    }
    public func disk(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("disk.raw") }
    public func efi(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("efi.nvram") }
    /// Irreversible one-way lock (M2a): present once the account has ever been `fixed_node`.
    public func fixedNodeLock(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent(".fixed-node-locked") }
    public func logsDir(_ id: AccountID) -> URL { accountDir(id).appendingPathComponent("logs", isDirectory: true) }
    public func accountSocket(_ id: AccountID) -> URL { runDir.appendingPathComponent("\(id.rawValue).sock") }

    /// Convenience link `~/.cchouse/run` → `run/` (only for the release default root).
    public static var convenienceRunLink: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cchouse/run")
    }
}

/// `layout-version` marker + refusal to touch an old `cchouse-cli` tree (m1-retake-plan.md §1).
///
/// The default root `~/Library/Application Support/cchouse/` used to belong to the shell-based
/// cchouse-cli (`<id>/instance.env`, `front.env`, …). This app must never read, migrate or overwrite
/// that data, so before anything is created under the root (including an explicit `CCHOUSE_HOME`):
/// - missing or empty root → initialized with `layout-version` = `3`;
/// - old CLI traces (`*/instance.env`, `front.env`) or any non-empty root without the marker → refused,
///   and nothing under it is written.
public enum DataLayout {
    public static let markerName = "layout-version"
    public static let currentVersion = "3"

    /// Optional Layout 3 domains may open their own subdirectories only once the root has
    /// an accepted marker. A missing root remains available for normal layout initialization.
    public static func requirePrepared(_ root: URL) throws {
        if let refusal = check(root) { throw refusal }
        var metadata = stat()
        guard lstat(marker(in: root).path, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG else { throw Refusal.unmarked(root: root.path) }
    }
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
            case .legacyCLI(let root, _), .unmarked(let root):
                return "此目录含旧版或未知数据，请移走后重新打开。\n\(root)"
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
            if v == currentVersion { return nil }
            return .unsupportedVersion(root: path, version: v.isEmpty ? "空" : String(v.prefix(16)))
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

    /// Early preview layouts (`1` / `2`) that GUI startup may offer to archive aside.
    /// Future versions (`> 3`), empty/unknown markers, unmarked roots and legacy `cchouse-cli` roots are never archivable.
    public static func isArchivableLegacyVersion(_ version: String) -> Bool {
        version == "1" || version == "2"
    }

    /// Atomically renames a verified legacy layout (`1` or `2`) root to a non-colliding sibling backup directory
    /// without deleting any bytes, then prepares a fresh layout-3 root at `root`.
    /// Never modifies future versions, unmarked directories, symlinks, or legacy `cchouse-cli` trees.
    @discardableResult
    public static func archiveLegacyRoot(_ root: URL, version: String, now: Date = Date()) throws -> URL {
        let standardized = root.standardizedFileURL
        guard isArchivableLegacyVersion(version) else {
            throw check(standardized) ?? Refusal.unsupportedVersion(root: standardized.path, version: version)
        }
        var st = stat()
        guard lstat(standardized.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw check(standardized) ?? Refusal.notDirectory(root: standardized.path)
        }
        guard case .unsupportedVersion(_, let actual)? = check(standardized),
              actual == version, isArchivableLegacyVersion(actual) else {
            throw check(standardized) ?? Refusal.unsupportedVersion(root: standardized.path, version: version)
        }
        guard standardized.path != "/" else {
            throw Refusal.io(root: standardized.path, reason: "无法归档根目录")
        }

        let parent = standardized.deletingLastPathComponent()
        let baseName = standardized.lastPathComponent
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let prefix = "\(baseName)-backup-v\(version)-\(formatter.string(from: now))"

        var archived: URL?
        var lastErrno: Int32 = 0
        for attempt in 0..<1000 {
            let name = attempt == 0 ? prefix : "\(prefix)-\(attempt)"
            let candidate = parent.appendingPathComponent(name, isDirectory: true)
            if renamex_np(standardized.path, candidate.path, UInt32(RENAME_EXCL)) == 0 {
                archived = candidate
                break
            }
            let err = errno
            if err == EEXIST { continue }
            if err == ENOTSUP {
                var destStat = stat()
                if lstat(candidate.path, &destStat) == 0 { continue }
                do {
                    try FileManager.default.moveItem(at: standardized, to: candidate)
                    archived = candidate
                    break
                } catch let nsError as NSError where nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteFileExistsError {
                    continue
                } catch {
                    throw Refusal.io(root: standardized.path, reason: error.localizedDescription)
                }
            }
            lastErrno = err
            break
        }
        guard let archived else {
            let reason = lastErrno != 0 ? String(cString: strerror(lastErrno)) : "同级备份目录名均已存在"
            throw Refusal.io(root: standardized.path, reason: reason)
        }
        try prepare(standardized)
        return archived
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

/// `app/scripts/build-app.sh --dev` builds `cchouse-dev.app` with this bundle identifier. The App knows it from
/// its own bundle; a `cch` from `X.app/Contents/Resources/bin` reads X.app's Info.plist (the name does not count).
public enum DevBuild {
    public static let bundleID = "com.cchouse.app.dev"

    public static let current: Bool = detect(bundleID: Bundle.main.bundleIdentifier,
                                             executablePath: Bundle.main.executableURL?.resolvingSymlinksInPath().path)

    public static func detect(bundleID: String?, executablePath: String?) -> Bool {
        if bundleID == Self.bundleID { return true }
        guard let app = executablePath.flatMap(hostApp(ofExecutable:)),
              let data = FileManager.default.contents(atPath: app + "/Contents/Info.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return false
        }
        return plist["CFBundleIdentifier"] as? String == Self.bundleID
    }

    /// `/…/X.app` for `/…/X.app/Contents/Resources/bin/cch`; nil anywhere else.
    public static func hostApp(ofExecutable path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 5, parts.suffix(4) == ["Contents", "Resources", "bin", "cch"] else { return nil }
        parts.removeLast(4)
        guard let app = parts.last, app.count > 4, app.hasSuffix(".app") else { return nil }
        return "/" + parts.joined(separator: "/")
    }
}
