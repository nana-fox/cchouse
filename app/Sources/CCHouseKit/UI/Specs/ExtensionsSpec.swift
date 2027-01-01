import CCHCore
import Foundation

/// 「扩展管理…」 entry points (docs/ux/README.md §11.1): the cchouse menu, the status menu and the account
/// 「…」 menu all open the one global sheet, reachable with 0 accounts.
enum ExtensionsEntrySpec {
    static let title = "扩展管理…"

    /// Disabled only while another sheet is open.
    static func isEnabled(sheetOpen: Bool) -> Bool { !sheetOpen }
}

/// The 「扩展」 sheet's list (docs/ux/README.md §11.2): official index rows in index order, then installed
/// official extensions missing from this index result, then locally installed ones. One row per `id`.
struct ExtensionsSheetSpec: Equatable {
    static let title = "扩展"
    static let loading = "正在读取扩展列表…"
    static let libraryUnreadable = ExtensionsCardSpec.libraryUnreadable
    static let retry = "重试"
    static let updateRequired = "需要更新 cchouse"
    static let delisted = "已下架"
    static let removing = "正在移除…"
    static let indexUpdated = "扩展列表已更新"
    static let indexExpired = "扩展列表已过期"
    static let updateFailed = "更新失败，仍为旧版本"
    static let accountSettingsUnreadable = "此环境扩展设置无法读取"
    static let networkRequired = "需要独立网络"
    static let networkRequiredHelp = "此扩展需要独立网络"
    static let installedInAccount = "已装入此环境"

    struct AccountContext: Equatable {
        enum Access: Equatable {
            case allowed
            case unreadable
            case disallowed(String)
        }

        let name: String
        let access: Access
        let installedPluginIDs: Set<String>
    }

    enum Listing: Equatable {
        case loading
        /// One short reason; never a URL.
        case failed(String)
        case loaded([IndexItem])
    }

    struct IndexItem: Equatable {
        enum Block: Equatable { case updateRequired, unsupported(String) }

        let id: String
        let name: String
        let version: String
        let description: String?
        var block: Block? = nil
    }

    struct InstalledItem: Equatable {
        enum Removal: Equatable { case active, pendingAccounts([String]), pendingUninstall, pendingCleanup }

        let id: String
        let name: String
        let version: String
        let description: String?
        let local: Bool
        var removal: Removal?
    }

    enum Update: Equatable {
        case progress(String)
        case cancelling(waitingForTrial: Bool)
    }

    enum Action: Equatable {
        case install
        /// Disabled 「安装」 button with hover reason.
        case installDisabled(String)
        /// 已下载 / 总量 MB in the button's place.
        case installing(String)
        case remove
        /// Disabled 「移除」 button with hover reason.
        case removeDisabled(String)
        case removing
        case resumeRemoval
        case update
        case replaceLocal(install: Bool)
        case updateApplication(cached: Bool)
        case updating(Update)
        case updateRequired
        case unsupported
    }

    struct Row: Equatable {
        let id: String
        let name: String
        let detail: String
        var detailIsError: Bool = false
        /// 11pt `ink3` after the name, e.g. 已下架.
        let badge: String?
        let action: Action

        var isCancellingUpdate: Bool {
            if case .updating(.cancelling) = action { return true }
            return false
        }

        var actionTitle: String {
            switch action {
            case .install, .installDisabled: return "安装"
            case .installing(let progress): return progress
            case .remove, .removeDisabled: return "移除"
            case .removing: return ExtensionsSheetSpec.removing
            case .resumeRemoval: return "继续移除"
            case .update, .replaceLocal, .updateApplication: return "更新…"
            case .updating(.cancelling(let waitingForTrial)):
                return waitingForTrial ? "正在取消，等待环境结束检查…" : "正在取消…"
            case .updating(.progress(let progress)): return "正在更新 \(progress)"
            case .updateRequired: return "检查更新"
            case .unsupported: return ""
            }
        }

        var actionHelp: String? {
            switch action {
            case .installDisabled(let reason), .removeDisabled(let reason): return reason
            default: return nil
            }
        }

