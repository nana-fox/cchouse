import Foundation

/// How an account's VM reaches the network (M2a). Upgrades are one-way toward `fixed_node`.
public enum NetworkMode: String, Codable, Sendable, CaseIterable {
    /// Zero-direct gateway + fixed proxy node (the only isolated mode).
    case fixedNode = "fixed_node"
    /// Gateway NIC present but never armed: no outside connectivity at all.
    case offline
    /// VZNAT through the Mac's own network. Isolates files/environment only, not the egress IP.
    case hostDirect = "host_direct"

    /// offline → fixed_node (hot) and host_direct → fixed_node (restart) only; never back.
    public static func canTransition(from: NetworkMode, to: NetworkMode) -> Bool {
        from == to || to == .fixedNode
    }

    /// Whether switching needs a VM restart (NIC type changes).
    public static func needsRestart(from: NetworkMode, to: NetworkMode) -> Bool {
        (from == .hostDirect) != (to == .hostDirect)
    }
}

/// `accounts/<id>/config.json` (storage-layout.md §2). Never holds secrets.
public struct AccountConfig: Codable, Equatable, Sendable {
    public struct Proxy: Codable, Equatable, Sendable {
        /// `single` or `two_hop`.
        public var mode: String
        public var proto: String
        public var endpointLabel: String
        public var keychainRef: String

        public init(mode: String, proto: String, endpointLabel: String, keychainRef: String) {
            self.mode = mode; self.proto = proto; self.endpointLabel = endpointLabel; self.keychainRef = keychainRef
        }

        public static func pendingBinding(for id: AccountID) -> Proxy {
            Proxy(mode: "pending", proto: "unconfigured", endpointLabel: "待绑定网络", keychainRef: AccountConfig.keychainRef(for: id))
        }

        public var isPendingBinding: Bool { mode == "pending" }

        enum CodingKeys: String, CodingKey {
            case mode, proto = "protocol", endpointLabel = "endpoint_label", keychainRef = "keychain_ref"
        }
    }

    public struct Probe: Codable, Equatable, Sendable {
        public var ip: String
        public var location: String
        public var isp: String
        public var latencyMs: Int
        public var checkedAt: Date
        public var timezone: String?

        public init(ip: String, location: String, isp: String, latencyMs: Int, checkedAt: Date,
                    timezone: String? = nil) {
            self.ip = ip; self.location = location; self.isp = isp; self.latencyMs = latencyMs; self.checkedAt = checkedAt
            self.timezone = GeoTimeZone.validated(timezone)
        }

        enum CodingKeys: String, CodingKey {
            case ip, location, isp, latencyMs = "latency_ms", checkedAt = "checked_at", timezone
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ip = try c.decode(String.self, forKey: .ip)
            location = try c.decode(String.self, forKey: .location)
            isp = try c.decode(String.self, forKey: .isp)
            latencyMs = try c.decode(Int.self, forKey: .latencyMs)
            checkedAt = try c.decode(Date.self, forKey: .checkedAt)
            timezone = GeoTimeZone.validated((try? c.decodeIfPresent(String.self, forKey: .timezone)) ?? nil)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(ip, forKey: .ip)
            try c.encode(location, forKey: .location)
            try c.encode(isp, forKey: .isp)
            try c.encode(latencyMs, forKey: .latencyMs)
            try c.encode(checkedAt, forKey: .checkedAt)
            try c.encodeIfPresent(GeoTimeZone.validated(timezone), forKey: .timezone)
        }
    }

    public struct SharedFolder: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        /// realpath(3) of the approved directory.
        public var hostPath: String
        public var guestMount: String
        public var readOnly: Bool
        /// Identity (st_dev / st_ino) of the directory the user approved. Re-checked at every boot and
        /// hot-mount; a mismatch (replaced dir, swapped symlink) refuses the mount until re-approved.
        /// Absent in configs written before M1b → treated as "needs re-authorization".
        public var hostDev: UInt64?
        public var hostIno: UInt64?
        /// Volume UUID of the approved directory. When present it is compared instead of `hostDev`, which
        /// macOS may renumber at every restart; when absent the device number must still match.
        public var hostVolume: UUID?
        /// The user explicitly accepted a sensitive-folder warning for this exact directory.
        public var sensitiveAck: Bool

