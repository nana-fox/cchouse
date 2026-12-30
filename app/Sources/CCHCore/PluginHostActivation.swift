import CryptoKit
import Darwin
import Foundation

/// No settings values, endpoint or backup contents escape the read lock.
public struct HostActivationSnapshot: Equatable, Sendable {
    public enum Recovery: Sendable { case absent, recorded, pending, unknown }
    public enum SettingsOwnership: Sendable { case verified, partial, drifted, missing, unknown }
    public enum EndpointValidity: Sendable { case valid, invalid, unknown }

    public let recovery: Recovery
    public let reference: PluginHostActivation.Reference?
    public let settingsOwnership: SettingsOwnership
    public let endpointValidity: EndpointValidity
    public private(set) var runtimeAvailability: PluginRuntimeAvailability = .unavailable

    public static let absent = Self(recovery: .absent, reference: nil, settingsOwnership: .unknown, endpointValidity: .unknown)
    public static let unknown = Self(recovery: .unknown, reference: nil, settingsOwnership: .unknown, endpointValidity: .unknown)

    public var hasRestoreRecord: Bool { recovery == .recorded || recovery == .pending }

    public func projected(account: AccountID, pluginID: String, installed: Bool,
                          runtime: PluginRuntimeAvailability) -> Self {
        let matches = reference.map { $0.account == account && $0.pluginID == pluginID } ?? true
        var row = matches ? self : .absent
        if !installed && row.ownership == .verified {
            row = Self(recovery: row.recovery, reference: row.reference, settingsOwnership: row.settingsOwnership,
                       endpointValidity: .invalid)
        }
        row.runtimeAvailability = runtime
        return row
    }

    public var ownership: HostOwnership {
        switch recovery {
        case .absent: return .unconfigured
        case .unknown: return .unknown
        case .pending: return .restorePending
        case .recorded:
            switch settingsOwnership {
            case .verified: return endpointValidity == .valid ? .verified : .restorePending
            case .partial: return .partial
            case .drifted: return .drifted
            case .missing: return .missing
            case .unknown: return .unknown
            }
        }
    }
}

/// Shared by the App and the CLI so restoration still works with no control socket.
public struct PluginHostActivation {
    public struct Reference: Equatable, Sendable {
        public let account: AccountID
        public let accountInstanceUUID: UUID
        public let pluginID: String
        public let tokenVersion: UInt64

        public init(account: AccountID, accountInstanceUUID: UUID, pluginID: String, tokenVersion: UInt64) {
            self.account = account
            self.accountInstanceUUID = accountInstanceUUID
            self.pluginID = pluginID
            self.tokenVersion = tokenVersion
        }
    }

    public enum Key: CaseIterable, RawRepresentable {
        case baseURL, authToken, apiKey

        public init?(rawValue: String) {
            guard let key = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
            self = key
        }

        public var rawValue: String {
            switch self {
            case .baseURL: return "ANTHROPIC_BASE_URL"
            case .authToken: return "ANTHROPIC_AUTH_TOKEN"
            case .apiKey: return "ANTHROPIC_API_KEY"
            }
        }
    }

    /// Claude Code settings that pick a model, a `/model` picker row or a route for the previous
    /// endpoint. `use` stashes every one that is present and `unuse` puts each back (plugin.md §8.4).
    public enum StashKey {
        case env(String), setting(String)

        static let envNames: Set<String> = ["ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_MODEL", "ANTHROPIC_SMALL_FAST_MODEL",
                                            "CLAUDE_CODE_SUBAGENT_MODEL", "CLAUDE_CODE_AUTO_MODE_MODEL",
                                            "CLAUDE_CODE_MAX_CONTEXT_TOKENS"]
        /// Top-level settings, in the order they are reported.
        static let settingNames = ["model", "modelPicker", "modelOverrides", "fallbackModel", "advisorModel"]

        /// Longest managed name in bytes, and most settings one activation stashes, so that a control
        /// response can always list them (`ControlResponse.parse` accepts more).
        public static let nameLimit = 128
        public static let countLimit = 256

        /// Also every `ANTHROPIC_DEFAULT_<TIER>_MODEL` and `ANTHROPIC_CUSTOM_MODEL_OPTION`, each with its
        /// `_NAME`, `_DESCRIPTION` and `_SUPPORTED_CAPABILITIES` variables, so later tiers are included.
        public static func isEnvName(_ name: String) -> Bool {
            guard isASCII(name) else { return false }
            if envNames.contains(name) { return true }
            let stem = ["_NAME", "_DESCRIPTION", "_SUPPORTED_CAPABILITIES"].first(where: name.hasSuffix)
                .map { name.dropLast($0.count) } ?? Substring(name)
            if stem == "ANTHROPIC_CUSTOM_MODEL_OPTION" { return true }
            let prefix = "ANTHROPIC_DEFAULT_", suffix = "_MODEL"
            guard stem.hasPrefix(prefix), stem.hasSuffix(suffix), stem.count > prefix.count + suffix.count else { return false }
            return stem.dropFirst(prefix.count).dropLast(suffix.count).allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
        }

        static func isSettingName(_ name: String) -> Bool {
            isASCII(name) && settingNames.contains(name)
        }

        /// Swift compares strings by canonical equivalence, so a look-alike such as U+212A KELVIN SIGN
        /// would match `K`. Settings keys are compared by their bytes instead.
        private static func isASCII(_ name: String) -> Bool {
            name.utf8.count <= nameLimit && name.utf8.allSatisfy { $0 < 0x80 }
        }

        /// The name shown to the user. Env variables and top-level settings never share one.
        public var name: String {
            switch self {
            case .env(let name), .setting(let name): return name
            }
        }

        /// The managed settings present, env names sorted before top-level settings.
        static func present(in document: [String: Any], env: [String: Any]) -> [StashKey] {
            env.keys.filter(isEnvName).sorted().map(StashKey.env) + settingNames.filter { document[$0] != nil }.map(StashKey.setting)
        }

        func value(in document: [String: Any], env: [String: Any]) -> Any? {
            switch self {
            case .env(let name): return env[name]
            case .setting(let name): return document[name]
            }
        }

        /// A nil `value` removes the setting.
        func set(_ value: Any?, in document: inout [String: Any], env: inout [String: Any]) {
            switch self {
            case .env(let name): env[name] = value
            case .setting(let name): document[name] = value
            }
        }
    }

    public enum Restoration {
        case restored(keptKeys: [String])
        /// The connection settings were left alone when releasing a stale record.
        case detached(keptKeys: [String])

        public var keptKeys: [String] {
            switch self {
            case .restored(let keys), .detached(let keys): return keys
            }
        }
    }

    public struct Activation: Equatable {
        /// The confirmed local address that was backed up and replaced.
        public let replacedLoopback: String?
        /// Model settings moved out of the settings file by this call, by name.
        public let stashedKeys: [String]
    }

    public struct Endpoint {
        let port: UInt16
        let token: String

        public init(port: UInt16, token: String) {
            self.port = port
            self.token = token
        }

        var baseURL: String { "http://127.0.0.1:\(port)" }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case unsafeSettings, invalidState, changed, modelChanged, busy, detached, io
        /// Settings that cannot coexist with the extension, such as `apiKeyHelper`.
        case conflict(String)
        /// The user's own local address (`scheme://host[:port]` only). `stashKeys` names the model
        /// settings a confirmed switch also stashes; their values are never included.
        case loopbackInUse(String, stashKeys: [String])
        /// Another data root's activation. Replacing it would lose that root's restore snapshot.
        case foreignActivation