        var actionEnabled: Bool {
            switch action {
            case .install, .remove, .resumeRemoval, .update, .replaceLocal, .updateApplication, .updateRequired: true
            default: false
            }
        }
        var secondaryActionTitle: String? {
            switch action {
            case .replaceLocal(true): "安装"
            case .update, .replaceLocal(false), .updateApplication(true): "移除"
            default: nil
            }
        }
    }

    /// Account-mode subtitle (`安装到「<显示名称>」`); nil in 0-account global mode.
    var subtitle: String? = nil
    /// The line under the list header: loading or the failure reason (with 重试), else nothing.
    let status: String?
    let statusIsError: Bool
    let retry: Bool
    /// 无法读取已安装的扩展: no list, no 安装 / 移除.
    let libraryUnreadable: Bool
    let rows: [Row]

    /// Application rows represent listed apps and local records, including cached apps during an index failure.
    func showsApplications(installing: Bool = false, notice: String? = nil, afterRemoval: Bool = false) -> Bool {
        statusIsError || !rows.isEmpty || installing || notice != nil || (afterRemoval && status == Self.loading)
    }

    /// `library == nil` means 无法读取已安装的扩展. `installing` maps an id to its progress text.
    /// When `account` is non-nil, service rows project account-scoped install/remove state (rules 1–6).
    static func derive(listing: Listing, library: [InstalledItem]?, installing: [String: String] = [:],
                       removing: Set<String> = [], updateVersions: [String: String] = [:],
                       updating: [String: Update] = [:], account: AccountContext? = nil) -> Self {
        let subtitle = account.map { Self.subtitle(accountName: $0.name) }
        guard let library else {
            return .init(subtitle: subtitle, status: libraryUnreadable, statusIsError: true, retry: true, libraryUnreadable: true, rows: [])
        }
        var rows: [Row] = []
        var seen = Set<String>()
        let installedByID = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        func globalInstalledRow(_ item: InstalledItem, badge: String?, updateVersion: String? = nil) -> Row {
            let action: Action
            let version: String
            if item.removal == .active || removing.contains(item.id) {
                (action, version) = (.removing, item.version)
            } else if let removal = item.removal {
                let message = switch removal {
                case .pendingAccounts(let accounts):
                    "请先在「\(accounts.joined(separator: "」「"))」中退出 \(DesktopAppUX.name)"
                default: "移除未完成"
                }
                return Row(id: item.id, name: item.name, detail: message, badge: badge, action: .resumeRemoval)
            } else if let progress = updating[item.id] {
                (action, version) = (.updating(progress), updateVersion.map { "\(item.version) → \($0)" } ?? item.version)
            } else if let updateVersion {
                (action, version) = (item.local ? .replaceLocal(install: false) : .update, "\(item.version) → \(updateVersion)")
            } else {
                (action, version) = (.remove, item.version)
            }
            return Row(id: item.id, name: item.name, detail: detail(version, updateVersion == nil ? item.description : nil), badge: badge, action: action)
        }

        func accountRow(id: String, name: String, version: String, description: String?,
                        badge: String?, installed: InstalledItem?, updateVersion: String? = nil,
                        block: IndexItem.Block? = nil, account: AccountContext) -> Row {
            // Rule 1: library removing / active removal.
            if installed?.removal == .active || removing.contains(id) {
                return Row(id: id, name: name,
                           detail: detail(installed?.version ?? version, installed?.description ?? description),
                           badge: badge, action: .removing)
            }
            if let installed, let removal = installed.removal {
                let message = switch removal {
                case .pendingAccounts(let accounts):
                    "请先在「\(accounts.joined(separator: "」「"))」中退出 \(DesktopAppUX.name)"
                default: "移除未完成"
                }
                return Row(id: id, name: name, detail: message, badge: badge, action: .resumeRemoval)
            }
            if let installed, let progress = updating[id] {
                let shownVersion = updateVersion.map { "\(installed.version) → \($0)" } ?? installed.version
                return Row(id: id, name: name, detail: detail(shownVersion, nil),
                           badge: badge, action: .updating(progress))
            }
            if let progress = installing[id] {
                return Row(id: id, name: name, detail: detail(version, description),
                           badge: badge, action: .installing(progress))
            }
            if installed == nil, let block {
                let (action, detailText): (Action, String) = switch block {
                case .updateRequired: (.updateRequired, updateRequired)
                case .unsupported(let reason): (.unsupported, reason)
                }
                return Row(id: id, name: name, detail: detailText, badge: badge, action: action)
            }
            // Rule 2: account plugins.json unreadable.
            if account.access == .unreadable {
                return Row(id: id, name: name, detail: accountSettingsUnreadable, detailIsError: true,
                           badge: badge, action: .unsupported)
            }
            // Rule 3: account disallowed (offline / pending / hostDirect / boot override).
            if case .disallowed(let reason) = account.access {
                if let installed, account.installedPluginIDs.contains(id) {
                    return Row(id: id, name: name,
                               detail: detail(installed.version, networkRequired),
                               badge: badge, action: .removeDisabled(reason))
                }
                return Row(id: id, name: name,
                           detail: detail(installed?.version ?? version, networkRequired),
                           badge: badge, action: .installDisabled(reason))
            }
            let hasKey = account.installedPluginIDs.contains(id)
            if let installed, let updateVersion, hasKey || installed.local {
                return Row(id: id, name: name, detail: detail("\(installed.version) → \(updateVersion)", nil),
                           badge: badge, action: installed.local ? .replaceLocal(install: !hasKey) : .update)
            }
            // Rule 4: account already has a key (enabled true or false) and artifact is installed.
            if let installed, hasKey {
                return Row(id: id, name: name, detail: detail(installed.version, installed.description),
                           badge: badge, action: .remove)
            }
            // Rule 5: account has no key + cached locally.
            if let installed {
                return Row(id: id, name: name, detail: detail(installed.version, installed.description),
                           badge: badge, action: .install)
            }
            // Rule 6: account has no key + not cached locally.
            return Row(id: id, name: name, detail: detail(version, description), badge: badge, action: .install)
        }

        if case .loaded(let index) = listing {
            for entry in index where !seen.contains(entry.id) && installedByID[entry.id]?.local != true {
                seen.insert(entry.id)
                let installed = installedByID[entry.id]
                if let account {
                    rows.append(accountRow(id: entry.id, name: installed?.name ?? entry.name,
                                           version: entry.version, description: entry.description,
                                           badge: nil, installed: installed,
                                           updateVersion: installed.flatMap { updateVersions[$0.id] },
                                           block: entry.block, account: account))
                } else if let installed {
                    rows.append(globalInstalledRow(installed, badge: nil, updateVersion: updateVersions[installed.id]))
                } else if let progress = installing[entry.id] {
                    rows.append(Row(id: entry.id, name: entry.name, detail: detail(entry.version, entry.description),
                                    badge: nil, action: .installing(progress)))
                } else {
                    let (action, detailText): (Action, String) = switch entry.block {
                    case nil: (.install, detail(entry.version, entry.description))
                    case .updateRequired: (.updateRequired, updateRequired)
                    case .unsupported(let reason): (.unsupported, reason)
                    }
                    rows.append(Row(id: entry.id, name: entry.name, detail: detailText, badge: nil, action: action))
                }
            }
        }
        let indexKnown: Bool = { if case .loaded = listing { return true }; return false }()
        for item in library where !item.local && !seen.contains(item.id) {
            seen.insert(item.id)
            let badge = indexKnown ? delisted : nil
            if let account {
                rows.append(accountRow(id: item.id, name: item.name, version: item.version,
                                       description: item.description, badge: badge, installed: item,
                                       account: account))
            } else {
                rows.append(globalInstalledRow(item, badge: badge))
            }
        }
        for item in library where item.local && !seen.contains(item.id) {
            seen.insert(item.id)
            let version = indexKnown ? updateVersions[item.id] : nil
            if let account {
                rows.append(accountRow(id: item.id, name: item.name, version: item.version,
                                       description: item.description, badge: nil, installed: item,
                                       updateVersion: version, account: account))
            } else {
                rows.append(globalInstalledRow(item, badge: nil, updateVersion: version))
            }
        }

        switch listing {
        case .loading:
            return .init(subtitle: subtitle, status: loading, statusIsError: false, retry: false, libraryUnreadable: false, rows: rows)
        case .failed(let reason):
            return .init(subtitle: subtitle, status: reason, statusIsError: true, retry: true, libraryUnreadable: false, rows: rows)
        case .loaded:
            return .init(subtitle: subtitle, status: nil, statusIsError: false, retry: false, libraryUnreadable: false, rows: rows)
        }
    }

