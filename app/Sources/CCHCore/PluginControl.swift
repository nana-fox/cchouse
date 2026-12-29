import Foundation

public struct PluginAccountSelection: Equatable, Sendable {
    public let accountFlag: String?
    public let envAccount: String?

    public init(accountFlag: String? = nil, envAccount: String? = nil) {
        self.accountFlag = accountFlag
        self.envAccount = envAccount
    }

    public func resolve(accounts: [AccountID], defaultAccount: AccountID?) throws -> AccountID {
        if let explicit = accountFlag ?? envAccount {
            guard let id = AccountID(explicit), accounts.contains(id) else { throw PluginControlError.notFound }
            return id
        }
        if let defaultAccount, accounts.contains(defaultAccount) { return defaultAccount }
        guard let first = accounts.first else { throw PluginControlError.notFound }
        guard accounts.count == 1 else { throw PluginControlError.accountAmbiguous }
        return first
    }
}

public enum PluginControlError: String, Error, Sendable {
    case pluginNotFound = "plugin_not_found"
    case invalid = "plugin_invalid"
    case libraryBusy = "plugin_busy"
    case unsupported = "plugin_unsupported"
    case notAllowed = "plugin_not_allowed"
    case testFailed = "plugin_test_failed"
    case cancelled = "plugin_cancelled"
    case hostInterfaceUnavailable = "plugin_host_interface_unavailable"
    case settingsUnreadable = "plugin_settings_unreadable"
    case portInUse = "port_in_use"
    case accountAmbiguous = "account_ambiguous"
    case notFound = "not_found"
    case busy, timeout
    case writeFailed = "state_write_failed"
}

public enum PluginPhase: String, Codable, Equatable, Sendable {
    case removing
    case settingsUnreadable = "settings_unreadable"
    case notAllowed = "not_allowed"
    case paused, stopped
    case waitingVM = "waiting_vm"
    case starting
    case restartRequired = "restart_required"
    case storeUnavailable = "store_unavailable"
    case unsupported
    case portInUse = "port_in_use"
    case failed, unavailable, running
}

public enum HostOwnership: String, Codable, Sendable {
    case unconfigured, verified, partial, drifted, missing, unknown
    case restorePending = "restore_pending"

    public func status(_ runtime: PluginRuntimeAvailability) -> String? {
        switch self {
        case .unconfigured: return nil
        case .verified: return "本机已配置 · " + runtime.status
        case .partial: return "本机设置部分变更，请核对"
        case .drifted, .missing: return "本机设置已更改 · 有还原记录"
        case .unknown: return "接入待核对"
        case .restorePending: return "原设置待恢复"
        }
    }
}

public enum PluginRuntimeAvailability: String, Codable, Sendable {
    case stopped, starting, stopping, paused, failed, unavailable, forwarding
    case portInUse = "port_in_use"

    fileprivate var status: String {
        switch self {
        case .stopped: return "环境已关机，服务不可用"
        case .starting: return "正在启动，服务不可用"
        case .stopping: return "正在停止，服务不可用"
        case .paused: return "已暂停，服务不可用"
        case .portInUse: return "端口被占用，服务不可用"
        case .failed: return "启动失败，服务不可用"
        case .unavailable: return "服务不可用"
        case .forwarding: return "服务可用"
        }
    }
}

public struct PluginAccountSummary: Codable, Equatable, Sendable {
    public let account: AccountID
    public let enabled: Bool
    public let state: PluginPhase
    public let active: Bool
    public let ownership: HostOwnership?
    public let runtimeAvailability: PluginRuntimeAvailability?

    public init(account: AccountID, enabled: Bool, state: PluginPhase, active: Bool = false,
                ownership: HostOwnership? = nil, runtimeAvailability: PluginRuntimeAvailability? = nil) {
        self.account = account
        self.enabled = enabled
        self.state = state
        self.ownership = ownership
        self.runtimeAvailability = runtimeAvailability
        self.active = ownership == nil && runtimeAvailability == nil
            ? active : ownership == .verified && runtimeAvailability == .forwarding
    }

    private enum CodingKeys: String, CodingKey {
        case account, enabled, state, active, ownership
        case runtimeAvailability = "runtime_availability"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(account: try fields.decode(AccountID.self, forKey: .account),
                  enabled: try fields.decode(Bool.self, forKey: .enabled),
                  state: try fields.decode(PluginPhase.self, forKey: .state),
                  active: try fields.decodeIfPresent(Bool.self, forKey: .active) ?? false,
                  ownership: try fields.decodeIfPresent(HostOwnership.self, forKey: .ownership),
                  runtimeAvailability: try fields.decodeIfPresent(PluginRuntimeAvailability.self, forKey: .runtimeAvailability))
    }
}

public struct PluginSummary: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable { case official, local }
    public enum State: String, Codable, Sendable { case installed, removing }

    public let id: String
    public let name: String
    public let version: String
    public let source: Source
    public let state: State
    public let accounts: [PluginAccountSummary]

    public init(id: String, name: String, version: String, source: Source, state: State, accounts: [PluginAccountSummary]) {
        self.id = id
        self.name = name
        self.version = version
        self.source = source
        self.state = state
        self.accounts = accounts
    }
}