        public var description: String {
            switch self {
            case .unsafeSettings: return "无法安全改写 ~/.claude/settings.json，请检查文件类型、属主、大小和 JSON 格式"
            case .invalidState: return "无法安全读取本机扩展接入记录"
            case .changed: return "~/.claude/settings.json 已发生变化，请核对本机 Claude Code 的设置后重试"
            case .modelChanged: return "模型路由已改动，请先断开接入再重试（cch plugin unuse）"
            case .busy: return "正在读写本机扩展设置，请稍后重试"
            case .detached: return "旧接入记录已解除，当前连接地址和令牌已保留。请重新发起接入"
            case .io: return "无法保存或还原本机扩展设置"
            case .conflict(let name): return "~/.claude/settings.json 中的 \(name) 与扩展冲突，请先移除"
            case .loopbackInUse(let url, _): return "~/.claude/settings.json 已设置 \(Key.baseURL.rawValue)=\(url)"
            case .foreignActivation:
                return "~/.claude/settings.json 已由另一个 cchouse 数据目录设为使用扩展。请先在那边停止使用（或运行它的 cch plugin unuse），再回来重试。"
            }
        }
    }

    /// Accepted as `replacingLoopback` to replace whatever local address is configured (CLI `--force`).
    public static let anyLoopback = "*"
    /// Every extension token starts with this prefix (plugin.md §6.2).
    public static let tokenPrefix = "cchp_"

    private static let settingsLimit = 1024 * 1024
    // Escaping old values can expand the serialized snapshot beyond the settings file limit.
    private static let stateLimit = 8 * settingsLimit
    private static let absentDigest = digest(Data())
    private static let lockName = ".host-activation.lock"
    private let paths: CCHPaths
    private let settingsURL: URL
    private let settingsAccessAllowed: Bool
    private let beforeCompare: () throws -> Void
    private let statEntry: StatEntry

    public init(paths: CCHPaths, home: URL? = nil) {
        let settingsAccessAllowed = home != nil || !SecretStorePolicy.isUnderTest
        let environmentHome = ProcessInfo.processInfo.environment["HOME"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        }
        self.init(paths: paths, home: home ?? environmentHome ?? FileManager.default.homeDirectoryForCurrentUser,
                  settingsAccessAllowed: settingsAccessAllowed, beforeCompare: {})
    }

    // The test seam exercises changes made by editors that don't hold the activation lock.
    /// `fstatat` without following a symbolic link. Tests replace it to inject errors.
    typealias StatEntry = (Int32, String, inout stat) -> Int32

    init(paths: CCHPaths, home: URL, settingsAccessAllowed: Bool = true, beforeCompare: @escaping () throws -> Void,
         statEntry: @escaping StatEntry = { fstatat($0, $1, &$2, AT_SYMLINK_NOFOLLOW) }) {
        self.statEntry = statEntry
        self.paths = paths
        self.settingsAccessAllowed = settingsAccessAllowed
        self.beforeCompare = beforeCompare
        settingsURL = settingsAccessAllowed
            ? home.resolvingSymlinksInPath().appendingPathComponent(".claude/settings.json")
            : home.appendingPathComponent(".claude/settings.json")
    }

    public var watchedSettingsFile: URL? { settingsAccessAllowed ? settingsURL : nil }

