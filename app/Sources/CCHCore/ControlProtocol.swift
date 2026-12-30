import CryptoKit
import Foundation

/// `attach` from an unshared host directory: `cch` asks 「共享当前目录？[Y/n]」 in the terminal and
/// re-sends `attach` with the answer. `allow` carries the identity the app reported, so the folder the
/// user confirmed is exactly the one that gets shared (a swap in between is refused).
public enum AttachShare: Equatable, Sendable {
    /// First attempt: an unshared directory is answered with `folder_unshared` (nothing is shared).
    case ask
    /// A read-only prompt is an upper bound even if the configuration changes before the retry.
    case allow(FolderIdentity, readOnly: Bool = false)
    /// 「n」 / not now: run in the account home, share nothing.
    case skip

    fileprivate func encode(into obj: inout [String: Any]) {
        switch self {
        case .ask: break
        case .skip: obj["share"] = "skip"
        case .allow(let id, let readOnly):
            obj["share"] = "allow"
            obj["share_token"] = Self.token(id)
            if readOnly { obj["share_read_only"] = true }
        }
    }

    /// `"<dev>:<ino>"` on the wire (JSON numbers are not safe for 64-bit inode values).
    public static func token(_ id: FolderIdentity) -> String { "\(id.dev):\(id.ino)" }

    public static func identity(token: String) -> FolderIdentity? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let d = UInt64(parts[0]), let i = UInt64(parts[1]) else { return nil }
        return FolderIdentity(dev: d, ino: i)
    }
}

/// `run/control.sock` protocol (storage-layout.md §4): one JSON request line per connection,
/// one JSON response line; `attach` / `ssh_proxy` then upgrade the same socket to PTY frames / raw bytes.
public enum ControlRequest: Equatable, Sendable {
    case list
    case start(AccountID)
    case stop(AccountID)
    /// `cwd` is the caller's host directory (CLI) or a guest path; the app maps host paths onto shared folders.
    case attach(AccountID, cols: Int, rows: Int, cwd: String?, exec: [String], share: AttachShare = .ask)
    case attachV2(AccountID, AttachV2)
    case pasteClipboardImage(AccountID, pasteToken: String)
    case sshProxy(AccountID)
    /// Integration checks (scripts/m1-gate.sh L2): host → guest `clipboard_set` over vsock 1024.
    case guestClipboardSet(AccountID, text: String)
    /// Waits for the guest's next `clipboard_changed` event; the reply carries only sha256 + byte count.
    case guestClipboardWait(AccountID, timeoutMs: Int)
    /// `cch claude` / `cch use`: read or change the persisted default account (state.json).
    case getDefault
    case setDefault(AccountID)
    case pluginList
    case pluginOn(String, PluginAccountSelection)
    case pluginOff(String, PluginAccountSelection)
    /// `replaceLoopback` confirms replacing a local address in the host settings (`*` for any).
    case pluginUse(String, PluginAccountSelection, replaceLoopback: String? = nil)
    case pluginUnuse
    case pluginAdd(path: String)
    case pluginRemove(String)

    /// guest_clipboard_set is a probe, not a transfer channel.
    public static let maxProbeClipboardBytes = 4096

    public var cmd: String {
        switch self {
        case .list: return "list"
        case .start: return "start"
        case .stop: return "stop"
        case .attach: return "attach"
        case .attachV2: return "attach_v2"
        case .pasteClipboardImage: return "paste_clipboard_image"
        case .sshProxy: return "ssh_proxy"
        case .guestClipboardSet: return "guest_clipboard_set"
        case .guestClipboardWait: return "guest_clipboard_wait"
        case .getDefault: return "get_default"
        case .setDefault: return "set_default"
        case .pluginList: return "plugin_list"
        case .pluginOn: return "plugin_on"
        case .pluginOff: return "plugin_off"
        case .pluginUse: return "plugin_use"
        case .pluginUnuse: return "plugin_unuse"
        case .pluginAdd: return "plugin_add"
        case .pluginRemove: return "plugin_rm"
        }
    }

    public var account: AccountID? {
        switch self {
        case .list, .getDefault, .pluginList, .pluginOn, .pluginOff, .pluginUse, .pluginUnuse, .pluginAdd, .pluginRemove: return nil
        case .start(let a), .stop(let a), .sshProxy(let a), .setDefault(let a): return a
        case .attach(let a, _, _, _, _, _): return a
        case .attachV2(let a, _), .pasteClipboardImage(let a, _): return a
        case .guestClipboardSet(let a, _), .guestClipboardWait(let a, _): return a
        }
    }