    static func detail(_ version: String, _ description: String?) -> String {
        guard let description, !description.isEmpty else { return "版本 \(version)" }
        return "版本 \(version) · \(description)"
    }

    /// Readable progress in the button's place: 已下载 / 总量 MB.
    static func progress(received: Int64, total: Int64) -> String {
        let megabyte = 1_000_000.0
        return String(format: "%.1f / %.1f MB", Double(max(0, min(received, total))) / megabyte, Double(total) / megabyte)
    }

    /// One short reason for a failed index read; never a URL or transport detail.
    static func failureReason(_ error: Error) -> String {
        switch error as? PluginStoreError {
        case .pluginInvalid?: return "签名无效"
        case .indexExpired?: return "列表已过期"
        case .indexRollback?: return "列表版本回退"
        case .indexStateCorrupt?: return "扩展列表状态损坏"
        case .settingsUnreadable?, .storeUnavailable?: return libraryUnreadable
        default: return "无法连接"
        }
    }

    static func subtitle(accountName: String) -> String { "安装到「\(accountName)」" }

    /// Removal confirmation (native alert, `.destructive`).
    static func removeTitle(_ name: String) -> String { "移除「\(name)」？" }
    static let removeMessage = "所有环境将停用此扩展，已有数据会保留。"
    static func accountRemoveTitle(account: String, name: String) -> String { "从「\(account)」移除「\(name)」？" }
    static let accountRemoveMessage = "此环境将停止并移除该扩展，其他环境不受影响。"
    static func updateTitle(_ name: String) -> String { "更新 \(name)？" }

