import Foundation

/// Guest IBus / input-box focus state pushed by `cch-guestd` over vsock 1024 (`ime_state`).
public struct GuestIMEState: Equatable, Sendable {
    public var available: Bool
    public var active: Bool
    public var password: Bool
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    /// Guest focus generation: every `ime_*` request carries the generation it was composed for, and guestd
    /// rejects one whose focus has moved on ("IME focus changed"). 0 = no focus to type into.
    public var generation: UInt64

    public init(available: Bool, active: Bool, password: Bool, x: Int = 0, y: Int = 0, width: Int = 0, height: Int = 0,
                generation: UInt64 = 0) {
        self.available = available
        self.active = active
        self.password = password
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.generation = generation
    }

    public static let inactive = GuestIMEState(available: false, active: false, password: false, x: 0, y: 0, width: 0, height: 0,
                                               generation: 0)
}

/// Structured error for host-guest control channel requests (`GuestChannel`).
public struct GuestChannelError: Error, CustomStringConvertible, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case interactionsPaused
        case notReady
        case timedOut
        case disconnected
        case writeFailed
        case validationFailed
        case encodeFailed
        case payloadTooLarge
        case remote
    }

    public let kind: Kind
    public let message: String
    public let code: String?

    public init(kind: Kind = .remote, message: String, code: String? = nil) {
        self.kind = kind
        self.message = message
        self.code = code
    }

    public var description: String { message }

    /// Host-side transport/lifecycle failures that are transient for hi-res trackpad scrolling
    /// (not a rejection from guestd, so never a reason to fall back to wheel-line emulation).
    public var isTransientScrollError: Bool {
        switch kind {
        case .interactionsPaused, .notReady, .timedOut, .disconnected, .writeFailed:
            return true
        case .validationFailed, .encodeFailed, .payloadTooLarge, .remote:
            return false
        }
    }

    /// Whether a failed `ime_commit` should be silently ignored without showing a toast.
    public var isSilentIMECommitError: Bool {
        switch kind {
        case .interactionsPaused, .notReady:
            return true
        case .remote:
            return message == "IME focus changed"
        case .timedOut, .disconnected, .writeFailed, .validationFailed, .encodeFailed, .payloadTooLarge:
            return false
        }
    }
}

/// vsock 1024 NDJSON control channel (guest-vsock.md §2).
public enum GuestProtocol {
    public struct ExpectedShare: Codable, Equatable, Sendable {
        public let shareName: String
        public let hostInode: UInt64?
        public let requireNewInode: Bool
        public let expectedBirthSeconds: Int64?
        public let expectedBirthNanoseconds: UInt32?

        public init(shareName: String, hostInode: UInt64? = nil, requireNewInode: Bool,
                    expectedBirthSeconds: Int64? = nil, expectedBirthNanoseconds: UInt32? = nil) {
            self.shareName = shareName
            self.hostInode = hostInode
            self.requireNewInode = requireNewInode
            self.expectedBirthSeconds = expectedBirthSeconds
            self.expectedBirthNanoseconds = expectedBirthNanoseconds
        }

        enum CodingKeys: String, CodingKey {
            case shareName = "share_name", hostInode = "host_ino", requireNewInode = "require_new_inode"
            case expectedBirthSeconds = "expected_btime_sec", expectedBirthNanoseconds = "expected_btime_nsec"
        }
    }

    public struct BindSpec: Codable, Equatable, Sendable {
        public let shareName: String
        public let hostPath: String
        public let readOnly: Bool

        public init(shareName: String, hostPath: String, readOnly: Bool) {
            self.shareName = shareName
            self.hostPath = hostPath
            self.readOnly = readOnly
        }

        enum CodingKeys: String, CodingKey {
            case shareName = "share_name", hostPath = "host_path", readOnly = "read_only"
        }
    }

    public struct BindResult: Codable, Equatable, Sendable {
        public let shareName: String
        public let hostPath: String
        public let ok: Bool
        public let error: String?

