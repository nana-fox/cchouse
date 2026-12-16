import CCHCore
import Foundation

/// 概览「扩展」 switches and the extension activity the updater waits for, behind AppModel's facade.
/// `PluginManager` and `ExtensionsCatalog` (and the 扩展 sheet's snapshot/cache split) are unchanged.
@MainActor
final class PluginCoordinator {
    private unowned let model: AppModel

    init(model: AppModel) { self.model = model }

    /// What an app update relaunch would interrupt on the extensions side, if anything.
    var activityDescription: String? {
        let catalog = model.extensionsCatalog
        if !catalog.installing.isEmpty { return "安装扩展" }
        if !catalog.updating.isEmpty { return "更新扩展" }
        if !catalog.removing.isEmpty { return "移除扩展" }
        if model.runtimes.contains(where: { $0.pluginBeingEdited != nil }) { return "配置扩展" }
        return nil
    }

    /// 概览「扩展」 启动 switch: writes the intent; a stopped account is not booted. A timeout is not an
    /// enable error because the intent is written and the card keeps showing the live state.
    func setPlugin(_ id: String, enabled: Bool, for rt: AccountRuntime) {
        let selection = PluginAccountSelection(accountFlag: rt.id.rawValue)
        let model = self.model
        Task {
            guard model.runtime(rt.id) === rt else { return }
            do {
                if enabled {
                    _ = try await model.plugins.enable(id, selection: selection)
                } else {
                    _ = try await model.plugins.disable(id, selection: selection)
                }
            } catch PluginControlError.timeout where enabled {
            } catch {
                model.dialog = .error("\(enabled ? "启动" : "停止")扩展失败：\(PluginManager.errorMessage(error))")
            }
        }
    }
}