    static func updateMessage(versions: String, running: Bool, replacingLocal: Bool) -> String {
        var message = "\(versions)\n已安装此服务的环境都会使用新版。"
        if running { message += "运行中的服务会重启，进行中的请求可能中断。" }
        message += "配置和本机接入设置会保留。"
        if replacingLocal { message += "\n扩展包内如有自定义改动，更新后将不再生效。" }
        return message
    }
}

/// Shared row geometry for 概览「扩展」card and 「扩展」sheet (docs/ux/README.md §11.2, §11.3).
enum ExtensionRowMetrics {
    static let iconSlot: CGFloat = 32
    static let iconTileRatio: CGFloat = 0.8125
    static let iconSpacing: CGFloat = 12
    static let textLeading: CGFloat = iconSlot + iconSpacing
    static let titleSpacing: CGFloat = 2
    static let detailSpacing: CGFloat = 8
    static let verticalPadding: CGFloat = 10

    /// Visible tile edge inside a square icon slot (`26pt` in 32pt slot; `39pt` in 48pt slot).
    static func tileSize(for slot: CGFloat) -> CGFloat {
        (slot * iconTileRatio).rounded()
    }

    /// Continuous corner radius snapped to 0.5pt (`6pt` for 26pt tile; `9pt` for 39pt tile).
    static func cornerRadius(forTile tile: CGFloat) -> CGFloat {
        ((tile * 0.225) * 2).rounded() / 2
    }
}

/// 概览「扩展」 card (docs/ux/README.md §11.3, docs/contracts/plugin.md §8.3).
enum ExtensionsCardSpec {
    static let title = "扩展"
    static let manageTitle = "管理…"
    static let libraryUnreadable = "无法读取已安装的扩展"
    static let settingsUnreadable = "扩展设置无法读取"

    /// The one red line of an unreadable card. A service page also gets here when only this account's settings fail.
    static func unreadableText(library: PluginLibrary?) -> String {
        library == nil ? libraryUnreadable : settingsUnreadable
    }

    enum Content: String {
        /// No extension installed: the overview is unchanged.
        case hidden
        /// The library cannot be read: one red line, no switches. Same for every account.
        case unreadable
        case rows
    }