        enum CodingKeys: String, CodingKey {
            case shareName = "share_name", hostPath = "host_path", ok, error
        }

        public init?(wire: SendableJSON) {
            guard case .object(let fields) = wire,
                  let name = fields["share_name"]?.string, let path = fields["host_path"]?.string,
                  let ok = fields["ok"]?.bool else { return nil }
            self.shareName = name
            self.hostPath = path
            self.ok = ok
            self.error = fields["error"]?.string
        }
    }

    public static let clipboardImageMax = 3 * 1024 * 1024
    public static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    private static let clipboardImageChunkMax = 1024 * 1024

    public static let maxLine = 2 * 1024 * 1024
    public static let clipboardMax = 1024 * 1024
    public static let pasteMax = 64 * 1024
    /// Longest request id the host will ever use (ids are decimal counters), for worst-case sizing.
    public static let maxRequestID = String(UInt64.max)

    /// A `clipboard_set` carrying `text`, JSON-encoded with the longest possible id plus the newline,
    /// is at most `clipboardMax` bytes. Cheap pre-checks avoid encoding obviously small/large text.
    public static func clipboardLineFits(_ text: String) -> Bool {
        let raw = text.utf8.count
        guard raw <= clipboardMax else { return false }
        if raw * 6 + 128 <= clipboardMax { return true } // even all-\uXXXX escapes fit
        guard let line = try? Request.clipboardSet(text).line(id: maxRequestID) else { return false }
        return line.count <= clipboardMax
    }

    public enum Request: Equatable, Sendable {
        case ping
        case pluginSync(GuestPluginProtocol.Sync)
        case pluginConsole(String)
        case pluginTrial(GuestPluginProtocol.Trial)
        case desktop(DesktopGuest.Request)
        case clipboardSet(String)
        case pasteText(String)
        case openURL(String)
        case dropCaches
        case shareFenceBegin(guestdBootID: String, txID: String, generation: UInt64)
        case shareFenceCommit(guestdBootID: String, txID: String, generation: UInt64, expectedShares: [ExpectedShare])
        case syncBinds(guestdBootID: String, txID: String, generation: UInt64, binds: [BindSpec])
        case clipboardImageBegin(transferID: String, totalBytes: Int, sha256: String, ttlMs: Int = 30_000)
        case clipboardImageChunk(transferID: String, dataBase64: String)
        case clipboardImageCommit(transferID: String)
        case clipboardImageClear
        case claudeStatus
        /// Smooth scroll via guestd uinput (M2a). Units are `REL_WHEEL_HI_RES`/`REL_HWHEEL_HI_RES`:
        /// 120 = one wheel detent; `dy > 0` scrolls up (content moves down), `dx > 0` scrolls right.
        case scroll(dx: Int, dy: Int)
        /// Sets the guest wall clock to the host's (after connect and host wake). An older guestd
        /// ignores unknown ops, so this is always safe to send.
        case syncTime(unixSecs: Int)
        /// #453: updates guest `/etc/localtime` and `/etc/timezone` to a validated IANA timezone
        /// (exit timezone for `fixed_node`, host timezone for `host_direct`/`offline`).
        case syncGeo(timezone: String)
        /// v0.1.1: the Mac display's backing scale (1 = standard, 2 = Retina) for Xft.dpi / Chromium.
        /// Sent after connect and whenever the window moves to a screen with another scale; an older
        /// guestd ignores unknown ops.
        case displayScale(Int)
        /// #288: the App's effective light / dark appearance for GTK and Chromium (UI and `prefers-color-scheme`).
        /// Sent after connect and whenever the appearance changes; an older guestd answers an unknown op with
        /// `ok: false`, which the host ignores.
        case colorScheme(GuestColorScheme)
        case imePreedit(text: String, cursorBegin: Int, cursorEnd: Int, generation: UInt64)
        case imeCommit(String, generation: UInt64)
        case imeReset(generation: UInt64)
        /// Quiesces Chromium (`cch-chromium` wrapper SIGSTOP + Chromium terminate) and returns a TTL lease.
        case chromiumPause(ttlSecs: Int, forExport: Bool = false)
        case chromiumPreparePoweroff
        /// Releases a pause lease (`lease_token`) and resumes the `cch-chromium` wrapper via SIGCONT.
        case chromiumResume(leaseToken: String)