        public init(id: String, hostPath: String, guestMount: String, readOnly: Bool = false,
                    identity: FolderIdentity? = nil, volume: UUID? = nil, sensitiveAck: Bool = false) {
            self.id = id; self.hostPath = hostPath; self.guestMount = guestMount; self.readOnly = readOnly
            self.hostDev = identity?.dev; self.hostIno = identity?.ino; self.sensitiveAck = sensitiveAck
            self.hostVolume = identity == nil ? nil : volume
        }

        /// Directory name under the share root (the VZMultipleDirectoryShare key / guest alias).
        public var shareName: String { (guestMount as NSString).lastPathComponent }

        /// The same folder under another share root (`/mnt/share` ↔ `/home/claude/share`); other paths unchanged.
        public func rooted(at root: String) -> SharedFolder {
            var f = self
            f.guestMount = FolderPolicy.reroot(guestMount, to: root)
            return f
        }

        public var identity: FolderIdentity? {
            guard let d = hostDev, let i = hostIno else { return nil }
            return FolderIdentity(dev: d, ino: i)
        }

        /// Whether `found`, observed now, is the approved directory. The caller checks the path.
        public func approves(_ found: FolderSnapshot) -> Bool {
            guard let approved = identity, approved.ino == found.identity.ino else { return false }
            guard let hostVolume else { return approved.dev == found.identity.dev }
            return hostVolume == found.volume
        }

        enum CodingKeys: String, CodingKey {
            case id, hostPath = "host_path", guestMount = "guest_mount", readOnly = "read_only"
            case hostDev = "host_dev", hostIno = "host_ino", hostVolume = "host_volume_uuid", sensitiveAck = "sensitive_ack"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            hostPath = try c.decode(String.self, forKey: .hostPath)
            // Re-rooted for the account's disk by AccountConfig (`shareRoot`), never unconditionally.
            guestMount = try c.decode(String.self, forKey: .guestMount)
            readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
            hostDev = try c.decodeIfPresent(UInt64.self, forKey: .hostDev)
            hostIno = try c.decodeIfPresent(UInt64.self, forKey: .hostIno)
            hostVolume = try c.decodeIfPresent(UUID.self, forKey: .hostVolume)
            sensitiveAck = try c.decodeIfPresent(Bool.self, forKey: .sensitiveAck) ?? false
        }