    /// Returns the service entries visible on this account's overview card.
    /// Faults are never hidden: unreadable settings keep all library items visible so row 2 renders.
    static func visiblePlugins(in library: PluginLibrary, settings: AccountPluginSettings.ReadResult) -> [PluginLibrary.Entry] {
        switch settings {
        case .missing:
            return []
        case .unreadable:
            return library.plugins
        case .available(let config):
            return library.plugins.filter { config.plugins[$0.id] != nil }
        }
    }

    /// `library == nil` means 无法读取已安装的扩展.
    static func content(library: PluginLibrary?, settings: AccountPluginSettings.ReadResult) -> Content {
        guard let library else { return .unreadable }
        return visiblePlugins(in: library, settings: settings).isEmpty ? .hidden : .rows
    }

    /// Legacy count-based helper kept for matrix coverage of visible-row counts.
    static func content(installedCount: Int?) -> Content {
        guard let installedCount else { return .unreadable }
        return installedCount > 0 ? .rows : .hidden
    }
}

/// One 「账号 × 扩展」 row of the 概览 card, row by row as docs/contracts/plugin.md §8.3 (first match wins).
/// A network pause is never shown as the user turning the extension off.
struct PluginRowSpec: Equatable {
    /// What the projection in `AccountPlugins` reports, plus the account context the card needs for wording.
    struct Facts: Equatable {
        var phase: PluginPhase
        /// The 「当前意图」 as projected (false for rows 2–4).
        var enabled: Bool
        var toggleAllowed: Bool
        /// Row 5: the account holds the extension start ban (online export).
        var exportBanned = false
        /// Row 6: the overview's shared operation-gate reason.
        var gateReason: String? = nil
        /// Row 4 vs 3: 本机网络 rather than offline / pending proxy.
        var hostDirect = false
        /// Rows 9 / 12 / 15 / 20 all project `starting`: the VM is still booting (9), guestd has not
        /// answered the capability probe or sync yet (12), the gateway is not armed (15), or other (20).
        var vmStarting = false
        var guestReady = false
        var connecting = false
        var port: UInt16? = nil
        var failureCode: String? = nil
        var hostEligible = false
        /// nil while the card is waiting for its read, including a bounded retry.
        var ownership: HostOwnership? = .unconfigured
        var runtimeAvailability: PluginRuntimeAvailability = .unavailable
        var hasRestoreRecord = false
        var otherActiveAccount: String? = nil
        var canAutoUpgrade = false
    }

    static let gateFallback = "环境操作进行中"

    struct HostCheckbox: Equatable {
        static let title = "接入本机 Claude Code"
        static let testNotice = "会发一条短消息，可能计费。"
        var actionTitle: String { !isOn && isEnabled ? "测试并接入本机 Claude Code" : Self.title }
        static let partialGuidance = "请在本机 Claude Code 设置中核对并修正连接地址和令牌。"
        static let interruptedUseGuidance = "上次接入中断，无法确定环境。请先核对本机 Claude Code 设置。确认无需保留后，在终端运行 cch plugin unuse。"

        struct InlineGuidance: Equatable {
            enum Action: String {
                case openSettings = "打开设置文件"
                case copyCommand = "复制命令"
            }

            let text: String
            let action: Action
            var actionTitle: String { action.rawValue }
        }

        let isOn: Bool
        var disabledReason: String? = nil
        var otherAccountLabel: String? = nil
        var status: String? = nil
        var recovery: Recovery? = nil
        var guidance: InlineGuidance? = nil

        enum Recovery: String {
            case disconnect = "断开接入"
            case check = "查看原因"
            case restore = "恢复原设置"
            case guide = "恢复指引"
            case retry = "重试"
        }

        static func status(_ ownership: HostOwnership, _ runtime: PluginRuntimeAvailability) -> String? {
            switch ownership {
            case .unconfigured: return nil
            case .partial, .drifted, .missing, .unknown, .restorePending: return "需要处理"
            case .verified: return runtime == .forwarding ? "已接入" : "暂不可用"
            }
        }

        var isEnabled: Bool { disabledReason == nil }
        var accessibilityLabel: String {
            [actionTitle, status, otherAccountLabel].compactMap { $0 }.joined(separator: "，")
        }
    }

