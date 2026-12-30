import AppKit
import CCHCore
import SwiftUI

typealias ProviderQuery = GuestPluginProtocol.Management.Action
typealias ProviderReadError = GuestPluginProtocol.Management.Failure
typealias ProviderDirectory = GuestPluginProtocol.Management.Directory

extension ProviderDirectory {
    // Magpie can include a cached Claude row when its identity probe failed.
    // A complete response can still omit rows beyond the wire limit.
    var fullyRead: Bool { complete && providers.count == total }

    var hasClaudeSubscription: Bool? {
        guard fullyRead else { return nil }
        return providers.contains {
            $0.source == .discovered && $0.kind == .subscription && $0.enabled && $0.name == "Claude Code"
        }
    }
}

struct ProviderDisplay: Equatable {
    var directory: ProviderDirectory?
    var showingPrevious = false
    var loading = false
    var unsupported = false
    var environmentUnsupported = false
    var canAutoUpgrade = true
    var updateAvailable = false
    var notice: String?
    var actionTitle: String? {
        if environmentUnsupported { return "重启" }
        guard unsupported else { return nil }
        return updateAvailable ? "更新…" : "检查更新…"
    }

    func blocks(_ checkbox: PluginRowSpec.HostCheckbox) -> Bool {
        guard !checkbox.isOn, !unsupported, let directory else { return false }
        return directory.fullyRead && directory.total == 0 && directory.models == .empty
    }

    func presented(updateAvailable: Bool, canAutoUpgrade: @autoclosure () -> Bool) -> Self {
        var result = self
        result.updateAvailable = updateAvailable
        if environmentUnsupported { result.canAutoUpgrade = canAutoUpgrade() }
        return result
    }

    var canRefresh: Bool { !unsupported && !loading }
    var title: String {
        if environmentUnsupported {
            return canAutoUpgrade ? "请重启环境后再试" : "环境组件过旧，无法识别 Claude 订阅"
        }
        if unsupported { return updateAvailable ? "更新 Magpie 后可识别 Claude 订阅" : "此版本的 Magpie 无法识别 Claude 订阅" }
        return ""
    }

    var subscriptionTitle: String? {
        guard !unsupported else { return nil }
        if showingPrevious { return "上次已识别 Claude 订阅" }
        if loading && directory == nil { return "正在识别 Claude 订阅…" }
        guard let recognized = directory?.hasClaudeSubscription else { return "暂时无法识别" }
        return recognized ? "已识别 Claude 订阅" : "未识别到 Claude 订阅"
    }
}

@MainActor
final class ProviderDetailModel: ObservableObject {
    typealias Read = @MainActor (ProviderQuery) async throws -> ProviderDirectory
    @Published private(set) var display = ProviderDisplay()
    private var read: Read?
    private var query: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var clearNotice: Task<Void, Never>?
    private var needsRecheck = false

    // Inspect only the plugin's current list. 60 s exceeds the upstream 30 s
    // identity cache and avoids continuously scheduling background lookups.
    func start(interval: Duration = .seconds(60), visible: @escaping @MainActor () -> Bool = { true },
               read: @escaping Read) {
        stop()
        self.read = read
        request(.recheck)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if visible() { self.request(.inspect) }
            }
        }
    }

    func stop() {
        timer?.cancel()
        query?.cancel()
        clearNotice?.cancel()
        read = nil
        query = nil
        needsRecheck = false
        display = ProviderDisplay()
    }

    func returned() { request(.recheck) }
    func refresh() { request(.recheck, feedback: true) }

    private func request(_ action: ProviderQuery, feedback: Bool = false) {
        guard let read, !display.unsupported else { return }
        guard query == nil else {
            if !feedback && action == .recheck { needsRecheck = true }
            return
        }
        clearNotice?.cancel()
        display.notice = nil
        display.loading = true
        query = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result: Result<ProviderDirectory, Error>
            do { result = .success(try await read(action)) }
            catch { result = .failure(error) }
            guard !Task.isCancelled, let self else { return }
            self.query = nil
            if case .failure(let error as ProviderReadError) = result, error != .unavailable { self.needsRecheck = false }
            if self.needsRecheck {
                self.needsRecheck = false
                self.request(.recheck, feedback: feedback)
                return
            }
            self.finish(result, feedback: feedback)
        }
    }

    private func finish(_ result: Result<ProviderDirectory, Error>, feedback: Bool) {
        display.loading = false
        switch result {
        case .success(let directory) where directory.fullyRead:
            display = ProviderDisplay(directory: directory, notice: feedback ? "已更新" : nil)
        case .failure(ProviderReadError.environmentUnsupported):
            timer?.cancel()
            display = ProviderDisplay(unsupported: true, environmentUnsupported: true)
        case .failure(ProviderReadError.unsupported):
            timer?.cancel()
            display = ProviderDisplay(unsupported: true)
        case .success, .failure:
            // Never carry forward an absence or promote a partial (possibly cached)
            // row. A confirmed subscription is historical until the next full read.
            if display.directory?.hasClaudeSubscription == true {
                display.showingPrevious = true
                display.notice = "刷新失败"
                return
            }
            display = ProviderDisplay()
            if case .failure = result { display.notice = "刷新失败" }
        }
        if display.notice != nil {
            clearNotice = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                self?.display.notice = nil
            }
        }
    }

    func waitUntilIdle() async { while let query { await query.value } }
}