        /// Per-request clamp: a burst larger than this is split by the sender.
        public static let scrollMax = 120 * 64

        public var op: String {
            switch self {
            case .ping: return "ping"
            case .pluginSync: return "plugin_sync"
            case .pluginConsole: return "plugin_manage"
            case .pluginTrial: return "plugin_trial"
            case .desktop(let request): return request.op
            case .clipboardSet: return "clipboard_set"
            case .pasteText: return "paste_text"
            case .openURL: return "open_url"
            case .dropCaches: return "drop_caches"
            case .shareFenceBegin: return "share_fence_begin"
            case .shareFenceCommit: return "share_fence_commit"
            case .syncBinds: return "sync_binds"
            case .clipboardImageBegin: return "clipboard_image_begin"
            case .clipboardImageChunk: return "clipboard_image_chunk"
            case .clipboardImageCommit: return "clipboard_image_commit"
            case .clipboardImageClear: return "clipboard_image_clear"
            case .claudeStatus: return "claude_status"
            case .scroll: return "scroll"
            case .syncTime: return "sync_time"
            case .syncGeo: return "sync_geo"
            case .displayScale: return "display_scale"
            case .colorScheme: return "color_scheme"
            case .imePreedit: return "ime_preedit"
            case .imeCommit: return "ime_commit"
            case .imeReset: return "ime_reset"
            case .chromiumPause: return "chromium_pause"
            case .chromiumPreparePoweroff: return "chromium_prepare_poweroff"
            case .chromiumResume: return "chromium_resume"
            }
        }