    public func line() -> Data {
        var obj: [String: Any] = ["cmd": cmd]
        if let a = account { obj["account"] = a.rawValue }
        if case .attach(_, let cols, let rows, let cwd, let exec, let share) = self {
            obj["cols"] = cols; obj["rows"] = rows; obj["cwd"] = cwd ?? NSNull(); obj["exec"] = exec
            share.encode(into: &obj)
        }
        if case .attachV2(_, let session) = self {
            obj["cols"] = session.cols
            obj["rows"] = session.rows
            obj["tty"] = session.tty
            obj["stdin"] = session.stdin?.rawValue
            obj["cwd"] = session.cwd.fields
            obj["exec"] = session.exec
            obj["required_caps"] = session.requiredCaps
            obj["env"] = session.env
            obj["share"] = "ask"
            session.share.encode(into: &obj)
        }
        if case .pasteClipboardImage(_, let token) = self { obj["paste_token"] = token }
        if case .guestClipboardSet(_, let text) = self { obj["text"] = text }
        if case .guestClipboardWait(_, let ms) = self { obj["timeout_ms"] = ms }
        switch self {
        case .pluginOn(let plugin, let selection), .pluginOff(let plugin, let selection), .pluginUse(let plugin, let selection, _):
            obj["plugin"] = plugin
            obj["account_flag"] = selection.accountFlag
            obj["env_account"] = selection.envAccount
            if case .pluginUse(_, _, let expected?) = self { obj["replace_loopback"] = expected }
        case .pluginRemove(let plugin): obj["plugin"] = plugin
        case .pluginAdd(let path): obj["path"] = path
        default: break
        }
        var data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        data.append(0x0A)
        return data
    }

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case badJSON, unknownCommand(String), badAccount, badArgs(String)
        public var description: String {
            switch self {
            case .badJSON: return "bad json"
            case .unknownCommand(let c): return "unknown cmd \(c)"
            case .badAccount: return "invalid account id"
            case .badArgs(let s): return s
            }
        }
    }

    public static func parse(_ line: Data) -> Result<ControlRequest, ParseError> {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let cmd = obj["cmd"] as? String else {
            return .failure(.badJSON)
        }
        if cmd == "list" { return .success(.list) }
        if cmd == "get_default" { return .success(.getDefault) }
        if ["plugin_list", "plugin_on", "plugin_off", "plugin_use", "plugin_unuse", "plugin_add", "plugin_rm"].contains(cmd) {
            return parsePlugin(cmd, obj: obj, line: line)
        }
        guard let raw = obj["account"] as? String, let id = AccountID(raw) else { return .failure(.badAccount) }
        if let flag = obj["share_read_only"], cmd == "attach" || cmd == "attach_v2" {
            guard obj["share"] as? String == "allow", let value = flag as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() else { return .failure(.badArgs("invalid share_read_only")) }
        }
        switch cmd {
        case "start": return .success(.start(id))
        case "stop": return .success(.stop(id))
        case "ssh_proxy": return .success(.sshProxy(id))
        case "set_default": return .success(.setDefault(id))
        case "attach_v2": return parseAttachV2(obj, account: id)
        case "paste_clipboard_image":
            guard obj.count == 3, let token = obj["paste_token"] as? String, UUID(uuidString: token) != nil else {
                return .failure(.badArgs("invalid paste token"))
            }
            return .success(.pasteClipboardImage(id, pasteToken: token))
        case "attach":
            let cols = obj["cols"] as? Int ?? 80, rows = obj["rows"] as? Int ?? 24
            guard (1...1000).contains(cols), (1...1000).contains(rows) else { return .failure(.badArgs("bad size")) }
            let exec = obj["exec"] as? [String] ?? []
            let share: AttachShare
            switch obj["share"] as? String {
            case nil, "ask": share = .ask
            case "skip": share = .skip
            case "allow":
                guard let t = obj["share_token"] as? String, let ident = AttachShare.identity(token: t) else {
                    return .failure(.badArgs("share=allow needs share_token"))
                }
                share = .allow(ident, readOnly: obj["share_read_only"] as? Bool == true)
            default: return .failure(.badArgs("bad share"))
            }
            return .success(.attach(id, cols: cols, rows: rows, cwd: obj["cwd"] as? String, exec: exec, share: share))
        case "guest_clipboard_set":
            guard let text = obj["text"] as? String, !text.isEmpty, text.utf8.count <= maxProbeClipboardBytes else {
                return .failure(.badArgs("text must be 1…\(maxProbeClipboardBytes) bytes"))
            }
            return .success(.guestClipboardSet(id, text: text))
        case "guest_clipboard_wait":
            let ms = obj["timeout_ms"] as? Int ?? 10_000
            guard (100...60_000).contains(ms) else { return .failure(.badArgs("timeout_ms must be 100…60000")) }
            return .success(.guestClipboardWait(id, timeoutMs: ms))
        default:
            return .failure(.unknownCommand(cmd))
        }
    }

    private static func parsePlugin(_ cmd: String, obj: [String: Any], line: Data) -> Result<Self, ParseError> {
        let invalid: Result<Self, ParseError> = .failure(.badArgs("invalid plugin request"))
        guard (try? PluginJSON.rejectDuplicateKeys(line, allowNull: true)) != nil else { return invalid }
        switch cmd {
        case "plugin_list":
            return obj.count == 1 ? .success(.pluginList) : invalid
        case "plugin_unuse":
            return obj.count == 1 ? .success(.pluginUnuse) : invalid
        case "plugin_add":
            guard obj.count == 2, let path = obj["path"] as? String, path.hasPrefix("/"),
                  !path.utf8.contains(0), path.utf8.count < 4096 else { return invalid }
            return .success(.pluginAdd(path: path))
        default:
            guard let id = obj["plugin"] as? String, PluginRules.validID(id) else { return invalid }
            if cmd == "plugin_rm" { return obj.count == 2 ? .success(.pluginRemove(id)) : invalid }
            var keys: Set<String> = ["cmd", "plugin", "account_flag", "env_account"]
            if cmd == "plugin_use" { keys.insert("replace_loopback") }
            guard Set(obj.keys).isSubset(of: keys) else { return invalid }
            var expected: String?
            if let value = obj["replace_loopback"], !(value is NSNull) {
                guard let raw = value as? String, !raw.isEmpty, raw.utf8.count <= 512, !raw.utf8.contains(0) else { return invalid }
                expected = raw
            }
            for key in ["account_flag", "env_account"] {
                if let value = obj[key], !(value is NSNull) {
                    guard let raw = value as? String, AccountID.isValid(raw) else { return invalid }
                }
            }
            let selection = PluginAccountSelection(accountFlag: obj["account_flag"] as? String,
                                                    envAccount: obj["env_account"] as? String)
            switch cmd {
            case "plugin_on": return .success(.pluginOn(id, selection))
            case "plugin_use": return .success(.pluginUse(id, selection, replaceLoopback: expected))
            default: return .success(.pluginOff(id, selection))
            }
        }
    }

    private static func parseAttachV2(_ obj: [String: Any], account: AccountID) -> Result<Self, ParseError> {
        let keys: Set<String> = ["cmd", "account", "cols", "rows", "tty", "stdin", "cwd", "exec",
                                 "share", "share_token", "share_read_only", "required_caps", "env"]
        guard Set(obj.keys).isSubset(of: keys),
              let tty = obj["tty"] as? NSNumber, CFGetTypeID(tty) == CFBooleanGetTypeID(),
              let cols = strictDimension(obj["cols"], tty: tty.boolValue),
              let rows = strictDimension(obj["rows"], tty: tty.boolValue),
              let fields = obj["cwd"] as? [String: String], let cwd = AttachV2.Cwd(fields: fields),
              let exec = obj["exec"] as? [String], AttachV2.validExec(exec, tty: tty.boolValue),
              let caps = (obj["required_caps"] ?? [String]()) as? [String] else {
            return .failure(.badArgs("invalid attach_v2 fields"))
        }
        let stdin = (obj["stdin"] as? String).flatMap(AttachStdin.init(rawValue:))
        guard tty.boolValue ? obj["stdin"] == nil : stdin != nil else {
            return .failure(.badArgs("invalid stdin mode"))
        }
        guard let env = (obj["env"] ?? [String: String]()) as? [String: String], AttachEnvironment.isValid(env) else {
            return .failure(.badArgs("invalid attach_v2 environment"))
        }
        let share: AttachShare
        switch ((obj["share"] ?? "ask") as? String, obj["share_token"]) {
        case ("ask", nil): share = .ask
        case ("skip", nil) where tty.boolValue: share = .skip
        case ("allow", let token as String) where tty.boolValue:
            guard let identity = AttachShare.identity(token: token) else { return .failure(.badArgs("invalid share token")) }
            share = .allow(identity, readOnly: obj["share_read_only"] as? Bool == true)
        default: return .failure(.badArgs("invalid share choice"))
        }
        return .success(.attachV2(account, AttachV2(cols: cols, rows: rows, tty: tty.boolValue, stdin: stdin,
                                                   cwd: cwd, exec: exec, share: share, requiredCaps: caps, env: env)))
    }

    private static func strictDimension(_ value: Any?, tty: Bool) -> UInt16? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !["d", "f"].contains(String(cString: n.objCType)),
              let i = n as? Int, ((tty ? 1 : 0)...1000).contains(i) else { return nil }
        return UInt16(i)
    }
}

