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

public struct PluginAccountSummary: Codable, Equatable, Sendable {
    public let account: AccountID
    public let enabled: Bool
    public let state: PluginPhase
    public let active: Bool

    public init(account: AccountID, enabled: Bool, state: PluginPhase, active: Bool = false) {
        self.account = account
        self.enabled = enabled
        self.state = state
        self.active = active
    }

    private enum CodingKeys: String, CodingKey { case account, enabled, state, active }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(account: try fields.decode(AccountID.self, forKey: .account),
                  enabled: try fields.decode(Bool.self, forKey: .enabled),
                  state: try fields.decode(PluginPhase.self, forKey: .state),
                  active: try fields.decodeIfPresent(Bool.self, forKey: .active) ?? false)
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