        /// Size and scheme limits enforced host-side before sending.
        public func validate() -> String? {
            switch self {
            case .pluginSync(let sync): return sync.valid ? nil : "invalid plugin_sync"
            case .pluginTrial(let trial): return trial.valid ? nil : "invalid plugin_trial"
            case .desktop(let request): return (try? request.line(id: maxRequestID)) == nil ? "invalid desktop request" : nil
            case .clipboardSet(let t) where !GuestProtocol.clipboardLineFits(t): return "剪贴板编码后超过 1 MiB"
            case .pasteText(let t) where t.utf8.count > GuestProtocol.pasteMax: return "输入超过 64 KiB"
            case .openURL(let u) where !URLPolicy.isWebURL(u): return "只允许 http/https 链接"
            case .scroll(let dx, let dy) where abs(dx) > Request.scrollMax || abs(dy) > Request.scrollMax || (dx == 0 && dy == 0):
                return "滚动量无效"
            case .syncTime(let t) where t <= 0: return "时间无效"
            case .syncGeo(let tz) where !GeoTimeZone.isValidIANA(tz): return "时区格式无效"
            case .displayScale(let s) where s != 1 && s != 2: return "缩放比例只能是 1 或 2"
            case .imePreedit(let t, let b, let e, let g):
                if g == 0 { return "输入焦点无效" }
                if t.utf8.count > GuestProtocol.pasteMax { return "输入超过 64 KiB" }
                if t.contains("\0") { return "输入含有空字符" }
                if b < 0 || e < b || e > t.unicodeScalars.count { return "光标位置无效" }
                return nil
            case .imeCommit(let t, let g):
                if g == 0 { return "输入焦点无效" }
                if t.isEmpty { return "输入不能为空" }
                if t.utf8.count > GuestProtocol.pasteMax { return "输入超过 64 KiB" }
                if t.contains("\0") { return "输入含有空字符" }
                return nil
            case .imeReset(let g) where g == 0: return "输入焦点无效"
            case .chromiumPause(let ttl, _) where ttl < 10 || ttl > 900: return "浏览器暂停租约时间必须在 10 到 900 秒之间"
            case .chromiumResume(let token) where token.isEmpty || token.utf8.count > 128: return "浏览器恢复令牌无效"
            case .clipboardImageBegin(let id, let bytes, let digest, let ttl):
                guard Self.validImageID(id), (1...clipboardImageMax).contains(bytes), (1_000...60_000).contains(ttl),
                      digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    return "剪贴板图片参数无效"
                }
                return nil
            case .clipboardImageChunk(let id, let encoded):
                guard Self.validImageID(id), encoded.utf8.count <= ((clipboardImageChunkMax + 2) / 3) * 4,
                      let raw = Data(base64Encoded: encoded), (1...clipboardImageChunkMax).contains(raw.count),
                      raw.base64EncodedString() == encoded,
                      let wire = try? line(id: maxRequestID), wire.count <= maxLine else { return "剪贴板图片分片无效" }
                return nil
            case .clipboardImageCommit(let id) where !Self.validImageID(id): return "剪贴板图片传输标识无效"
            case .shareFenceBegin(let boot, let tx, _), .shareFenceCommit(let boot, let tx, _, _),
                 .syncBinds(let boot, let tx, _, _):
                guard !boot.isEmpty, (1...128).contains(tx.utf8.count),
                      !tx.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                    return "共享栅栏事务无效"
                }
                if case .shareFenceCommit(_, _, _, let shares) = self {
                    let names = Set(shares.map(\.shareName))
                    guard names.count == shares.count, names.count <= 256, names.allSatisfy(AttachCwd.validComponent),
                          shares.allSatisfy({
                              ($0.expectedBirthSeconds == nil) == ($0.expectedBirthNanoseconds == nil) &&
                                  ($0.expectedBirthNanoseconds ?? 0) < 1_000_000_000
                          }) else { return "共享栅栏目录清单无效" }
                }
                if case .syncBinds(_, _, _, let binds) = self {
                    let names = Set(binds.map(\.shareName))
                    guard names.count == binds.count, names.count <= 256, names.allSatisfy(AttachCwd.validComponent),
                          SamePathPolicy.validate(paths: binds.map(\.hostPath)) == nil else { return "同路径挂载清单无效" }
                }
                return nil
            default: return nil
            }
        }

        private static func validImageID(_ id: String) -> Bool {
            (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }

        public func line(id: String) throws -> Data {
            if case .desktop(let request) = self { return try request.line(id: id) }
            var obj: [String: Any] = ["id": id, "op": op]
            switch self {
            case .desktop: throw DesktopGuest.Code.invalidRequest
            case .pluginConsole(let instance):
                obj["plugin_id"] = "magpie"
                obj["instance_id"] = instance
                obj["action"] = "console"
                obj["body"] = [String: String]()
            case .pluginTrial(let trial):
                guard trial.valid else { throw PluginJSON.Invalid.document }
                obj["guestd_boot_id"] = trial.bootID
                obj["item"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(trial.item))
            case .pluginSync(let sync):
                guard sync.valid else { throw PluginJSON.Invalid.document }
                obj["guestd_boot_id"] = sync.bootID
                obj["sync_generation"] = sync.generation
                obj["plugins"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sync.items))
                if !sync.stopIDs.isEmpty { obj["stop_ids"] = sync.stopIDs }
            case .clipboardSet(let t), .pasteText(let t): obj["text"] = t
            case .openURL(let u): obj["url"] = u
            case .scroll(let dx, let dy): obj["dx"] = dx; obj["dy"] = dy
            case .syncTime(let t): obj["unix_secs"] = t
            case .syncGeo(let tz): obj["timezone"] = tz
            case .displayScale(let s): obj["scale"] = s
            case .colorScheme(let scheme): obj["scheme"] = scheme.rawValue
            case .imePreedit(let t, let b, let e, let g):
                obj["text"] = t
                obj["cursor_begin"] = b
                obj["cursor_end"] = e
                obj["generation"] = g
            case .imeCommit(let t, let g):
                obj["text"] = t
                obj["generation"] = g
            case .imeReset(let g): obj["generation"] = g
            case .chromiumPause(let ttl, let forExport):
                obj["ttl_secs"] = ttl
                if forExport { obj["for_export"] = true }
            case .chromiumResume(let token): obj["lease_token"] = token
            case .clipboardImageBegin(let transferID, let bytes, let sha256, let ttl):
                obj["transfer_id"] = transferID
                obj["total_bytes"] = bytes
                obj["sha256"] = sha256
                obj["ttl_ms"] = ttl
            case .clipboardImageChunk(let transferID, let base64):
                obj["transfer_id"] = transferID
                obj["data_base64"] = base64
            case .clipboardImageCommit(let transferID):
                obj["transfer_id"] = transferID
            case .shareFenceBegin(let boot, let tx, let generation), .shareFenceCommit(let boot, let tx, let generation, _),
                 .syncBinds(let boot, let tx, let generation, _):
                obj["guestd_boot_id"] = boot
                obj["tx_id"] = tx
                obj["generation"] = generation
                if case .shareFenceCommit(_, _, _, let shares) = self {
                    obj["expected_shares"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(shares))
                }
                if case .syncBinds(_, _, _, let binds) = self {
                    obj["binds"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(binds))
                }
            default: break
            }
            var data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
            data.append(0x0A)
            return data
        }
    }

    public enum Event: Equatable, Sendable {
        case guiReady(width: Int, height: Int)
        case clipboardChanged(String)
        /// The guest browser opened a page on its own (BROWSER, xdg-open). Carries no URL and proves no login.
        case browserOpened
        case imeState(GuestIMEState)
        case pluginState(bootID: String, generation: UInt64, status: GuestPluginProtocol.Status)
        case pluginForward(bootID: String, ready: Bool)
        case unknown(String)
    }

    public enum Message: Sendable {
        case response(id: String, ok: Bool, body: [String: SendableJSON])
        case event(Event)
        case desktopEvent(DesktopGuest.Event)
    }

    public static func decode(line: Data) -> Message? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        if let name = obj["event"] as? String, name.hasPrefix("desktop_") {
            guard desktopLineIsStrict(line), let eventName = DesktopGuest.EventName(rawValue: name),
                  let event = try? DesktopGuest.Event.decode(eventName, values: obj.mapValues(SendableJSON.init))
            else { return nil }
            return .desktopEvent(event)
        }
        // plugin_state has an id for the plugin, unlike the request ID on a response.
        if let event = obj["event"] as? String, event == "plugin_state" || event == "plugin_forward" {
            guard obj["ok"] == nil, (try? PluginJSON.rejectDuplicateKeys(line)) != nil else { return nil }
            return GuestPluginProtocol.decodeEvent(event, fields: obj.mapValues(SendableJSON.init)).map(Message.event)
        }
        if obj["plugin_sweep_state"] != nil || obj["sync_generation"] != nil {
            guard (try? PluginJSON.rejectDuplicateKeys(line)) != nil else { return nil }
        }
        if let id = obj["id"] as? String {
            let body = obj.mapValues(SendableJSON.init)
            return .response(id: id, ok: body["ok"]?.bool == true, body: body)
        }
        guard let name = obj["event"] as? String else { return nil }
        switch name {
        case "gui_ready":
            return .event(.guiReady(width: obj["width"] as? Int ?? 0, height: obj["height"] as? Int ?? 0))
        case "clipboard_changed":
            guard let t = obj["text"] as? String, t.utf8.count <= clipboardMax else { return nil }
            return .event(.clipboardChanged(t))
        case "browser_opened", "oauth_url":
            // Older guestd names every generic open `oauth_url` and attaches the URL: the guest already
            // opened it, so the host neither keeps nor reopens it, and nothing here implies authorization.
            return .event(.browserOpened)
        case "ime_state":
            func boolVal(_ key: String) -> Bool {
                guard let n = obj[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
                return n.boolValue
            }
            func intVal(_ key: String) -> Int {
                guard let n = obj[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return 0 }
                return n.intValue
            }
            func generationVal() -> UInt64 {
                guard let n = obj["generation"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue >= 0, n.doubleValue < 0x1p64, n.doubleValue == n.doubleValue.rounded() else { return 0 }
                return n.uint64Value
            }
            return .event(.imeState(GuestIMEState(
                available: boolVal("available"),
                active: boolVal("active"),
                password: boolVal("password"),
                x: intVal("x"),
                y: intVal("y"),
                width: intVal("width"),
                height: intVal("height"),
                generation: generationVal()
            )))
        default:
            return .event(.unknown(name))
        }
    }

    public static func desktopLineIsStrict(_ line: Data) -> Bool {
        let length = line.count + (line.last == 10 ? 0 : 1)
        return length <= DesktopGuest.maxFrame && (try? PluginJSON.rejectDuplicateKeys(line)) != nil
    }
}