/// `guest_clipboard_wait` answers with this digest so the clipboard text never crosses the socket.
public enum GuestClipboardDigest {
    public static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// The user-visible states (no 休眠).
public enum AccountPhase: String, Codable, Sendable, Equatable {
    case online
    case stopped
    case pausedDisconnected = "paused_disconnected"
    /// Running in `offline` mode: the VM is up, but it has no network by design.
    case offline

    public var label: String {
        switch self {
        case .online: return "在线"
        case .stopped: return "已关机"
        case .pausedDisconnected: return "已暂停联网"
        case .offline: return "离线"
        }
    }
}

public struct AccountSummary: Codable, Equatable, Sendable {
    public var id: String
    public var displayName: String
    public var state: AccountPhase

    /// Optional on old hosts. Unknown lifecycle values must not hide an otherwise usable row.
    public var lifecycle: String?

    public init(id: String, displayName: String, state: AccountPhase, lifecycle: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.state = state
        self.lifecycle = lifecycle
    }

    enum CodingKeys: String, CodingKey { case id, displayName = "display_name", state, lifecycle }
}

public enum ControlResponse {
    public static func ok(_ extra: [String: Any] = [:]) -> Data {
        var obj = extra; obj["ok"] = true
        return encode(obj)
    }

    public static func error(_ message: String, code: String? = nil, extra: [String: Any] = [:]) -> Data {
        var obj = extra
        obj["ok"] = false; obj["error"] = message
        if let code { obj["code"] = code }
        return encode(obj)
    }