    enum MenuItem: String {
        case copyAddress = "复制地址"
        case copyToken = "复制令牌"
    }

    /// 1…20, the contract row this state hit.
    let row: Int
    enum Remedy: String { case bind, restart, upgrade, retry }
    let remedy: Remedy?
    let state: String
    let text: String
    let red: Bool
    let help: String?
    let toggleOn: Bool
    let toggleEnabled: Bool
    /// `127.0.0.1:<port>` for the copy action when running.
    let address: String?
    let hostCheckbox: HostCheckbox?
    private let restoreRecord: Bool?
    var hasRestoreRecord: Bool { restoreRecord == true }
    let menu: [MenuItem]

    static func derive(_ f: Facts, name: String) -> Self {
        func row(_ n: Int, _ text: String, red: Bool = false, help: String? = nil, on: Bool, enabled: Bool,
                 address: String? = nil, remedy: Remedy? = nil) -> Self {
            let checkbox: HostCheckbox?
            let status = f.ownership.flatMap { HostCheckbox.status($0, f.runtimeAvailability) }
            if f.ownership == nil {
                let checking = "暂不可用"
                checkbox = on && f.hostEligible ? .init(isOn: false, disabledReason: checking, status: checking) : nil
            } else if f.ownership == .verified {
                checkbox = .init(isOn: true, status: status)
            } else if let status, f.hasRestoreRecord || f.hostEligible {
                let recovery: HostCheckbox.Recovery = switch f.ownership {
                case .partial: .check
                case .unknown: .retry
                case .restorePending: f.hasRestoreRecord ? .restore : .guide
                default: f.hasRestoreRecord ? .disconnect : .retry
                }
                let guidance: HostCheckbox.InlineGuidance? = switch recovery {
                case .check:
                    .init(text: HostCheckbox.partialGuidance, action: .openSettings)
                case .guide:
                    .init(text: HostCheckbox.interruptedUseGuidance, action: .copyCommand)
                case .disconnect, .restore, .retry:
                    nil
                }
                checkbox = .init(isOn: false, disabledReason: status, status: status, recovery: recovery, guidance: guidance)
            } else if !f.hostEligible || !on {
                checkbox = nil
            } else if enabled && f.phase == .waitingVM {
                checkbox = .init(isOn: false, disabledReason: "请先打开环境", status: "请先打开环境")
            } else if !enabled {
                checkbox = .init(isOn: false, disabledReason: help ?? text, status: "暂不可用")
            } else {
                checkbox = .init(isOn: false, otherAccountLabel: f.otherActiveAccount.map { "已接入「\($0)」" })
            }
            return .init(row: n, remedy: remedy, state: f.phase.rawValue, text: text, red: red, help: help, toggleOn: on, toggleEnabled: enabled,
                         address: address, hostCheckbox: checkbox, restoreRecord: f.hasRestoreRecord ? true : nil,
                         menu: address == nil ? [] : [.copyAddress, .copyToken])
        }
        switch f.phase {
        case .removing: return row(1, "正在移除…", on: f.enabled, enabled: false)
        case .settingsUnreadable: return row(2, ExtensionsCardSpec.settingsUnreadable, red: true, on: false, enabled: false)
        case .notAllowed:
            return f.hostDirect ? row(4, "需要独立网络", on: false, enabled: false, remedy: .bind)
                : row(3, "需绑定独立网络", on: false, enabled: false, remedy: .bind)
        default: break
        }
        if !f.toggleAllowed, f.exportBanned { return row(5, "正在导出备份", on: f.enabled, enabled: false) }
        if !f.toggleAllowed, f.gateReason != nil || f.phase != .unsupported {
            return row(6, f.gateReason ?? gateFallback, on: f.enabled, enabled: false)
        }
        switch f.phase {
        case .stopped: return row(7, "未启动", on: false, enabled: true)
        case .waitingVM: return row(8, "开机后启动", on: true, enabled: true)
        case .restartRequired: return row(10, "重启环境后可用", on: true, enabled: true, remedy: .restart)
        case .storeUnavailable: return row(11, "扩展存储异常", red: true, on: true, enabled: true)
        case .unsupported:
            if f.canAutoUpgrade {
                return row(13, "重启更新后可用", on: true, enabled: false, remedy: .upgrade)
            }
            return row(13, "这个环境建得较早，暂时用不了扩展", on: true, enabled: false)
        case .paused: return row(14, AccountPhase.pausedDisconnected.label, on: true, enabled: true)
        case .portInUse: return row(16, "端口被占用", red: true, on: true, enabled: true)
        case .failed:
            return row(17, failureHelp(f.failureCode), red: true, on: true, enabled: true,
                       remedy: f.failureCode == "artifact_mismatch" || f.failureCode == "missing_credential" ? nil : .retry)
        case .unavailable: return row(18, "暂不可用", on: true, enabled: true)
        case .running:
            guard let port = f.port else { return row(20, "正在启动…", on: true, enabled: true) }
            return row(19, "运行中", on: true, enabled: true, address: "127.0.0.1:\(port)")
        case .starting:
            if f.vmStarting { return row(9, "正在启动…", on: true, enabled: true) }
            if !f.guestReady { return row(12, "正在启动…", on: true, enabled: true) }
            if f.connecting { return row(15, "正在连接…", on: true, enabled: true) }
            return row(20, "正在启动…", on: true, enabled: true)
        case .removing, .settingsUnreadable, .notAllowed:
            return row(20, "正在启动…", on: true, enabled: true)
        }
    }