    /// Queries must not enter the writer's lock creation or recovery path. A single verify
    /// reread bounds the work even when an editor keeps replacing the same path.
    public func snapshot(lookup: (Reference) -> Endpoint?) -> HostActivationSnapshot {
        guard settingsAccessAllowed, DataLayout.check(paths.root) == nil else { return .unknown }
        do {
            guard let root = try Directory.open(paths.root.path),
                  let secrets = try root.child(paths.secretsDir.lastPathComponent, create: false, privateDirectory: true),
                  let state = try secrets.child(paths.pluginHostActivationDir.lastPathComponent, create: false,
                                                privateDirectory: true) else { return .absent }
            let lock = openat(state.fd, Self.lockName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard lock >= 0 else {
                guard errno == ENOENT, try stateFile(state) == nil,
                      try state.identity(of: Self.lockName, stat: statEntry) == .absent,
                      state.isInPlace(paths.pluginHostActivationDir.path) else { return .unknown }
                return .absent
            }
            defer { close(lock) }
            var info = stat()
            guard fstat(lock, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_mode & 0o7777 == 0o600, info.st_nlink == 1, flock(lock, LOCK_SH | LOCK_NB) == 0
            else { return .unknown }
            let file = try stateFile(state)
            let result = try inspect(file, lookup: lookup)
            guard try stateFile(state)?.fingerprint == file?.fingerprint,
                  try state.identity(of: Self.lockName, stat: statEntry) == .present(Identity(info)),
                  state.isInPlace(paths.pluginHostActivationDir.path) else { return .unknown }
            return result
        } catch { return .unknown }
    }

    private func inspect(_ file: Snapshot?, lookup: (Reference) -> Endpoint?) throws -> HostActivationSnapshot {
        guard let file else { return .absent }
        // Reconcile only in memory. An interrupted first use can have no committed target.
        let result = try reconcile(file: file)
        guard let target = result.record?.target else {
            return .init(recovery: .pending, reference: nil, settingsOwnership: .unknown, endpointValidity: .unknown)
        }
        let validity: HostActivationSnapshot.EndpointValidity = try target.matches(lookup) ? .valid : .invalid
        let ownership: HostActivationSnapshot.SettingsOwnership
        do {
            let directory = try settingsDirectory(create: false)
            if let directory, flock(directory.fd, LOCK_SH | LOCK_NB) != 0 { throw Failure.changed }
            let current = try directory?.read(settingsURL.lastPathComponent, limit: Self.settingsLimit)
            if let current {
                switch try target.ownership(of: Self.settings(current).1) {
                case .owned: ownership = .verified
                case .partial: ownership = .partial
                case .detached: ownership = .drifted
                }
            } else { ownership = .missing }
            try beforeCompare()
            if let directory { try verify(current, in: directory) }
            else if try settingsDirectory(create: false) != nil { throw Failure.changed }
        } catch {
            return .init(recovery: result.pending ? .pending : .recorded, reference: target.reference, settingsOwnership: .unknown,
                         endpointValidity: validity)
        }
        return .init(recovery: result.pending ? .pending : .recorded, reference: target.reference,
                     settingsOwnership: ownership, endpointValidity: validity)
    }

    public func active(lookup: (Reference) -> Endpoint?) throws -> Reference? {
        try withLock(create: false) { directory in
            guard let record = try readRecord(directory), try record.target.matches(lookup) else { return nil }
            return record.target.reference
        }
    }

    /// Settings may still refer to the recorded extension while its endpoint is unavailable.
    public func hasRecordedUse(of pluginID: String) throws -> Bool {
        try withLock(create: false) { directory in
            try readRecord(directory)?.target.reference.pluginID == pluginID
        }
    }

    private static let modelKey = "ANTHROPIC_MODEL"

    public enum ModelAction: String, Sendable {
        case preserved, initialized
    }

    /// Match what Claude Code sends, not a family resemblance in the service's catalogue.
    /// These aliases and the no-selection default were observed with Claude Code 2.1.358
    /// against a loopback endpoint, after removing the old gateway's tier overrides.
    public struct ModelPreference: Equatable {
        public static let defaultID = "claude-opus-5-6"
        private static let aliases = ["opus": defaultID, "sonnet": "claude-sonnet-5-6",
                                      "haiku": "claude-haiku-5-5", "fable": "claude-fable-5-2"]
        private let selected: [Data]
        public let canInitialize: Bool
        public var hasSelection: Bool { !selected.isEmpty }

        fileprivate init(values: [Any], canInitialize: Bool) {
            self.canInitialize = canInitialize && values.isEmpty
            selected = values.map { value in
                guard var name = value as? String, name.utf8.allSatisfy({ $0 < 128 }) else { return Data() }
                if name.hasSuffix("[1m]") { name.removeLast(4) }
                return Data(SHA256.hash(data: Data((Self.aliases[name] ?? name).utf8)))
            }
        }

        public func action(for id: String) -> ModelAction? {
            if hasSelection { return .preserved }
            return canInitialize && id != Self.defaultID ? .initialized : nil
        }

        public func accepts(_ id: String) -> Bool {
            if !hasSelection { return id == Self.defaultID || canInitialize }
            let candidate = Data(SHA256.hash(data: Data(id.utf8)))
            return selected.allSatisfy { $0 == candidate }
        }
    }

    /// Opaque proof of the files the user agreed to replace. Never holds their contents.
    public struct Preparation: Equatable {
        fileprivate let settings: Snapshot.Fingerprint?
        fileprivate let record: Snapshot.Fingerprint?
        fileprivate let intent: Snapshot.Fingerprint
        public let active: Reference?
        public let preference: ModelPreference
    }

    private func preparation(_ state: Directory, file: Snapshot?, current: Snapshot?, active: Reference?,
                             preference: ModelPreference) throws -> Preparation {
        guard let intent = try state.read(Self.lockName, limit: 64, privateFile: true) else { throw Failure.changed }
        return Preparation(settings: current?.fingerprint, record: file?.fingerprint, intent: intent.fingerprint,
                           active: active, preference: preference)
    }

    /// Do not repair, detach, or stage anything while deciding whether to send a paid request.
    public func prepareUse(lookup: (Reference) -> Endpoint?, replacingLoopback expected: String?) throws -> Preparation {
        try withLock(create: true, nonblocking: true, newIntent: true) { state in
            guard let state else { throw Failure.io }
            let file = try stateFile(state)
            let settings = try settingsDirectory(create: false)
            if let settings { try Self.lockExclusive(settings.fd, nonblocking: true) }
            let result = try reconcile(file: file)
            guard !result.pending else { throw Failure.invalidState }
            let current = try settings?.read(settingsURL.lastPathComponent, limit: Self.settingsLimit)
            let (document, env) = try Self.settings(current)
            try Self.requireCompatible(document, env: env)
            if let old = result.record {
                guard try old.target.ownership(of: env) == .owned, try old.target.matches(lookup),
                      env[Key.apiKey.rawValue] == nil, expected == nil || expected == Self.anyLoopback
                else { throw Failure.changed }
                for key in old.stash.keys where key.name != Self.modelKey && key.name != "model" {
                    guard key.value(in: document, env: env) == nil else { throw Failure.modelChanged }
                }
            } else {
                if let token = env[Key.authToken.rawValue] as? String, token.hasPrefix(Self.tokenPrefix) {
                    throw Failure.foreignActivation
                }
                if let url = (env[Key.baseURL.rawValue] as? String).flatMap(Self.loopback) {
                    guard expected == Self.anyLoopback || expected == url else {
                        throw Failure.loopbackInUse(url, stashKeys: StashKey.present(in: document, env: env).map(\.name).filter { $0 != "model" })
                    }
                } else if expected != nil && expected != Self.anyLoopback { throw Failure.changed }
            }
            let old = result.record?.target
            let initialized = try Self.digestValue(document["model"]) == old?.initialDigest
            let forced = try Self.digestValue(env[Self.modelKey]) == old?.modelDigest
            // First use isolates the previous endpoint's env. A later user override
            // must survive a switch and agree with any saved preference.
            let values = [initialized ? nil : document["model"], old == nil || forced ? nil : env[Self.modelKey]].compactMap { $0 }
            let preference = ModelPreference(values: values, canInitialize: old == nil || initialized)
            return try preparation(state, file: file, current: current, active: old?.reference, preference: preference)
        }
    }

    public func check(_ proof: Preparation) throws {
        try withLock(create: false, nonblocking: true) { state in
            guard let state else { throw Failure.changed }
            let settings = try settingsDirectory(create: false)
            if let settings { try Self.lockExclusive(settings.fd, nonblocking: true) }
            let current = try settings?.read(settingsURL.lastPathComponent, limit: Self.settingsLimit)
            guard try preparation(state, file: stateFile(state), current: current, active: proof.active, preference: proof.preference) == proof else {
                throw Failure.changed
            }
        }
    }

    /// Returns the replaced local address when `expected` confirmed one. `expected` must equal the
    /// address from `loopbackInUse`, or be `anyLoopback`, as read again under the settings lock.
    /// A recorded endpoint must match both its credential and the settings before a switch.
    @discardableResult
    public func use(_ reference: Reference, endpoint: Endpoint, lookup: (Reference) -> Endpoint?,
                    replacingLoopback expected: String? = nil, verified: (Preparation, String)? = nil,
                    validate: () throws -> Void = {}) throws -> Activation {
        guard PluginRules.validID(reference.pluginID), reference.tokenVersion > 0, endpoint.port > 0 else { throw Failure.invalidState }
        return try withLock(create: true, nonblocking: verified != nil) { state in
            guard let state else { throw Failure.io }
            let initial = try stateFile(state)
            guard let settings = try settingsDirectory(create: initial == nil) else {
                guard verified == nil else { throw Failure.changed }
                guard initial != nil else { throw Failure.io }
                _ = try reconcile(file: initial)
                try clearRecordWithMissingSettings(state, settings: nil)
                throw Failure.detached
            }
            // Competing data roots each have their own state lock but share this directory.
            try Self.lockExclusive(settings.fd, nonblocking: verified != nil)
            // Until we commit a change or prove the connection has detached, keep any interrupted
            // activation in memory and keep the original state available for byte-for-byte rollback.
            let reconciled = try reconcile(file: initial)
            let old = reconciled.record
            let current = try settings.read(settingsURL.lastPathComponent, limit: Self.settingsLimit)
            if let (proof, _) = verified {
                guard !reconciled.pending,
                      try preparation(state, file: initial, current: current, active: old?.target.reference,
                                      preference: proof.preference) == proof
                else { throw Failure.changed }
                try validate()
            }
            var (document, env) = try Self.settings(current)
            let ownership = try old.map { try current == nil ? .detached : $0.target.ownership(of: env) }
            if let old, ownership == .detached {
                guard verified == nil else { throw Failure.changed }
                if let current {
                    try restore(old, current: current, contents: (document, env), settings: settings, state: state,
                                preservingConnection: true)
                } else {
                    try clearRecordWithMissingSettings(state, settings: settings)
                }
                if let leftover = reconciled.leftover { remove(leftover, in: settings) }
                throw Failure.detached
            }
            try Self.requireCompatible(document, env: env)
            if let token = env[Key.authToken.rawValue] as? String, token.hasPrefix(Self.tokenPrefix),
               try Self.digestValue(token) != old?.target.applied[Key.authToken.rawValue] {
                throw Failure.foreignActivation
            }
            let confirmed = expected.flatMap { $0 == Self.anyLoopback ? nil : $0 }
            var protected = Set<String>()
            if let old {
                protected = try old.protectedKeys(document: document, env: env)
                if try Self.digestValue(env[Self.modelKey]) == old.target.modelDigest { env[Self.modelKey] = nil }
                if try Self.digestValue(document["model"]) == old.target.initialDigest { document["model"] = nil }
            }
            let present = StashKey.present(in: document, env: env).filter { key in
                guard verified != nil else { return true }
                return key.name != "model" && (old == nil || key.name != Self.modelKey)
            }
            let previous: [String: Any]
            var stash: Stash
            let stashing: [StashKey]
            var replaced: String?
            if let old {
                guard ownership == .owned else { throw Failure.changed }
                guard try old.target.matches(lookup) else { throw Failure.invalidState }
                // Leave an API key added by an editor in place.
                guard confirmed == nil, env[Key.apiKey.rawValue] == nil else { throw Failure.changed }
                previous = old.previous
                stash = old.stash
                if reference == old.target.reference {
                    guard try old.target.matches(endpoint) else { throw Failure.invalidState }
                    return Activation(replacedLoopback: nil, stashedKeys: [])
                }
                // Capture newly introduced model settings. A key already stashed keeps
                // both its original value and the user's replacement in place.
                stashing = present.filter { old.stash[$0] == nil }
            } else {
                if let current = (env[Key.baseURL.rawValue] as? String).flatMap(Self.loopback) {
                    guard let expected, expected == Self.anyLoopback || expected == current else {
                        throw Failure.loopbackInUse(current, stashKeys: present.map(\.name))
                    }
                    replaced = current
                } else if confirmed != nil {
                    throw Failure.changed
                }
                previous = env.filter { Key(rawValue: $0.key) != nil }
                stash = Stash()
                stashing = present
            }
            let before = try Dictionary(uniqueKeysWithValues: Self.evidence.map { key in
                (key.rawValue, try Self.digestValue(env[key.rawValue]))
            })
            for key in stashing {
                stash[key] = key.value(in: document, env: env)
                key.set(nil, in: &document, env: &env)
            }
            guard stash.count <= StashKey.countLimit else { throw Failure.unsafeSettings }
            var initialDigest: String?
            if let (proof, model) = verified {
                guard proof.preference.accepts(model) else { throw Failure.modelChanged }
                if proof.preference.action(for: model) == .initialized {
                    document["model"] = model
                    initialDigest = try Self.digestValue(model)
                }
            }
            env[Key.baseURL.rawValue] = endpoint.baseURL
            env[Key.authToken.rawValue] = endpoint.token
            env.removeValue(forKey: Key.apiKey.rawValue)
            document["env"] = env
            let applied = try Dictionary(uniqueKeysWithValues: Key.allCases.map { key in
                (key.rawValue, try Self.digestValue(env[key.rawValue]))
            })
            let target = Target(reference: reference, applied: applied, initialDigest: initialDigest, protected: protected)
            guard try target.matches(lookup) else { throw Failure.invalidState }
            let record = Record(target: target, previous: previous, stash: stash)
            try commit(record, document: document, previous: old, before: before, current: current, initial: initial,
                       state: state, settings: settings, validate: validate)
            // The committed record no longer names a file an earlier interrupted write left behind.
            if let leftover = reconciled.leftover { remove(leftover, in: settings) }
            return Activation(replacedLoopback: replaced, stashedKeys: stashing.map(\.name))
        }
    }

    /// Publish settings and recovery state together, including same-endpoint upgrades.
    private func commit(_ record: Record, document: [String: Any], previous old: Record?, before: [String: String],
                        current: Snapshot?, initial: Snapshot?, state: Directory, settings: Directory,
                        validate: () throws -> Void) throws {
        let data = try Self.encodeSettings(document)
        let temp = try settings.stage(data, mode: (current?.mode ?? 0o600) & ~0o077)
        // While a pending record names the staged file, its presence shows the rename never ran.
        var keepStaged = false
        defer { if !keepStaged { settings.discard(temp) } }
        try settings.sync()

        // Publish the recovery information before settings can contain the new token.
        // The staged inode identifies the rename even if an editor then changes the file in place.
        var renamed = false
        do {
            try writeRecord(record, in: state, pending: Pending(file: temp.identity, staged: temp.name,
                                                                fallback: old, before: before))
            try beforeCompare()
            try verify(current, in: settings)
            try validate()
            try settings.publish(temp, as: settingsURL.lastPathComponent, exclusively: current == nil)
            renamed = true
            try settings.sync()
        } catch {
            if !renamed {
                // The state goes back before the staged file is removed.
                do {
                    if let initial { try publishState(initial.data, in: state) }
                    else { try clearRecord(state) }
                } catch {
                    keepStaged = true
                    throw error
                }
            }
            throw error
        }
        try writeRecord(record, in: state)
    }

    /// Predicate and restore run under the same lock, so a concurrent use cannot change the target between them.
    @discardableResult
    public func unuse() throws -> Restoration? {
        try unuse(matching: { _ in true }, explicit: true)
    }

    @discardableResult
    public func unuse(if matches: (Reference) -> Bool) throws -> Restoration? {
        try unuse(matching: matches)
    }

    /// Used during account operations to verify the recorded instance and credential as well.
    @discardableResult
    public func unuse(validating lookup: (Reference) -> Endpoint?,
                      if matches: (Reference) -> Bool) throws -> Restoration? {
        try unuse(matching: matches, restoring: { target in
            guard try target.matches(lookup) else { throw Failure.invalidState }
            return true
        })
    }

    @discardableResult
    public func unuseInvalid(lookup: (Reference) throws -> Endpoint?) throws -> Restoration? {
        try unuse(matching: { _ in true }, recover: true, restoring: { try !$0.matches(lookup) })
    }

    private func unuse(matching matches: (Reference) -> Bool, explicit: Bool = false, recover: Bool = false,
                       restoring shouldRestore: (Target) throws -> Bool = { _ in true }) throws -> Restoration? {
        try withLock(create: false, newIntent: explicit) { state in
            guard let state, let file = try stateFile(state) else { return nil }
            let settings = try settingsDirectory(create: false)
            if let settings { try Self.lockExclusive(settings.fd) }
            let reconciled = try reconcile(file: file)
            guard let record = reconciled.record else {
                if reconciled.pending { try clearRecord(state) }
                if let leftover = reconciled.leftover { remove(leftover, in: settings) }
                return nil
            }
            guard matches(record.target.reference) else { return nil }
            let result: Restoration
            if let settings, let current = try settings.read(settingsURL.lastPathComponent, limit: Self.settingsLimit) {
                let contents = try Self.settings(current)
                let ownership = try record.target.ownership(of: contents.1)
                guard ownership != .partial else { throw Failure.changed }
                if ownership == .owned, try !shouldRestore(record.target) {
                    if recover {
                        try recoverActive(reconciled, record: record, file: file, current: current,
                                          contents: contents, settings: settings, state: state, validate: {
                            if try shouldRestore(record.target) { throw Failure.changed }
                        })
                    }
                    return nil
                }
                result = try restore(record, current: current, contents: contents, settings: settings, state: state,
                                     preservingConnection: ownership == .detached)
            } else {
                try clearRecordWithMissingSettings(state, settings: settings)
                result = .detached(keptKeys: Self.evidence.map(\.rawValue))
            }
            if let leftover = reconciled.leftover { remove(leftover, in: settings) }
            return result
        }
    }

    /// Called only at launch for a verified, still-owned endpoint. Resolve a
    /// previous rename before starting another one. The two endpoints can be identical.
    private func recoverActive(_ reconciled: Reconciled, record: Record, file: Snapshot, current: Snapshot,
                               contents: ([String: Any], [String: Any]), settings: Directory, state: Directory,
                               validate: () throws -> Void) throws {
        var initial = file
        if reconciled.pending {
            try verify(current, in: settings)
            try validate()
            try writeRecord(record, in: state)
            if let leftover = reconciled.leftover { remove(leftover, in: settings) }
            guard let committed = try stateFile(state) else { throw Failure.invalidState }
            initial = committed
        }
        let target = record.target
        guard let digest = target.modelDigest else { return }
        var (document, env) = contents
        let protected = try record.protectedKeys(document: document, env: env)
        let owned = try Self.digestValue(env[Self.modelKey]) == digest
        // Retain the model actually in use, never one from a previous gateway's stash.
        // The top-level setting can be changed by /model without an env override.
        let initialize = owned && document["model"] == nil && !protected.contains("model")
        let next = Record(target: Target(reference: target.reference, applied: target.applied,
                                         initialDigest: initialize ? digest : nil, protected: protected),
                          previous: record.previous, stash: record.stash)
        guard owned else {
            // The user replaced or deleted the forced model. Retire its fingerprint
            // without even reformatting settings.
            try beforeCompare()
            try verify(current, in: settings)
            try validate()
            try writeRecord(next, in: state)
            return
        }
        guard let value = env[Self.modelKey] as? String, !value.isEmpty else { throw Failure.invalidState }
        if initialize { document["model"] = value }
        env[Self.modelKey] = nil
        document["env"] = env
        let before = target.applied.filter { $0.key != Key.apiKey.rawValue }
        try commit(next, document: document, previous: record, before: before, current: current,
                   initial: initial, state: state, settings: settings, validate: validate)
    }

    @discardableResult
    private func restore(_ record: Record, current: Snapshot, contents: ([String: Any], [String: Any]),
                         settings: Directory, state: Directory, preservingConnection: Bool) throws -> Restoration {
        let name = settingsURL.lastPathComponent
        var (document, env) = contents
        var kept: [String] = []
        var changed = false
        for key in Key.allCases {
            let name = key.rawValue
            if (preservingConnection && Self.evidence.contains(key)) || (key == .apiKey && env[name] != nil) {
                kept.append(name)
            } else if try Self.digestValue(record.previous[name]) != record.target.applied[name] {
                env[name] = record.previous[name]
                changed = true
            }
        }

        let protected = try record.protectedKeys(document: document, env: env)
        if let digest = record.target.initialDigest {
            if try Self.digestValue(document["model"]) == digest {
                document["model"] = nil
                changed = true
            } else if record.stash[.setting("model")] == nil {
                kept.append("model")
            }
        }
        if let digest = record.target.modelDigest {
            if try Self.digestValue(env[Self.modelKey]) == digest {
                env[Self.modelKey] = nil
                changed = true
            } else if env[Self.modelKey] != nil && record.stash[.env(Self.modelKey)] == nil {
                kept.append(Self.modelKey)
            }
        }
        // A stashed setting was removed on activation. Preserve any replacement.
        for key in record.stash.keys {
            let original = record.stash[key]
            let currentValue = key.value(in: document, env: env)
            if currentValue == nil && protected.contains(key.name) {
                kept.append(key.name)
            } else if currentValue == nil {
                key.set(original, in: &document, env: &env)
                changed = true
            } else if try Self.digestValue(currentValue) != Self.digestValue(original) {
                kept.append(key.name)
            }
        }
        document["env"] = env
        let temp = try changed ? settings.stage(Self.encodeSettings(document), mode: current.mode & ~0o077) : nil
        defer { if let temp { settings.discard(temp) } }
        try beforeCompare()
        try verify(current, in: settings)
        if let temp { try settings.publish(temp, as: name) }
        try settings.sync()
        try clearRecord(state)
        return preservingConnection ? .detached(keptKeys: kept) : .restored(keptKeys: kept)
    }

    private enum Ownership { case owned, partial, detached }

    private struct Target {
        let reference: Reference
        let applied: [String: String]
        let modelDigest: String?  // v3 only, env.ANTHROPIC_MODEL
        let initialDigest: String?  // v4 only, top-level model
        let protected: Set<String>
        var needsV4: Bool { initialDigest != nil || !protected.isEmpty }

        var fields: [String: Any] {
            var result: [String: Any] = ["account": reference.account.rawValue, "account_instance_uuid": reference.accountInstanceUUID.uuidString,
             "plugin_id": reference.pluginID, "token_version": reference.tokenVersion, "applied": applied]
            result["model_digest"] = modelDigest
            result["initial_model_digest"] = initialDigest
            if !protected.isEmpty { result["preserve_absence"] = protected.sorted() }
            return result
        }

        init(reference: Reference, applied: [String: String], modelDigest: String? = nil,
             initialDigest: String? = nil, protected: Set<String> = []) {
            self.initialDigest = initialDigest
            self.protected = protected
            self.modelDigest = modelDigest
            self.reference = reference
            self.applied = applied
        }

        init(_ fields: [String: Any]) throws {
            guard let account = (fields["account"] as? String).flatMap(AccountID.init),
                  let instance = (fields["account_instance_uuid"] as? String).flatMap(UUID.init(uuidString:)),
                  let plugin = fields["plugin_id"] as? String, PluginRules.validID(plugin),
                  let tokenVersion = fields["token_version"].flatMap({ SendableJSON($0).uint64 }), tokenVersion > 0,
                  let applied = fields["applied"] as? [String: String],
                  Set(applied.keys) == Set(Key.allCases.map(\.rawValue)),
                  validDigests(applied),
                  applied[Key.apiKey.rawValue] == absentDigest else { throw Failure.invalidState }
            let model = fields["model_digest"] as? String
            if fields["model_digest"] != nil {
                guard let model, validDigests(["model": model]), model != absentDigest else { throw Failure.invalidState }
            }
            let initial = fields["initial_model_digest"] as? String
            if fields["initial_model_digest"] != nil {
                guard let initial, validDigests(["model": initial]), initial != absentDigest else { throw Failure.invalidState }
            }
            var protected = Set<String>()
            if let raw = fields["preserve_absence"] {
                guard let keys = raw as? [String], !keys.isEmpty, Set(keys).count == keys.count,
                      Set(keys).isSubset(of: ["model", PluginHostActivation.modelKey]) else { throw Failure.invalidState }
                protected = Set(keys)
            }
            guard model == nil || (initial == nil && protected.isEmpty) else { throw Failure.invalidState }
            self.init(reference: Reference(account: account, accountInstanceUUID: instance, pluginID: plugin,
                                           tokenVersion: tokenVersion), applied: applied, modelDigest: model,
                      initialDigest: initial, protected: protected)
        }

        func ownership(of env: [String: Any]) throws -> Ownership {
            switch try evidence.filter({ try digestValue(env[$0.rawValue]) == applied[$0.rawValue] }).count {
            case 2: return .owned
            case 1: return .partial
            default: return .detached
            }
        }

        func matches(_ lookup: (Reference) throws -> Endpoint?) throws -> Bool {
            guard let endpoint = try lookup(reference) else { return false }
            return try matches(endpoint)
        }

        func matches(_ endpoint: Endpoint) throws -> Bool {
            return try digestValue(endpoint.baseURL) == applied[Key.baseURL.rawValue]
                && digestValue(endpoint.token) == applied[Key.authToken.rawValue]
        }
    }

    /// Original values of the model settings a `use` removed, as the JSON it read. A setting that
    /// was absent is not listed: restoring it means leaving it absent.
    private struct Stash {
        private var env: [String: Any] = [:]
        private var settings: [String: Any] = [:]

        var isEmpty: Bool { env.isEmpty && settings.isEmpty }
        var count: Int { env.count + settings.count }
        var keys: [StashKey] { StashKey.present(in: settings, env: env) }
        var fields: [String: Any] { ["env": env, "settings": settings] }

        subscript(key: StashKey) -> Any? {
            get { key.value(in: settings, env: env) }
            set { key.set(newValue, in: &settings, env: &env) }
        }

        init() {}

        init(_ raw: Any?) throws {
            guard let fields = raw as? [String: Any], Set(fields.keys) == ["env", "settings"],
                  let env = fields["env"] as? [String: Any], env.keys.allSatisfy(StashKey.isEnvName),
                  let settings = fields["settings"] as? [String: Any],
                  settings.keys.allSatisfy(StashKey.isSettingName),
                  env.count + settings.count <= StashKey.countLimit else { throw Failure.invalidState }
            self.env = env
            self.settings = settings
        }
    }

    private struct Record {
        let target: Target
        let previous: [String: Any]
        let stash: Stash

        /// An observed replacement of a stashed value belongs to the user.
        /// Remember that even if they subsequently remove it.
        func protectedKeys(document: [String: Any], env: [String: Any]) throws -> Set<String> {
            var keys = target.protected
            if stash[.env(modelKey)] != nil {
                if let digest = target.modelDigest {
                    if try digestValue(env[modelKey]) != digest { keys.insert(modelKey) }
                } else if env[modelKey] != nil { keys.insert(modelKey) }
            }
            if stash[.setting("model")] != nil, target.initialDigest != nil || document["model"] != nil,
               try digestValue(document["model"]) != target.initialDigest { keys.insert("model") }
            return keys
        }
    }

    /// `fallback` is the whole earlier record: a switch can take a new `previous` snapshot, and the
    /// earlier target must keep its own. Older files without `fallback_previous` share the top-level one.
    /// `fallback_stash` is always written with version 2: sharing the top-level stash would restore
    /// settings that an interrupted first stash never removed.
    /// `before` holds digests of what the settings contained just before the write. `previous` can
    /// differ from that, because keys that still held the earlier applied value inherit its original.
    /// `staged_name` is the staged settings file in the settings directory. Only the rename removes it
    /// while the record is pending, so a file still there with the same inode shows the rename never ran.
    private struct Pending {
        let file: Identity
        let staged: String
        let fallback: Record?
        let before: [String: String]

        func fields(version2: Bool) -> [String: Any] {
            var fields: [String: Any] = ["device": file.device, "inode": file.inode, "staged_name": staged, "before": before]
            fields["fallback"] = fallback?.target.fields
            fields["fallback_previous"] = fallback.map { PluginHostActivation.encodePrevious($0.previous) }
            if version2 { fields["fallback_stash"] = fallback?.stash.fields }
            return fields
        }
    }

    /// A record with any interrupted write reconciled in memory.
    private struct Reconciled {
        var record: Record?
        /// Whether the state file still holds the interrupted write.
        var pending = false
        /// The staged settings file that write left behind, removed once the state no longer names it.
        var leftover: Directory.Staged?
    }

    private func readRecord(_ directory: Directory?) throws -> Record? {
        guard let directory else { return nil }
        let reconciled = try reconcile(file: stateFile(directory))
        if reconciled.pending {
            if let record = reconciled.record { try writeRecord(record, in: directory) }
            else { try clearRecord(directory) }
            if let leftover = reconciled.leftover { try remove(leftover, in: settingsDirectory(create: false)) }
        }
        return reconciled.record
    }

    /// Only the file the pending record named, in case another took its name since.
    private func remove(_ leftover: Directory.Staged, in settings: Directory?) {
        guard let settings, (try? settings.identity(of: leftover.name, stat: statEntry)) == .present(leftover.identity) else { return }
        settings.discard(leftover)
        try? settings.sync()
    }

    /// Leaves the state file as it is.
    private func reconcile(file: Snapshot?) throws -> Reconciled {
        guard let file else { return Reconciled() }
        guard let fields = try? Self.object(file.data),
              let version = fields["version"].flatMap({ SendableJSON($0).uint64 }), (1...4).contains(version),
              fields["settings_path"] as? String == settingsURL.path else { throw Failure.invalidState }
        // Version 1 predates stashing. A stash in it is refused rather than dropped.
        func stash(_ raw: Any?) throws -> Stash {
            guard version >= 2 else {
                if raw != nil { throw Failure.invalidState }
                return Stash()
            }
            return try Stash(raw)
        }
        let target = try Target(fields)
        guard (version == 3) == (target.modelDigest != nil), version == 4 || !target.needsV4 else { throw Failure.invalidState }
        let previous = try Self.decodePrevious(fields["previous"])
        let record = Record(target: target, previous: previous, stash: try stash(fields["stash"]))
        guard let raw = fields["pending"] else {
            guard version != 4 || target.needsV4 else { throw Failure.invalidState }
            return Reconciled(record: record)
        }
        // Version 2 writes `fallback_stash` exactly when there is a fallback; version 1 never does.
        guard let fields = raw as? [String: Any], let device = fields["device"] as? Int32,
              let inode = fields["inode"] as? UInt64,
              fields["fallback"] == nil || fields["fallback"] is [String: Any],
              fields["fallback_previous"] == nil || fields["fallback"] != nil,
              version >= 2 ? (fields["fallback_stash"] != nil) == (fields["fallback"] != nil) : fields["fallback_stash"] == nil
        else { throw Failure.invalidState }
        let fallback = try (fields["fallback"] as? [String: Any]).map(Target.init)
        guard (version == 4) == (target.needsV4 || fallback?.needsV4 == true) else { throw Failure.invalidState }
        let fallbackPrevious = try fields["fallback_previous"].map(Self.decodePrevious) ?? previous
        let fallbackStash = try fields["fallback_stash"].map { try Stash($0) } ?? Stash()
        let before = try fields["before"].map { raw -> [String: String] in
            guard let before = raw as? [String: String], Set(before.keys) == Set(Self.evidence.map(\.rawValue)),
                  Self.validDigests(before) else { throw Failure.invalidState }
            return before
        }
        // Older pending records have no staged name.
        let stagedName = try fields["staged_name"].map { raw -> String in
            guard let name = raw as? String, Self.isStagedName(name) else { throw Failure.invalidState }
            return name
        }
        let identity = Identity(device: device, inode: inode)
        let settings = try settingsDirectory(create: false)
        let current = try settings?.read(settingsURL.lastPathComponent, limit: Self.settingsLimit)
        let (_, env) = try Self.settings(current)
        var staged: Directory.Staged?
        let installed: Bool
        if current?.fingerprint.identity == identity {
            installed = true
        } else if let stagedName, let settings {
            // Only the rename consumes the staged file: `use` removes it after putting the state back.
            // Anything that can't confirm either case leaves the pending record for a later attempt.
            switch try settings.identity(of: stagedName, stat: statEntry) {
            case .absent:
                installed = true
            case .present(identity):
                installed = false
                staged = Directory.Staged(name: stagedName, identity: identity)
            case .present:
                throw Failure.invalidState
            }
        } else {
            // A key shows the rename happened, even after an editor replaced the file, when it now holds
            // the target value and held something else before the write. Older states compare the fallback.
            installed = try Self.evidence.contains { key in
                let name = key.rawValue
                let prior = before.map { $0[name] } ?? fallback?.applied[name]
                return try target.applied[name] != prior && Self.digestValue(env[name]) == target.applied[name]
            }
        }
        let reconciled = installed ? record : fallback.map { Record(target: $0, previous: fallbackPrevious, stash: fallbackStash) }
        return Reconciled(record: reconciled, pending: true, leftover: staged)
    }

    /// The name `Directory.stage` gives a staged file, so it can only refer to a file in the settings directory.
    private static func isStagedName(_ name: String) -> Bool {
        name.utf8.allSatisfy { $0 < 0x80 } && name.range(
            of: #"^\.host-activation-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\.tmp\z"#,
            options: .regularExpression) != nil
    }

    /// Without anything stashed the record keeps the version 1 layout, which earlier releases read.
    private func writeRecord(_ record: Record, in directory: Directory, pending: Pending? = nil) throws {
        let version4 = record.target.needsV4 || pending?.fallback?.target.needsV4 == true
        let version2 = version4 || record.target.modelDigest != nil || !record.stash.isEmpty
            || pending?.fallback?.stash.isEmpty == false || pending?.fallback?.target.modelDigest != nil
        var fields = record.target.fields
        fields["version"] = version4 ? 4 : (record.target.modelDigest != nil ? 3 : (version2 ? 2 : 1))
        fields["settings_path"] = settingsURL.path
        fields["previous"] = Self.encodePrevious(record.previous)
        if version2 { fields["stash"] = record.stash.fields }
        fields["pending"] = pending?.fields(version2: version2)
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        guard data.count <= Self.stateLimit else { throw Failure.invalidState }
        try publishState(data, in: directory)
    }

    private func publishState(_ data: Data, in directory: Directory) throws {
        let temp = try directory.stage(data, mode: 0o600)
        defer { directory.discard(temp) }
        try directory.publish(temp, as: paths.pluginHostActivationFile.lastPathComponent)
        try directory.sync()
    }

    private func stateFile(_ directory: Directory) throws -> Snapshot? {
        do {
            return try directory.read(paths.pluginHostActivationFile.lastPathComponent, limit: Self.stateLimit, privateFile: true)
        } catch { throw Failure.invalidState }
    }

    /// Every key is listed with `present`, so an absent original is restored by removing the key.
    private static func encodePrevious(_ previous: [String: Any]) -> [String: [String: Any]] {
        Dictionary(uniqueKeysWithValues: Key.allCases.map { key -> (String, [String: Any]) in
            let name = key.rawValue
            if let value = previous[name] { return (name, ["present": true, "value": value]) }
            return (name, ["present": false])
        })
    }

    private static func decodePrevious(_ raw: Any?) throws -> [String: Any] {
        guard let saved = raw as? [String: [String: Any]],
              Set(saved.keys) == Set(Key.allCases.map(\.rawValue)) else { throw Failure.invalidState }
        var previous: [String: Any] = [:]
        for (key, entry) in saved {
            guard let present = entry["present"].flatMap({ SendableJSON($0).bool }),
                  present == (entry["value"] != nil) else { throw Failure.invalidState }
            previous[key] = entry["value"]
        }
        return previous
    }

    /// Keys whose digests can show that a settings rename took effect.
    private static let evidence: [Key] = [.baseURL, .authToken]

    private static func validDigests(_ digests: [String: String]) -> Bool {
        digests.values.allSatisfy { $0.hasPrefix("sha256:") && PluginRules.validDigest(String($0.dropFirst(7))) }
    }

    private func clearRecordWithMissingSettings(_ state: Directory, settings: Directory?) throws {
        // An editor can restore the recorded connection while we are examining the stale record.
        try beforeCompare()
        if let settings { try verify(nil, in: settings) }
        else if try settingsDirectory(create: false) != nil { throw Failure.changed }
        try clearRecord(state)
    }

    private func clearRecord(_ directory: Directory) throws {
        guard unlinkat(directory.fd, paths.pluginHostActivationFile.lastPathComponent, 0) == 0 || errno == ENOENT
        else { throw Failure.io }
        try directory.sync()
    }

    private func verify(_ snapshot: Snapshot?, in directory: Directory) throws {
        guard try directory.read(settingsURL.lastPathComponent, limit: Self.settingsLimit)?.fingerprint == snapshot?.fingerprint,
              directory.isInPlace(settingsURL.deletingLastPathComponent().path) else { throw Failure.changed }
    }

    private func withLock<T>(create: Bool, nonblocking: Bool = false, newIntent: Bool = false, _ operation: (Directory?) throws -> T) throws -> T {
        guard settingsAccessAllowed else {
            if create { throw Failure.unsafeSettings }
            return try operation(nil)
        }
        if let refusal = DataLayout.check(paths.root) { throw refusal }
        if create, !FileManager.default.fileExists(atPath: DataLayout.marker(in: paths.root).path) {
            throw DataLayout.Refusal.unmarked(root: paths.root.path)
        }
        guard let root = try Directory.open(paths.root.path) else {
            if create { throw Failure.io }
            return try operation(nil)
        }
        guard let secrets = try root.child(paths.secretsDir.lastPathComponent, create: create, privateDirectory: true),
              let directory = try secrets.child(paths.pluginHostActivationDir.lastPathComponent, create: create,
                                                privateDirectory: true)
        else { return try operation(nil) }
        let lock = openat(directory.fd, Self.lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure.invalidState }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1 else { throw Failure.invalidState }
        try Self.lockExclusive(lock, nonblocking: nonblocking)
        var current = stat()
        guard fstatat(directory.fd, Self.lockName, &current, AT_SYMLINK_NOFOLLOW) == 0,
              Identity(current) == Identity(info), directory.isInPlace(paths.pluginHostActivationDir.path)
        else { throw Failure.invalidState }
        // An offline unuse may find no state file. Still invalidate a test in a different process.
        if newIntent {
            var nonce = UUID().uuid
            guard withUnsafeBytes(of: &nonce, { pwrite(lock, $0.baseAddress, $0.count, 0) }) == 16 else { throw Failure.io }
        }
        return try operation(directory)
    }

    private static func lockExclusive(_ fd: Int32, nonblocking: Bool = false) throws {
        while flock(fd, nonblocking ? LOCK_EX | LOCK_NB : LOCK_EX) != 0 {
            if nonblocking && errno == EWOULDBLOCK { throw Failure.busy }
            guard errno == EINTR else { throw Failure.io }
        }
    }

    private func settingsDirectory(create: Bool) throws -> Directory? {
        let parent = settingsURL.deletingLastPathComponent()
        guard let home = try Directory.open(parent.deletingLastPathComponent().path) else { throw Failure.unsafeSettings }
        do { return try home.child(parent.lastPathComponent, create: create, privateDirectory: false) }
        catch { throw Failure.unsafeSettings }
    }

    private static func settings(_ snapshot: Snapshot?) throws -> ([String: Any], [String: Any]) {
        guard let snapshot else { return ([:], [:]) }
        guard let document = try? object(snapshot.data) else { throw Failure.unsafeSettings }
        guard let raw = document["env"] else { return (document, [:]) }
        guard let env = raw as? [String: Any] else { throw Failure.unsafeSettings }
        return (document, env)
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        // Foundation accepts trailing commas. Reject those and comments without rejecting
        // valid numbers, nulls or unrelated nested settings.
        guard String(data: data, encoding: .utf8) != nil else { throw Failure.unsafeSettings }
        var quoted = false
        var escaped = false
        var comma = false
        for byte in data {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
                continue
            }
            switch byte {
            case 9, 10, 13, 32: continue
            case 34: quoted = true
            case 47: throw Failure.unsafeSettings
            case 93, 125: if comma { throw Failure.unsafeSettings }
            default: break
            }
            comma = byte == 44
        }
        let parsed = try JSONSerialization.jsonObject(with: data)
        guard !mergesKeys(parsed), let result = parsed as? [String: Any] else { throw Failure.unsafeSettings }
        return result
    }

    /// Foundation keeps keys such as `K` and U+212A KELVIN SIGN apart, but a Swift dictionary treats
    /// canonically equivalent keys as one and would silently drop a value.
    private static func mergesKeys(_ value: Any) -> Bool {
        if let object = value as? NSDictionary {
            return (object as? [String: Any])?.count != object.count || object.allValues.contains(where: mergesKeys)
        }
        if let array = value as? NSArray { return array.contains(where: mergesKeys) }
        return false
    }

    private static func truthy(_ value: Any?) -> Bool {
        switch value {
        case let string as String:
            return !["", "0", "false", "no", "off"].contains(string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        case let number as NSNumber: return number.doubleValue != 0
        case nil, is NSNull: return false
        default: return true
        }
    }

    /// `scheme://host[:port]` of an HTTP(S) loopback address, without credentials, path, query or fragment.
    static func loopback(_ value: String) -> String? {
        guard let address = URLComponents(string: value.trimmingCharacters(in: .whitespaces)),
              let scheme = address.scheme?.lowercased(), ["http", "https"].contains(scheme),
              var host = address.host?.lowercased() else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard ["127.0.0.1", "::1", "localhost"].contains(host) else { return nil }
        let shown = host == "::1" ? "[::1]" : host
        return "\(scheme)://\(shown)" + (address.port.map { ":\($0)" } ?? "")
    }

    private static func requireCompatible(_ document: [String: Any], env: [String: Any]) throws {
        if document["apiKeyHelper"] != nil { throw Failure.conflict("apiKeyHelper") }
        for name in ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX"] where truthy(env[name]) {
            throw Failure.conflict(name)
        }
    }

    private static func encodeSettings(_ document: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0a)
        guard data.count <= settingsLimit else { throw Failure.unsafeSettings }
        return data
    }