    /// `get_default` / `set_default` reply: `{"ok":true,"account":id|null,"display_name":...,"account_count":N}`.
    public static func defaultAccount(_ summary: AccountSummary?, accountCount: Int? = nil) -> Data {
        var extra: [String: Any] = ["account": summary?.id ?? NSNull(), "display_name": summary?.displayName ?? NSNull()]
        if let accountCount { extra["account_count"] = accountCount }
        return ok(extra)
    }

    public static func list(_ accounts: [AccountSummary]) -> Data {
        let arr = accounts.map { account in
            var row = ["id": account.id, "display_name": account.displayName, "state": account.state.rawValue]
            row["lifecycle"] = account.lifecycle
            return row
        }
        return ok(["accounts": arr])
    }

    /// plugin_rm completes immediately unless a nonempty pending_accounts list names accounts
    /// whose settings prevented cleanup. That partial success leaves the item in removing.
    public static func pluginRemoved(_ id: String, pendingAccounts: [AccountID]) -> Data {
        var fields: [String: Any] = ["plugin": id]
        if !pendingAccounts.isEmpty {
            fields["pending_accounts"] = Set(pendingAccounts).sorted().map(\.rawValue)
        }
        return ok(fields)
    }

    private static func encode(_ obj: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{\"ok\":false}".utf8)
        data.append(0x0A)
        return data
    }

    public struct Parsed: Sendable {
        public var ok: Bool
        public var error: String?
        public var code: String?
        /// `start` / `stop` result state (`online`, `offline`, `paused_disconnected`, `stopped`).
        public var state: AccountPhase?
        public var accounts: [AccountSummary]
        /// `get_default` / `set_default` result.
        public var account: String?
        public var displayName: String?
        public var accountCount: Int?
        /// `attach` result: the guest working directory, nil when the host cwd is not shared.
        public var cwd: String?
        /// `attach` result: why the session starts in the account home instead (printed by `cch`).
        public var notice: String?
        /// `folder_unshared`: the directory (`~/…` form) and its identity token for `share: allow`.
        public var folderPath: String?
        public var shareToken: String?
        public var shareReadOnly: Bool?
        public var shareInterruptWarning: Bool?
        public var mode: String?
        public var caps: [String]?
        public var cgroupReap: Bool?
        public var pasteToken: String?
        public var disposition: String?
        public var plugins: [PluginSummary]?
        public var plugin: String?
        public var pluginState: PluginPhase?
        public var host: String?
        public var port: UInt16?
        public var listening: Bool?
        public var version: String?
        public var sha256: String?
        public var ambiguousAccounts: [String]?
        public var pendingAccounts: [AccountID]?
        public var waitingForVM: Bool?
        public var keptHostKeys: [String]?
        /// `plugin_use`: model settings stashed until unuse. Nil from an App that predates the field.
        public var stashedHostKeys: [String]?
        public var modelAction: PluginHostActivation.ModelAction?
        /// `plugin_use`: the local address that was backed up and replaced.
        public var replacedLoopback: String?
    }

