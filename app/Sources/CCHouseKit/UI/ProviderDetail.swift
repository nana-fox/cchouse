import AppKit
import SwiftUI

enum ProviderQuery: Equatable { case inspect, recheck }
enum ProviderReadError: Error { case unavailable, unsupported }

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
}

struct ProviderDisplay: Equatable {
    var directory: ProviderDirectory?
    var loading = false
    var unsupported = false
    var notice: String?
    var rows: [ProviderDirectory.Row] { directory?.rows ?? [] }
    var canRefresh: Bool { !unsupported && !loading }
    var title: String {
        if unsupported { return "当前版本无法显示供应商" }
        if !rows.isEmpty { return "供应商" }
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
    private var recheckAfterInspect = false
    private var inspecting = false

    // Inspect only the plugin's current list. 20 s leaves room for a full 13 s
    // recheck and avoids starting an account discovery on every tick.
    func start(interval: Duration = .seconds(20), visible: @escaping @MainActor () -> Bool = { true },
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
        recheckAfterInspect = false
        display = ProviderDisplay()
    }

    func refresh() { request(.recheck, feedback: true) }

    private func request(_ action: ProviderQuery, feedback: Bool = false) {
        guard let read, !display.unsupported else { return }
        guard query == nil else {
            if inspecting && action == .recheck { recheckAfterInspect = true }
            return
        }
        inspecting = action == .inspect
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
            if self.recheckAfterInspect {
                self.recheckAfterInspect = false
                self.refresh()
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
        case .failure(ProviderReadError.unsupported):
            timer?.cancel()
            display = ProviderDisplay(unsupported: true)
        case .failure:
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

/// One model per visible service instance. Removing the view retires any pending read.
struct ProviderPanel: View {
    let read: ProviderDetailModel.Read
    var visible: @MainActor () -> Bool = { true }
    @StateObject private var model = ProviderDetailModel()

    var body: some View {
        ProviderList(display: model.display, refresh: model.refresh)
            .onAppear { model.start(visible: visible, read: read) }
            .onDisappear { model.stop() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                model.refresh()
            }
    }
}

struct ProviderList: View {
    let display: ProviderDisplay
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(display.title)
                    .font(.cc(.emphasis, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                if display.notice == display.title {
                    Image(systemName: "checkmark").foregroundStyle(Palette.ink2)
                        .accessibilityHidden(true)
                }
                Spacer()
                if !display.loading, let feedback = display.feedback, feedback != display.title {
                    Text(feedback).font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                }
                if !display.unsupported {
                    Button(action: refresh) {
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
            ForEach(display.rows) { row in
                Divider()
                HStack(spacing: 12) {
                    Text(row.name).font(.cc(.body)).foregroundStyle(Palette.ink)
                    Spacer()
                    Text(row.detail).font(.cc(.footnote)).foregroundStyle(Palette.ink2)
                        .fixedSize()
                }
            }
            if let directory = display.directory, directory.total > directory.rows.count {
                Text("另有 \(directory.total - directory.rows.count) 家供应商")
                    .font(.cc(.footnote)).foregroundStyle(Palette.ink2)
            }
        }
    }
}
