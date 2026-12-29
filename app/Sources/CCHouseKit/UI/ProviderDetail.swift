import AppKit
import CCHCore
import SwiftUI

typealias ProviderQuery = GuestPluginProtocol.Management.Action
typealias ProviderReadError = GuestPluginProtocol.Management.Failure

struct ProviderDirectory: Equatable {
    struct Row: Equatable, Identifiable {
        enum Kind: String { case subscription = "订阅", api = "API", other = "其他" }
        let id: String
        let name: String
        let kind: Kind
        let models: Int?

        var detail: String { kind.rawValue + (models.map { " · \($0) 个模型" } ?? "") }
    }

    let complete: Bool
    let rows: [Row]
    let total: Int
    var models: GuestPluginProtocol.Management.Models = .unknown
}

struct ProviderDisplay: Equatable {
    var directory: ProviderDirectory?
    var loading = false
    var unsupported = false
    var environmentUnsupported = false
    var canAutoUpgrade = true
    var updateAvailable = false
    var notice: String?
    var rows: [ProviderDirectory.Row] { directory?.rows ?? [] }
    var actionTitle: String? {
        if environmentUnsupported { return "重启" }
        guard unsupported else { return nil }
        return updateAvailable ? "更新…" : "检查更新…"
    }

    func blocks(_ checkbox: PluginRowSpec.HostCheckbox) -> Bool {
        guard !checkbox.isOn, !unsupported, let directory else { return false }
        return directory.complete && directory.total == 0 && directory.models == .empty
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
            return canAutoUpgrade ? "请重启环境后再试" : "环境组件过旧，无法显示供应商"
        }
        if unsupported { return updateAvailable ? "更新 Magpie 后可显示供应商" : "这个 Magpie 版本不能显示供应商" }
        if let directory, !rows.isEmpty { return "已识别到 \(directory.total) 家供应商" }
        if loading && directory == nil { return "正在检测供应商…" }
        return directory?.complete == true ? "未识别到供应商" : "暂时无法读取供应商"
    }
    var feedback: String? {
        if let notice { return notice }
        return !rows.isEmpty && directory?.complete == false ? "未能全部更新" : nil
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
        case .success(let directory):
            display.directory = directory
            if feedback && directory.complete {
                display.notice = directory.rows.isEmpty ? "未识别到供应商" : "已更新"
            }
        case .failure(ProviderReadError.environmentUnsupported):
            timer?.cancel()
            display = ProviderDisplay(unsupported: true, environmentUnsupported: true)
        case .failure(ProviderReadError.unsupported):
            timer?.cancel()
            display = ProviderDisplay(unsupported: true)
        case .failure:
            // Retain known providers, but only a successful read can confirm absence.
            if display.rows.isEmpty { display.directory = nil }
            display.notice = "刷新失败"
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
            if !display.loading, let feedback = display.feedback {
                if feedback == display.title {
                    Image(systemName: "checkmark").foregroundStyle(Palette.ink2)
                        .accessibilityLabel(feedback)
                } else {
                    Text(feedback).font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                }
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
            .accessibilityLabel("重新检测供应商")
            .help("重新检测供应商")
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
            ForEach(display?.rows ?? []) { row in
                Divider()
                HStack(spacing: 12) {
                    Text(row.name).font(.cc(.body)).foregroundStyle(Palette.ink)
                    Spacer()
                    Text(row.detail).font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                        .fixedSize()
                }
            }
            if let directory = display?.directory, directory.total > directory.rows.count {
                Text("另有 \(directory.total - directory.rows.count) 家供应商")
                    .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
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

    private var card: some View { ExtensionsCard(rt: rt, serviceID: id) }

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
        }, updateAvailable: model.extensionsCatalog.hasKnownUpdate(id), canAutoUpgrade: { rt.canAutoUpgradeSystem }) { card }
    }
}