    public static func parse(_ line: Data) -> Parsed? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        var accounts: [AccountSummary] = []
        for a in obj["accounts"] as? [[String: Any]] ?? [] {
            if let id = a["id"] as? String, let s = a["state"] as? String, let st = AccountPhase(rawValue: s) {
                accounts.append(AccountSummary(id: id, displayName: a["display_name"] as? String ?? id,
                                               state: st, lifecycle: a["lifecycle"] as? String))
            }
        }
        let pluginList = obj["plugins"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
            .flatMap { try? JSONDecoder().decode([PluginSummary].self, from: $0) }
        let extra = obj["extra"] as? [String: Any]
        let pending = (obj["pending_accounts"] as? [String]).flatMap { names -> [AccountID]? in
            let accounts = names.compactMap(AccountID.init)
            guard !accounts.isEmpty, accounts.count == names.count, accounts == Set(accounts).sorted() else { return nil }
            return accounts
        }
        // Setting names are only checked for shape, so a later App can manage more settings. The bounds
        // exceed what an activation reports (`PluginHostActivation.StashKey.nameLimit` and `countLimit`).
        func settingNames(_ field: String) -> [String]? {
            guard let names = obj[field] as? [String], names.count <= 512, Set(names).count == names.count,
                  names.allSatisfy({ name in
                      name.utf8.allSatisfy { $0 < 0x80 }
                          && name.range(of: #"^[A-Za-z][A-Za-z0-9_]{0,127}\z"#, options: .regularExpression) != nil
                  })
            else { return nil }
            return names
        }
        let kept = settingNames("kept_keys")
        let stashed = settingNames("stashed_keys")
        guard obj["pending_accounts"] == nil || pending != nil, obj["kept_keys"] == nil || kept != nil,
              obj["stashed_keys"] == nil || stashed != nil else { return nil }
        return Parsed(ok: obj["ok"] as? Bool ?? false, error: obj["error"] as? String, code: obj["code"] as? String,
                      state: (obj["state"] as? String).flatMap(AccountPhase.init(rawValue:)),
                      accounts: accounts, account: obj["account"] as? String, displayName: obj["display_name"] as? String,
                      accountCount: obj["account_count"] as? Int,
                      cwd: obj["cwd"] as? String, notice: obj["notice"] as? String,
                      folderPath: obj["folder_path"] as? String, shareToken: obj["share_token"] as? String,
                      shareReadOnly: obj["share_read_only"] as? Bool,
                      shareInterruptWarning: obj["share_interrupt_warning"] as? Bool,
                      mode: obj["mode"] as? String, caps: obj["caps"] as? [String],
                      cgroupReap: (obj["cgroup_reap"] as? NSNumber).flatMap {
                          CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
                      }, pasteToken: obj["paste_token"] as? String, disposition: obj["disposition"] as? String,
                      plugins: pluginList, plugin: obj["plugin"] as? String,
                      pluginState: (obj["state"] as? String).flatMap(PluginPhase.init(rawValue:)),
                      host: obj["host"] as? String, port: (obj["port"] as? Int).flatMap(UInt16.init(exactly:)),
                      listening: obj["listening"] as? Bool, version: obj["version"] as? String,
                      sha256: obj["sha256"] as? String, ambiguousAccounts: extra?["accounts"] as? [String],
                      pendingAccounts: pending, waitingForVM: obj["waiting_for_vm"].flatMap { SendableJSON($0).bool },
                      keptHostKeys: kept, stashedHostKeys: stashed,
                      modelAction: (obj["model_action"] as? String).flatMap(PluginHostActivation.ModelAction.init),
                      replacedLoopback: obj["replaced_loopback"] as? String)
    }
}