/// Minimal Sendable JSON value for response bodies.
public enum SendableJSON: Equatable, Sendable {
    case string(String), number(Double), unsigned(UInt64), bool(Bool), array([SendableJSON]), object([String: SendableJSON]), null, other

    public init(_ any: Any) {
        switch any {
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) }
            else if !["d", "f"].contains(String(cString: n.objCType)), let u = UInt64(n.stringValue) { self = .unsigned(u) }
            else { self = .number(n.doubleValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map(Self.init))
        case let object as [String: Any]: self = .object(object.mapValues(Self.init))
        case is NSNull: self = .null
        default: self = .other
        }
    }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var double: Double? {
        switch self {
        case .number(let d): return d
        case .unsigned(let u): return Double(u)
        default: return nil
        }
    }
    public var uint64: UInt64? {
        if case .unsigned(let u) = self { return u }
        return nil
    }
    public var strings: [String]? {
        guard case .array(let array) = self else { return nil }
        let strings = array.compactMap(\.string)
        return strings.count == array.count ? strings : nil
    }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
}

/// Splits a byte stream on `\n` (bytes, not Characters: "\r\n" is one Swift Character).
public struct LineSplitter: Sendable {
    private var buffer = Data()
    public let maxLine: Int
    public private(set) var droppedOversized = 0
    private var discarding = false