struct ProviderPresentation {
    let display: ProviderDisplay
    let refresh: @MainActor () -> Void
}

private struct ProviderPresentationKey: EnvironmentKey {
    static let defaultValue: ProviderPresentation? = nil
}

extension EnvironmentValues {
    var providerPresentation: ProviderPresentation? {
        get { self[ProviderPresentationKey.self] }
        set { self[ProviderPresentationKey.self] = newValue }
    }
}

/// Keep the header mounted across route changes. It owns activation feedback
/// and conflict sheets independently of provider discovery.
struct ProviderPanel<Key: Equatable, Header: View>: View {
    let key: Key?
    let read: ProviderDetailModel.Read
    var visible: @MainActor () -> Bool = { true }
    var updateAvailable = false
    var canAutoUpgrade: () -> Bool = { true }
    @ViewBuilder let header: () -> Header
    @StateObject private var model = ProviderDetailModel()
    @State private var active: Key?
    @State private var waitingForVisibility = false

    private func update() {
        waitingForVisibility = false
        active = key
        if key != nil { model.start(visible: visible, read: read) }
        else { model.stop() }
    }

    private var display: ProviderDisplay? {
        guard key != nil else { return nil }
        guard active == key else { return ProviderDisplay(loading: true) }
        return model.display.presented(updateAvailable: updateAvailable, canAutoUpgrade: canAutoUpgrade())
    }

    var body: some View {
        ProviderContent(display: display, refresh: model.refresh, header: header)
            .onAppear { update() }
            .onChange(of: key) { _, _ in update() }
            .onDisappear { waitingForVisibility = false; active = nil; model.stop() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                waitingForVisibility = !visible()
                if !waitingForVisibility { model.returned() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
                if waitingForVisibility && visible() {
                    waitingForVisibility = false
                    model.returned()
                }
            }
    }
}

struct ProviderRefresh: View {
    let presentation: ProviderPresentation
    var body: some View {
        let display = presentation.display
        if !display.unsupported {
            if !display.loading, let feedback = display.notice {
                Text(feedback).font(.cc(.footnote)).foregroundStyle(Palette.ink2)
            }
            Button { presentation.refresh() } label: {
                if display.loading {
                    ProgressView().controlSize(.small).frame(width: 16, height: 16)
                } else {
                    Image(systemName: "arrow.clockwise").frame(width: 16, height: 16)
                }
            }
            .buttonStyle(.ccLinkQuiet)
            .disabled(!display.canRefresh)
            .accessibilityLabel("重新识别 Claude 订阅")
            .help("重新识别 Claude 订阅")
        }
    }
}

struct ProviderContent<Header: View>: View {
    let display: ProviderDisplay?
    let refresh: @MainActor () -> Void
    @ViewBuilder let header: () -> Header

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header().environment(\.providerPresentation, display.map {
                ProviderPresentation(display: $0, refresh: refresh)
            })
            if let title = display?.subscriptionTitle {
                Divider()
                Text(title).font(.cc(.body)).foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ServiceDetail: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var rt: AccountRuntime
    let id: String
    let access: @MainActor () -> ProviderAccess?

    private var selected: Bool {
        !model.isQuitting && model.selected === rt && model.serviceID == id && model.visibleTab == .overview
    }

    static let consoleTitle = "打开控制台"
    static let consoleFailure = "无法打开控制台，请稍后再试。"
    @State private var failedInstance: String?
    @State private var openingConsole: Task<Void, Never>?

    var body: some View {
        let candidate = id == "magpie" && selected ? access() : nil
        let source = candidate.flatMap { $0.matches(rt) ? $0 : nil }
        ProviderPanel(key: source?.key, read: { action in
            guard let source else { throw ProviderReadError.unavailable }
            return try await source.read(action, from: rt) {
                selected && access()?.key == source.key
            }
        }, visible: {
            selected && model.hostHooks.mainWindow()?.occlusionState.contains(.visible) != false
        }, updateAvailable: model.extensionsCatalog.hasKnownUpdate(id), canAutoUpgrade: { rt.canAutoUpgradeSystem }) {
            ExtensionsCard(rt: rt, serviceID: id)
            if let source, source.console {
                Button(Self.consoleTitle) {
                    guard openingConsole == nil else { return }
                    failedInstance = nil
                    openingConsole = Task {
                        defer { openingConsole = nil }
                        do {
                            try await rt.guest.openPluginConsole(source.key.instance, admit: source.admit)
                            guard !Task.isCancelled, selected, source.matches(rt) else { return }
                            model.showGuestBrowser(for: rt)
                        } catch {
                            guard !Task.isCancelled, selected, source.matches(rt) else { return }
                            failedInstance = source.key.instance
                        }
                    }
                }
                .disabled(openingConsole != nil)
                .onDisappear { openingConsole?.cancel() }
                if failedInstance == source.key.instance { Text(Self.consoleFailure) }
            }
        }
    }
}