    static func disconnectionFeedback(_ restoration: HostPluginActivation.RestoreResult) -> String? {
        switch restoration {
        case .success(nil): return nil
        case .success(let restored?): return restored.keptKeys.isEmpty ? "已断开接入，原设置已恢复" : "已断开接入，保留手动修改"
        case .failure: return "扩展已停止，原设置未恢复"
        }
    }

    /// 启动失败: only display recognized reasons.
    static func failureHelp(_ code: String?) -> String {
        switch code {
        case "artifact_mismatch"?: return "扩展文件校验失败"
        case "stop_timeout"?: return "扩展未能按时停止"
        default: return "启动失败"
        }
    }
}

/// The loopback address is already sanitized by HostPluginActivation before it reaches the UI.
struct HostConnectConfirmationSpec: Equatable {
    static let width: CGFloat = 356
    static let sourceLabel = "本机 Claude Code"

    let pluginName: String
    let currentAddress: String
    let accountLabel: String
    let title: String
    let currentConnectionLabel = "当前连接"
    let message: String
    let cancelTitle = "取消"
    let confirmTitle = "测试并接入"

    init(pluginName: String, currentAddress: String, accountDisplayName: String) {
        self.pluginName = pluginName
        self.currentAddress = currentAddress
        accountLabel = "目标环境：\(accountDisplayName)"
        title = "本机 Claude Code 接入 \(pluginName)？"
        message = "新会话将使用环境「\(accountDisplayName)」的 \(pluginName)。测试会发一条短消息，可能计费。通过后备份原设置，断开后恢复。"
    }

    static func feedback(switchedFrom: String?, backedUp: Bool, modelAction: PluginHostActivation.ModelAction? = nil) -> (message: String, seconds: Double) {
        if let modelAction {
            let prefix = switchedFrom == nil ? "已接入" : "已切换接入"
            let backup = backedUp ? "，原设置已备份" : ""
            return (prefix + backup + (modelAction == .preserved ? "，保留本机模型" : "，可用 /model 改选"), 3)
        }
        if let switchedFrom { return ("已从 \(switchedFrom) 切换接入", 1.5) }
        return backedUp ? ("已接入，原设置已备份", 3) : ("已接入本机 Claude Code", 1.5)
    }
}

enum ServiceRollbackSpec {
    static let action = "回退到旧版…"
    static func notice(_ version: String) -> String { "扩展启动失败，可回退到 \(version)" }
    static func message(from: String, to: String) -> String {
        "\(from) → \(to)\n所有已安装此扩展的环境都会回退。运行中的服务会重启，正在处理的请求可能中断。"
            + "\n环境里的扩展数据不会还原，新版新增的设置可能失效或丢失。"
    }
}