    public init(maxLine: Int = GuestProtocol.maxLine) { self.maxLine = maxLine }

    public mutating func feed(_ bytes: Data) -> [Data] {
        var lines: [Data] = []
        for byte in bytes {
            if byte == 0x0A {
                if discarding { discarding = false } else {
                    var line = buffer
                    if line.last == 0x0D { line.removeLast() }
                    if !line.isEmpty { lines.append(line) }
                }
                buffer.removeAll(keepingCapacity: true)
            } else if !discarding {
                buffer.append(byte)
                if buffer.count > maxLine {
                    buffer.removeAll(); discarding = true; droppedOversized += 1
                }
            }
        }
        return lines
    }
}

public enum URLPolicy {
    public static func isWebURL(_ s: String) -> Bool {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), let host = u.host, !host.isEmpty else { return false }
        return scheme == "http" || scheme == "https"
    }
}

/// Only a versioned CLI reply can establish a login fact. Browser metadata and
/// unowned statusLine windows are separate, never alternate identity sources.
public struct ClaudeStatus: Equatable, Sendable {
    public let login: Bool?
    public var loggedIn: Bool { login == true }
    public let email: String?
    public let plan: String?
    public let browserLoggedIn: Bool
    public let browserEmail: String?
    public let browserPlan: String?
    public let fetchedAt: Date
    public var usageCache: [Window]

    public struct Window: Equatable, Sendable {
        public enum Period: String, Sendable {
            case fiveHour = "five_hour", sevenDay = "seven_day"
            var duration: TimeInterval { self == .fiveHour ? 5 * 3600 : 7 * 86400 }
        }
        public let period: Period
        public let percent: Double
        public let reset: Date

