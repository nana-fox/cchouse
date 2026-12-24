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

    private func preferencePrefix(_ rt: AccountRuntime) -> String { rt.id.rawValue + "." }

    private func preferenceKey(_ item: SidebarDestination, in rt: AccountRuntime) -> String {
        preferencePrefix(rt) + item.preferenceID
    }

    private var hiddenSidebarItems: [String] { global.hiddenSidebarItems ?? [] }

    /// v0.1.45 and v0.1.46 kept the hidden items of every data root in the app's own defaults. Only the build's default root takes them over.
    static func legacySidebarDefaults(for paths: CCHPaths) -> UserDefaults? {
        paths.root.path == CCHPaths.resolve(environment: [:]).root.path ? .standard : nil
    }

    /// Runs until state.json holds the choices; the old records are removed only after that write.
    func importSidebarItems(from defaults: UserDefaults) {
        let prefix = "sidebar.hidden."
        let keys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }
        guard !keys.isEmpty else { return }
        if global.hiddenSidebarItems == nil {
            global.hiddenSidebarItems = keys.filter { defaults.bool(forKey: $0) }.map { String($0.dropFirst(prefix.count)) }.sorted()
        }
        guard (try? store.writeState(global)) != nil else { return }
        keys.forEach(defaults.removeObject(forKey:))
    }

    private func showSidebarItems(where matches: (String) -> Bool) {
        let kept = hiddenSidebarItems.filter { !matches($0) }
        guard kept.count != hiddenSidebarItems.count else { return }
        global.hiddenSidebarItems = kept
        store.saveState(global)
    }

    // A deleted account's slug can be reused. Never pass its hidden items to a new account.
    func forgetSidebarPreferences(for rt: AccountRuntime) {
        let prefix = preferencePrefix(rt)
        showSidebarItems { $0.hasPrefix(prefix) }
    }

    /// Startup recovery can finish an interrupted uninstall before runtimes are created.
    /// Keep pending removals, desktop preferences and any unreadable library intact.
    func reconcileRecoveredSidebarItems() {
        guard let library = store.pluginLibrary else { return }
        for rt in runtimes {
            let prefix = preferencePrefix(rt) + "service."
            showSidebarItems { key in
                guard key.hasPrefix(prefix) else { return false }
                guard let entry = library.plugins.first(where: { $0.id == key.dropFirst(prefix.count) }) else { return true }
                // A non-nil pending list identifies exactly which environments still need cleanup.
                guard entry.state == .removing, let pending = entry.pendingAccounts else { return false }
                return !pending.contains(rt.id)
            }
        }
    }

    func sidebarVisible(_ item: SidebarDestination, in rt: AccountRuntime) -> Bool {
        !hiddenSidebarItems.contains(preferenceKey(item, in: rt))
    }

    func setSidebarVisibility(_ visible: Bool, for item: SidebarDestination, in rt: AccountRuntime) {
        guard runtime(rt.id) === rt, visible != sidebarVisible(item, in: rt) else { return }
        let key = preferenceKey(item, in: rt)
        if visible { return showSidebarItems { $0 == key } }
        var next = global
        next.hiddenSidebarItems = (hiddenSidebarItems + [key]).sorted()
        // A choice that cannot be saved leaves the item visible; republishing resets the switch.
        global = (try? store.writeState(next)) == nil ? global : next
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
