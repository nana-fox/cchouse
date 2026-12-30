import CCHCore
import SwiftUI

/// One pending click per environment. A directory refresh never resets it.
@MainActor
final class MagpieConsole: ObservableObject {
    typealias Failure = GuestPluginProtocol.Web.Failure
    @Published private(set) var opening: ProviderAccess.Key?
    @Published private var lastFailure: (ProviderAccess.Key, Failure)?
    private var task: Task<Void, Never>?

    func failure(for key: ProviderAccess.Key) -> Failure? {
        lastFailure?.0 == key ? lastFailure?.1 : nil
    }

    func cancel(_ key: ProviderAccess.Key) {
        if opening == key { task?.cancel() }
    }

    func open(_ source: ProviderAccess, in rt: AccountRuntime, model: AppModel) {
        let navigation = model.navigationGeneration
        func current() -> Bool {
            model.navigationGeneration == navigation && model.runtime(rt.id) === rt && model.selected === rt
                && model.visibleTab == .overview && model.serviceID == "magpie" && model.canPresentGlobalSheet
                && !model.isQuitting && rt.plugins.supportsConsole && source.matches(rt)
                && rt.plugins.providerAccess()?.key == source.key
        }
        guard opening == nil, current() else { return }
        opening = source.key
        lastFailure = nil
        task = Task {
            defer { opening = nil; task = nil }
            guard current(), !Task.isCancelled else { return }
            do {
                try await rt.guest.openConsole(.init(instanceID: source.key.instance), admit: source.admit)
                guard current(), !Task.isCancelled, model.hostHooks.isAppActive(),
                      model.hostHooks.resolvedIsMainWindowKey() else { return }
                model.showGuestBrowser(for: rt)
            } catch {
                guard current(), !Task.isCancelled else { return }
                lastFailure = (source.key, error as? Failure ?? .unavailable)
            }
        }
    }
}

enum ConsoleAction: Equatable {
    case restart, upgradeSystem, update, open, opening, failed(MagpieConsole.Failure)

    init(supported: Bool, canUpgrade: Bool, opening: Bool, failure: MagpieConsole.Failure?) {
        if !supported { self = canUpgrade ? .restart : .upgradeSystem }
        else if opening { self = .opening }
        else if failure == .unsupported { self = .update }
        else if let failure { self = .failed(failure) }
        else { self = .open }
    }

    var hint: String {
        switch self {
        case .restart: "重启环境后可打开控制台"
        case .upgradeSystem: "请更新环境组件后再打开控制台"
        case .update, .failed(.unsupported): "更新 Magpie 后可打开控制台"
        case .failed(.paused): "浏览器已暂停，请在当前操作结束后重试"
        case .failed(.browser), .failed(.unavailable): "未能确认控制台已打开，请检查环境浏览器后重试"
        case .failed(.endpoint): "控制台不可用，请重启 Magpie 后重试"
        case .failed(.stale): "Magpie 已重启，请重新打开控制台"
        case .failed(.busy): "正在打开，请稍后重试"
        case .open, .opening: "在控制台删改供应商，会影响本机正在使用的模型。"
        }
    }
}

struct MagpieConsoleRow: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rt: AccountRuntime
    @ObservedObject var console: MagpieConsole
    let source: ProviderAccess
    let display: ProviderDisplay

    var body: some View {
        let supported = rt.plugins.supportsConsole
        let action = ConsoleAction(supported: supported, canUpgrade: !supported && rt.canAutoUpgradeSystem,
                                   opening: console.opening == source.key, failure: console.failure(for: source.key))
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch action {
            case .restart:
                if !display.environmentUnsupported {
                    Button("重启") { model.restart(rt) }.buttonStyle(.ccLink)
                }
            case .upgradeSystem: EmptyView()
            case .update:
                if !display.unsupported {
                    Button(display.updateAvailable ? "更新…" : "检查更新…") {
                        _ = model.presentGlobalSheet(.extensions)
                    }.buttonStyle(.ccLink)
                }
            case .open, .opening, .failed:
                Button(action == .opening ? "正在打开…" : "打开控制台") {
                    console.open(source, in: rt, model: model)
                }
                .buttonStyle(.overviewAction)
                .disabled(console.opening != nil)
                .fixedSize()
            }
            Text(action.hint).font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: model.navigationGeneration) { _, _ in console.cancel(source.key) }
        .onDisappear { console.cancel(source.key) }
    }
}