    private static func digestValue(_ value: Any?) throws -> String {
        guard let value else { return absentDigest }
        return digest(try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]))
    }

    private static func digest(_ data: Data) -> String {
        "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private enum Entry: Equatable {
        case present(Identity), absent
    }

    fileprivate struct Identity: Equatable {
        let device: Int32
        let inode: UInt64

        init(device: Int32, inode: UInt64) {
            self.device = device
            self.inode = inode
        }

        init(_ info: stat) { self.init(device: info.st_dev, inode: info.st_ino) }
    }

    fileprivate struct Snapshot {
        struct Fingerprint: Equatable {
            let identity: Identity
            let size: off_t
            let seconds: Int
            let nanoseconds: Int
            let mode: mode_t
            let digest: String
        }

        let data: Data
        let fingerprint: Fingerprint
        var mode: mode_t { fingerprint.mode }
    }

    private final class Directory {
        struct Staged {
            let name: String
            let identity: Identity
        }

        let fd: Int32
        private init(_ fd: Int32) { self.fd = fd }
        deinit { close(fd) }

        static func open(_ path: String) throws -> Directory? {
            try checked(openat(AT_FDCWD, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), privateDirectory: false)
        }

        func child(_ name: String, create: Bool, privateDirectory: Bool) throws -> Directory? {
            if create {
                if mkdirat(fd, name, 0o700) == 0 { try sync() }
                else if errno != EEXIST { throw Failure.io }
            }
            return try Self.checked(openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC),
                                    privateDirectory: privateDirectory)
        }

        private static func checked(_ fd: Int32, privateDirectory: Bool) throws -> Directory? {
            if fd < 0, errno == ENOENT { return nil }
            guard fd >= 0 else { throw Failure.io }
            let directory = Directory(fd)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(),
                  !privateDirectory || info.st_mode & 0o7777 == 0o700 else { throw Failure.io }
            return directory
        }

        func isInPlace(_ path: String) -> Bool {
            var found = stat()
            var opened = stat()
            return lstat(path, &found) == 0 && fstat(fd, &opened) == 0 && Identity(found) == Identity(opened)
        }

        func read(_ name: String, limit: Int, privateFile: Bool = false) throws -> Snapshot? {
            var observed = stat()
            guard fstatat(fd, name, &observed, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw Failure.unsafeSettings
            }
            func valid(_ info: stat) -> Bool {
                info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && (0...Int64(limit)).contains(info.st_size)
                    && (!privateFile || (info.st_mode & 0o7777 == 0o600 && info.st_nlink == 1))
            }
            guard valid(observed) else { throw Failure.unsafeSettings }
            let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else {
                if errno == ENOENT { throw Failure.changed }
                throw Failure.unsafeSettings
            }
            defer { close(file) }
            var opened = stat()
            guard fstat(file, &opened) == 0, valid(opened) else { throw Failure.unsafeSettings }
            guard Identity(observed) == Identity(opened) else { throw Failure.changed }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = Darwin.read(file, &buffer, min(buffer.count, limit + 1 - data.count))
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw Failure.unsafeSettings }
                if count == 0 { break }
                data.append(contentsOf: buffer.prefix(count))
                guard data.count <= limit else { throw Failure.unsafeSettings }
            }
            guard data.count == opened.st_size else { throw Failure.changed }
            let stamp = opened.st_ctimespec
            return Snapshot(data: data, fingerprint: .init(identity: Identity(opened), size: opened.st_size,
                                                           seconds: stamp.tv_sec, nanoseconds: stamp.tv_nsec,
                                                           mode: opened.st_mode & 0o7777, digest: digest(data)))
        }

        func stage(_ data: Data, mode: mode_t) throws -> Staged {
            let name = ".host-activation-\(UUID().uuidString).tmp"
            let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw Failure.io }
            do {
                defer { close(file) }
                try data.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    var written = 0
                    while written < bytes.count {
                        let count = write(file, base + written, bytes.count - written)
                        if count < 0 && errno == EINTR { continue }
                        guard count > 0 else { throw Failure.io }
                        written += count
                    }
                }
                var info = stat()
                guard fchmod(file, mode) == 0, fsync(file) == 0, fstat(file, &info) == 0 else { throw Failure.io }
                return Staged(name: name, identity: Identity(info))
            } catch {
                unlinkat(fd, name, 0)
                throw error
            }
        }

        func discard(_ temp: Staged) { unlinkat(fd, temp.name, 0) }

        /// Without following a symbolic link. Errors other than a missing entry are thrown.
        func identity(of name: String, stat entry: StatEntry) throws -> Entry {
            var info = stat()
            if entry(fd, name, &info) == 0 { return .present(Identity(info)) }
            guard errno == ENOENT else { throw Failure.io }
            return .absent
        }

        func publish(_ temp: Staged, as name: String, exclusively: Bool = false) throws {
            let result = exclusively
                ? renameatx_np(fd, temp.name, fd, name, UInt32(RENAME_EXCL))
                : renameat(fd, temp.name, fd, name)
            if exclusively, result != 0, errno == EEXIST { throw Failure.changed }
            guard result == 0 else { throw Failure.io }
        }

        func sync() throws {
            guard fsync(fd) == 0 else { throw Failure.io }
        }
    }
}