        public init?(period: Period, percent: Double, reset: Date, now: Date) {
            guard (0...100).contains(percent), reset > now,
                  reset.timeIntervalSince(now) <= period.duration else { return nil }
            self.period = period
            self.percent = percent
            self.reset = reset
        }
    }

    /// Discard windows that could still include observations from before the
    /// last identity boundary. Later windows are still unverified cache data.
    public mutating func suppressUsage(since boundary: Date) {
        usageCache.removeAll { $0.reset.timeIntervalSince(boundary) <= $0.period.duration }
    }

    public func visibleUsage(at now: Date) -> [Window] {
        guard loggedIn, now >= fetchedAt else { return [] }
        return usageCache.filter { $0.reset > now }
    }

    public init(loggedIn: Bool?, email: String? = nil, plan: String? = nil, usageCache: [Window] = [],
                browserLoggedIn: Bool = false, browserEmail: String? = nil, browserPlan: String? = nil,
                fetchedAt: Date = Date()) {
        self.login = loggedIn
        self.email = loggedIn == true ? email : nil
        self.plan = loggedIn == true ? plan : nil
        self.usageCache = loggedIn == true ? usageCache : []
        self.browserLoggedIn = loggedIn == false && browserLoggedIn
        self.browserEmail = self.browserLoggedIn ? browserEmail : nil
        self.browserPlan = self.browserLoggedIn ? browserPlan : nil
        self.fetchedAt = fetchedAt
    }

    /// Plan labels guestd may report for a browser session; anything else is dropped.
    public static let browserPlans: Set<String> = ["Free", "Pro", "Max", "Max 5x", "Max 20x", "Team", "Enterprise"]

    /// Same rule as guestd: one `@` between non-empty parts, at most 320 UTF-8 bytes, and no whitespace,
    /// control or bidi formatting characters.
    public static func isValidBrowserEmail(_ email: String) -> Bool {
        // Scalars, not characters: a combining mark after `@` must not hide it inside one grapheme.
        let parts = email.unicodeScalars.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, email.utf8.count <= 320 else { return false }
        let bidi: Set<UInt32> = [0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
        return !email.unicodeScalars.contains {
            $0.properties.isWhitespace || $0.properties.generalCategory == .control || bidi.contains($0.value)
        }
    }

    public static func supportsIdentity(_ body: [String: SendableJSON]) -> Bool {
        body["claude_status_version"]?.uint64 == 2
    }

    public init(body: [String: SendableJSON], fetchedAt: Date = Date()) {
        guard Self.supportsIdentity(body), body["source"]?.string == "claude_auth_status",
              let login = body["logged_in"]?.bool,
              body["auth_state"]?.string == (login ? "logged_in" : "logged_out") else {
            self.init(loggedIn: nil, fetchedAt: fetchedAt)
            return
        }
        func email(_ key: String) -> String? {
            body[key]?.string.flatMap { Self.isValidBrowserEmail($0) ? $0 : nil }
        }
        func plan(_ key: String) -> String? {
            body[key]?.string.flatMap { Self.browserPlans.contains($0) ? $0 : nil }
        }
        func window(_ period: Window.Period) -> Window? {
            guard case .object(let cache) = body["usage_cache"],
                  case .object(let fields) = cache[period.rawValue],
                  let reset = fields["resets_at"]?.uint64,
                  let pct = fields["used_percentage"]?.double else { return nil }
            return Window(period: period, percent: pct, reset: Date(timeIntervalSince1970: Double(reset)), now: fetchedAt)
        }
        self.init(loggedIn: login, email: email("email"), plan: plan("plan"),
                  usageCache: [window(.fiveHour), window(.sevenDay)].compactMap { $0 },
                  browserLoggedIn: body["browser_logged_in"]?.bool == true,
                  browserEmail: email("browser_email"), browserPlan: plan("browser_plan"), fetchedAt: fetchedAt)
    }
}
