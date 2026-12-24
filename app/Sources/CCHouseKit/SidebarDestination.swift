import CCHCore
import Foundation

/// Service controls live on the host. They never reserve a guest browser shortcut.
enum SidebarDestination: Hashable {
    case tab(AppModel.Tab)
    case service(String)

    static func adjacent(to current: Self, in visible: [Self], forward: Bool) -> Self? {
        // Overview can open a service whose sidebar shortcut is hidden.
        guard let index = visible.firstIndex(of: current) else { return forward ? visible.first : visible.last }
        let next = index + (forward ? 1 : -1)
        return visible.indices.contains(next) ? visible[next] : nil
    }

    var preferenceID: String {
        switch self {
        case .tab(let tab): "tab." + tab.rawValue
        case .service(let id): "service." + id
        }
    }
}

/// Only render the group when there is a destination or a recoverable read failure.
struct SidebarExtensions {
    let desktop: Bool
    let services: [PluginLibrary.Entry]
    let needsCheck: Bool

    var hasRows: Bool { desktop || !services.isEmpty || needsCheck }
}

extension AppModel {
    /// nil means unknown. A temporary read error is not an uninstall.
    func sidebarServices(for rt: AccountRuntime) -> [PluginLibrary.Entry]? {
        guard let library = store.pluginLibrary, rt.plugins.settings != .unreadable else { return nil }
        return ExtensionsCardSpec.visiblePlugins(in: library, settings: rt.plugins.settings)
            .filter { $0.state == .installed }
    }

    func sidebarExtensions(for rt: AccountRuntime, services: [PluginLibrary.Entry]?,
                           lastKnown: [PluginLibrary.Entry] = []) -> SidebarExtensions {
        let presentation = desktopPresentation(for: rt)
        return SidebarExtensions(
            desktop: presentation.installed != nil && sidebarVisible(.tab(.application), in: rt),
            services: (services ?? lastKnown).filter { sidebarVisible(.service($0.id), in: rt) },
            needsCheck: services == nil || presentation.recordUnreadable
        )
    }

    private func preferencePrefix(_ rt: AccountRuntime) -> String {
        "sidebar.hidden." + rt.id.rawValue + "."
    }

    private func preferenceKey(_ item: SidebarDestination, in rt: AccountRuntime) -> String {
        preferencePrefix(rt) + item.preferenceID
    }

    // A deleted account's slug can be reused. Never pass its hidden items to a new account.
    func forgetSidebarPreferences(for rt: AccountRuntime) {
        let prefix = preferencePrefix(rt)
        for key in sidebarDefaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            sidebarDefaults.removeObject(forKey: key)
        }
    }

    /// Startup recovery can finish an interrupted uninstall before runtimes are created.
    /// Keep pending removals, desktop preferences and any unreadable library intact.
    func reconcileRecoveredSidebarItems() {
        guard let library = store.pluginLibrary else { return }
        let keys = sidebarDefaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("sidebar.hidden.") }
        guard !keys.isEmpty else { return }
        for rt in runtimes {
            let prefix = preferencePrefix(rt) + "service."
            for key in keys where key.hasPrefix(prefix) {
                let id = key.dropFirst(prefix.count)
                if let entry = library.plugins.first(where: { $0.id == id }) {
                    // A non-nil pending list identifies exactly which environments still need cleanup.
                    guard entry.state == .removing, let pending = entry.pendingAccounts,
                          !pending.contains(rt.id) else { continue }
                }
                sidebarDefaults.removeObject(forKey: key)
            }
        }
    }

    func sidebarVisible(_ item: SidebarDestination, in rt: AccountRuntime) -> Bool {
        !sidebarDefaults.bool(forKey: preferenceKey(item, in: rt))
    }

    func setSidebarVisibility(_ visible: Bool, for item: SidebarDestination, in rt: AccountRuntime) {
        guard runtime(rt.id) === rt, visible != sidebarVisible(item, in: rt) else { return }
        objectWillChange.send()
        let key = preferenceKey(item, in: rt)
        if visible { sidebarDefaults.removeObject(forKey: key) }
        else { sidebarDefaults.set(true, forKey: key) }
    }

    func showService(_ id: String, in rt: AccountRuntime) {
        guard selected === rt, canPresentGlobalSheet, !isQuitting, rt.lifecycleRefusal == nil,
              sidebarServices(for: rt)?.contains(where: { $0.id == id }) == true else { return }
        setTab(.overview)
        serviceID = id
    }

    func serviceRemoved(_ id: String, from rt: AccountRuntime) {
        guard runtime(rt.id) === rt else { return }
        setSidebarVisibility(true, for: .service(id), in: rt)
        if selected === rt, serviceID == id { serviceID = nil }
    }
}