        /// Contract keys always; the M1b extension keys only when they carry information.
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(hostPath, forKey: .hostPath)
            try c.encode(guestMount, forKey: .guestMount)
            try c.encode(readOnly, forKey: .readOnly)
            try c.encodeIfPresent(hostDev, forKey: .hostDev)
            try c.encodeIfPresent(hostIno, forKey: .hostIno)
            try c.encodeIfPresent(hostVolume, forKey: .hostVolume)
            if sensitiveAck { try c.encode(true, forKey: .sensitiveAck) }
        }
    }

    public var id: AccountID
    public var displayName: String
    public var macAddress: String
    public var cpus: Int
    public var memoryMiB: Int
    public var network: NetworkMode
    /// Present only in `fixed_node` mode.
    public var proxy: Proxy?
    public var lastProbe: Probe?
    public var sharedFolders: [SharedFolder]
    public var clipboardSync: Bool
    public var samePath: Bool
    public var createdAt: Date
    public var machineIdB64: String
    /// What the account's *cloned disk* supports (copied from the base manifest at create / reset).
    /// Empty for accounts cloned from a pre-M2a base: legacy `/mnt/share/<name>` paths, no host_direct.
    /// `manifest.json` version of the base the disk was cloned from (create / reset / upgrade since v0.1.1);
    /// nil for older accounts (BaseUpgradePolicy then falls back to the base's build time).
    public var baseVersion: String?
    /// Hash of the immutable source image recorded when this disk was cloned.
    public var baseDiskSHA256: String?
    /// Signed runtime disk identity recorded when a new account disk is cloned.
    public var baseDiskID: String?
    /// Set only after an offline upgrade has verified the existing disk.
    public var effectiveBaseDiskID: String?
    /// Last verified browser-only update. Older apps can drop this hint when saving.
    public var browserVersion: String?
    public var desktopDiskID: String? { effectiveBaseDiskID ?? baseDiskID }

    /// Assigned by the account store. Old configs start at generation zero.
    public var generation: UInt64 = 0

    /// Where shared folders appear in this account's guest: `~/share` with `share_bind`, else `/mnt/share`.
    public var shareRoot: String {
        FolderPolicy.guestShareRoot
    }

    public init(id: AccountID, displayName: String, macAddress: String, cpus: Int, memoryMiB: Int,
                network: NetworkMode = .fixedNode, proxy: Proxy?, lastProbe: Probe? = nil, sharedFolders: [SharedFolder] = [],
                clipboardSync: Bool = true, samePath: Bool = false, createdAt: Date = Date(), machineIdB64: String,
                baseVersion: String? = nil, baseDiskSHA256: String? = nil, baseDiskID: String? = nil) {
        self.id = id; self.displayName = displayName; self.macAddress = macAddress; self.cpus = cpus
        self.memoryMiB = memoryMiB; self.network = network; self.proxy = proxy; self.lastProbe = lastProbe
        self.sharedFolders = sharedFolders; self.clipboardSync = true
        self.samePath = samePath
        self.createdAt = createdAt; self.machineIdB64 = machineIdB64
        self.baseVersion = baseVersion
        self.baseDiskSHA256 = baseDiskSHA256
        self.baseDiskID = baseDiskID
        self.sharedFolders = sharedFolders.map { $0.rooted(at: shareRoot) }
    }

    enum CodingKeys: String, CodingKey {
        case id, displayName = "display_name", macAddress = "mac_address", cpus, memoryMiB = "memory_mib"
        case network, proxy, lastProbe = "last_probe", sharedFolders = "shared_folders", clipboardSync = "clipboard_sync"
        case samePath = "same_path"
        case createdAt = "created_at", machineIdB64 = "machine_id_b64"
        case baseVersion = "base_version", baseDiskSHA256 = "base_disk_sha256", baseDiskID = "base_disk_id", generation
        case effectiveBaseDiskID = "effective_base_disk_id"
        case browserVersion = "browser_version"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(AccountID.self, forKey: .id)
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? id.rawValue
        macAddress = try c.decode(String.self, forKey: .macAddress)
        cpus = try c.decode(Int.self, forKey: .cpus)
        memoryMiB = try c.decode(Int.self, forKey: .memoryMiB)
        // Configs written before M2a have no `network` block: they are fixed-node accounts.
        network = try c.decodeIfPresent(NetworkBlock.self, forKey: .network)?.mode ?? .fixedNode
        proxy = try c.decodeIfPresent(Proxy.self, forKey: .proxy)
        if network == .fixedNode && proxy == nil {
            throw DecodingError.keyNotFound(CodingKeys.proxy, .init(codingPath: c.codingPath, debugDescription: "fixed_node requires proxy"))
        }
        lastProbe = try c.decodeIfPresent(Probe.self, forKey: .lastProbe)
        sharedFolders = try c.decodeIfPresent([SharedFolder].self, forKey: .sharedFolders) ?? []
        // Built-in always-on clipboard sync (#387): legacy `clipboard_sync: false` decodes cleanly and normalizes to true.
        _ = try c.decodeIfPresent(Bool.self, forKey: .clipboardSync)
        clipboardSync = true
        samePath = try c.decodeIfPresent(Bool.self, forKey: .samePath) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        // Generated on first boot when absent (the storage-layout.md §2 example omits it).
        machineIdB64 = try c.decodeIfPresent(String.self, forKey: .machineIdB64) ?? ""
        // Unknown capability names (a newer app wrote them) are ignored, never fatal.
        baseVersion = try? c.decodeIfPresent(String.self, forKey: .baseVersion)
        baseDiskSHA256 = try? c.decodeIfPresent(String.self, forKey: .baseDiskSHA256)
        baseDiskID = try? c.decodeIfPresent(String.self, forKey: .baseDiskID)
        effectiveBaseDiskID = try c.decodeIfPresent(String.self, forKey: .effectiveBaseDiskID)
        browserVersion = try c.decodeIfPresent(String.self, forKey: .browserVersion)
        if let effectiveBaseDiskID, !PluginRules.validDigest(effectiveBaseDiskID) {
            throw DecodingError.dataCorruptedError(forKey: .effectiveBaseDiskID, in: c, debugDescription: "Invalid disk ID")
        }
        generation = try c.decodeIfPresent(UInt64.self, forKey: .generation) ?? 0
        let root = shareRoot
        sharedFolders = sharedFolders.map { $0.rooted(at: root) }
    }

    private struct NetworkBlock: Codable { var mode: NetworkMode }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(macAddress, forKey: .macAddress)
        try c.encode(cpus, forKey: .cpus)
        try c.encode(memoryMiB, forKey: .memoryMiB)
        try c.encode(NetworkBlock(mode: network), forKey: .network)
        try c.encodeIfPresent(proxy, forKey: .proxy)
        try c.encodeIfPresent(lastProbe, forKey: .lastProbe)
        try c.encode(sharedFolders, forKey: .sharedFolders)
        try c.encode(true, forKey: .clipboardSync)
        try c.encode(samePath, forKey: .samePath)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(machineIdB64, forKey: .machineIdB64)
        try c.encodeIfPresent(baseVersion, forKey: .baseVersion)
        try c.encodeIfPresent(baseDiskSHA256, forKey: .baseDiskSHA256)
        try c.encodeIfPresent(baseDiskID, forKey: .baseDiskID)
        try c.encodeIfPresent(effectiveBaseDiskID, forKey: .effectiveBaseDiskID)
        try c.encodeIfPresent(browserVersion, forKey: .browserVersion)
        if generation != 0 { try c.encode(generation, forKey: .generation) }
    }

    public static func keychainRef(for id: AccountID) -> String { "cchouse.proxy.\(id.rawValue)" }

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public func encoded() throws -> Data { try AccountConfig.encoder.encode(self) }
    public static func decode(_ data: Data) throws -> AccountConfig { try decoder.decode(AccountConfig.self, from: data) }
}

