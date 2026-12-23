import CCHCore
import Foundation

/// Service controls live on the host. They never reserve a guest browser shortcut.
enum SidebarDestination: Hashable {
    case tab(AppModel.Tab)
    case service(String)

    var preferenceID: String {
        switch self {
        case .tab(let tab): "tab." + tab.rawValue
        case .service(let id): "service." + id
        }
    }
}

extension AppModel {
    /// nil means unknown. A temporary read error is not an uninstall.
    func sidebarServices(for rt: AccountRuntime) -> [PluginLibrary.Entry]? {
        guard let library = store.pluginLibrary, rt.plugins.settings != .unreadable else { return nil }
        return ExtensionsCardSpec.visiblePlugins(in: library, settings: rt.plugins.settings)
            .filter { $0.state == .installed }
    }

    private func preferenceKey(_ item: SidebarDestination, in rt: AccountRuntime) -> String {
        "sidebar.hidden." + rt.id.rawValue + "." + item.preferenceID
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