/// Global `state.json`.
public struct GlobalState: Codable, Equatable, Sendable {
    public var selectedAccount: AccountID?
    public var clipboardSync: Bool
    public var windowFrame: String?
    /// Target of `cch claude` (M2a).
    public var defaultAccount: AccountID?
    /// 偏好设置「外观」 (#288).
    public var appearance: AppearanceMode
    /// 偏好设置「终端配色」, and the colors 自定义 last used (kept when another theme is picked).
    public var terminalTheme: TerminalThemeID
    public var terminalCustomColors: TerminalCustomColors?
    /// Sidebar items hidden in this data root, as `<account>.<item>`. nil until the first choice or import (#594).
    public var hiddenSidebarItems: [String]?

    public init(selectedAccount: AccountID? = nil, clipboardSync: Bool = true,
                windowFrame: String? = nil, defaultAccount: AccountID? = nil, appearance: AppearanceMode = .system,
                terminalTheme: TerminalThemeID = .followAppearance, terminalCustomColors: TerminalCustomColors? = nil) {
        self.selectedAccount = selectedAccount
        self.clipboardSync = true; self.windowFrame = windowFrame; self.defaultAccount = defaultAccount
        self.appearance = appearance; self.terminalTheme = terminalTheme; self.terminalCustomColors = terminalCustomColors
    }

    enum CodingKeys: String, CodingKey {
        case selectedAccount = "selected_account"
        case clipboardSync = "clipboard_sync", windowFrame = "window_frame", defaultAccount = "default_account"
        case appearance, terminalTheme = "terminal_theme", terminalCustomColors = "terminal_custom_colors"
        case hiddenSidebarItems = "hidden_sidebar_items"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        selectedAccount = try? c.decodeIfPresent(AccountID.self, forKey: .selectedAccount)
        // Built-in always-on clipboard sync (#387): legacy `clipboard_sync: false` decodes cleanly and normalizes to true.
        _ = try? c.decodeIfPresent(Bool.self, forKey: .clipboardSync)
        clipboardSync = true
        windowFrame = try? c.decodeIfPresent(String.self, forKey: .windowFrame)
        defaultAccount = try? c.decodeIfPresent(AccountID.self, forKey: .defaultAccount)
        // Older state.json has none of these; an unknown value (a newer build's theme) falls back too.
        appearance = (try? c.decodeIfPresent(AppearanceMode.self, forKey: .appearance)) ?? .system
        terminalTheme = (try? c.decodeIfPresent(TerminalThemeID.self, forKey: .terminalTheme)) ?? .followAppearance
        terminalCustomColors = try? c.decodeIfPresent(TerminalCustomColors.self, forKey: .terminalCustomColors)
        hiddenSidebarItems = try? c.decodeIfPresent([String].self, forKey: .hiddenSidebarItems)
    }
}
