import CCHCore
import SwiftUI

/// 「准备运行环境」: the main window's first screen while base/ is missing or too old, and the
/// 偏好设置 → 运行环境 sheet. One button downloads the official archive (its SHA-256 is pinned in the
/// app and checked before anything is extracted); a mirror URL and local import sit under 高级选项.
struct BaseSetupView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var setup: BaseSetup
    /// Presented as a sheet (close button, no canvas) rather than as the main page.
    var inSheet = false

    var body: some View {
        if inSheet {
            VStack(spacing: 0) {
                HStack {
                    Text(title).font(.system(size: 16, weight: .semibold)).tracking(-0.2).foregroundStyle(Palette.ink)
                    Spacer()
                    // Closing only hides the sheet: a running download / install continues in the background
                    // (偏好设置 → 运行环境 →「查看进度」brings it back); stopping it is the separate cancel button.
                    Button { model.sheet = nil } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .medium)) }
                        .buttonStyle(IconButtonStyle())
                        .keyboardShortcut(.cancelAction)
                        .help(setup.isWorking ? "关闭（继续在后台进行）" : "关闭")
                }
                .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 6)
                content.padding(.horizontal, 22).padding(.bottom, 22)
            }
            .frame(width: 460)
            .background(Color.white)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(LinearGradient(colors: [Color(hex: 0x2B8FFF), Color(hex: 0x0066D6)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .shadow(color: Palette.accent.opacity(0.24), radius: 8, x: 0, y: 4)
                    Image(systemName: "shippingbox.fill").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                }
                .frame(width: 42, height: 42)
                .padding(.bottom, 18)
                Text(title).font(.system(size: 20, weight: .semibold)).tracking(-0.35).foregroundStyle(Palette.ink).padding(.bottom, 8)
                content
            }
            .padding(30)
            .frame(width: 460)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.03), radius: 2, x: 0, y: 1)
                    .shadow(color: Color(red: 15 / 255, green: 23 / 255, blue: 42 / 255).opacity(0.06), radius: 14, x: 0, y: 6)
            )
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.5))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.canvas)
        }
    }

    @State private var advanced = false

    private var updating: Bool { model.baseAvailable && (model.baseOutdated || model.baseUpdateAvailable) }
    private var title: String { updating ? "更新运行环境" : "准备运行环境" }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(updating ? "新版运行环境修复了问题并带来新能力。更新只替换共用的运行环境，已有账号不受影响；之后可在各账号概览里「升级环境」，Claude Code 登录态会保留。"
                          : "首次使用需要下载\(BaseSetup.officialSizeMB.map { "约 \($0) MB " } ?? "")的隔离运行环境，只需一次；之后每个账号几秒就能建好。")
                .font(.system(size: 13)).foregroundStyle(Palette.ink2).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 18)
            if model.baseOutdated && model.baseAvailable {
                NoteBox(tone: .amber, text: "当前运行环境\(model.baseVersion.map { "（\($0)）" } ?? "")版本过旧，这个版本的 cchouse 需要更新它才能新建账号。")
                    .padding(.bottom, 16)
            }
            switch setup.state {
            case .working(let t, let detail, let fraction):
                progress(t, detail, fraction)
            case .idle, .failed:
                form
            }
        }
    }

    @ViewBuilder private func progress(_ title: String, _ detail: String?, _ fraction: Double?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.ink)
                Spacer()
                if let detail { Text(detail).font(.system(size: 12, design: .monospaced)).foregroundStyle(Palette.ink3) }
            }
            if let fraction {
                WizardProgressBar(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear).controlSize(.small).tint(Palette.accent)
            }
            HStack {
                Text(setup.phase.footnote).font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(setup.phase.cancelTitle) { setup.cancel() }.buttonStyle(.cc).disabled(!setup.phase.canCancel)
            }
            .padding(.top, 4)
        }
    }

    private var primaryLabel: String {
        if let r = setup.resumable { return r.receivedBytes.map { "继续下载（已下载 \(BaseSetup.mb($0))）" } ?? "继续下载" }
        if setup.url.trimmingCharacters(in: .whitespacesAndNewlines) == BaseSetup.defaultURL, let mb = BaseSetup.officialSizeMB {
            return updating ? "下载更新（约 \(mb) MB）" : "开始下载（约 \(mb) MB）"
        }
        return updating ? "下载更新" : "开始下载"
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !setup.needsSource {
                Button { setup.startDownload(resume: true) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: setup.resumable == nil ? "arrow.down.circle" : "arrow.clockwise.circle")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(primaryLabel)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(CCButtonStyle(kind: .primary, large: true))
                .keyboardShortcut(.defaultAction)
                .disabled(setup.downloadProblem != nil)
                // Issue #8: with 高级选项 folded, the reason the button is disabled (and the way back) stays in view.
                if let p = Self.foldedProblem(setup.downloadProblem, advancedVisible: advancedVisible) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(p).font(.system(size: 12)).foregroundStyle(Palette.red)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        restoreButton
                    }
                }
            }
            if case .failed(let msg, let detail) = setup.state { FailureNote(message: msg, detail: detail) }

            DisclosureGroup(isExpanded: Binding(get: { advancedVisible }, set: { advanced = $0 })) {
                advancedOptions.padding(.top, 10)
            } label: {
                Text("高级选项（镜像地址 / 离线导入）").font(.system(size: 12)).foregroundStyle(Palette.ink3)
            }
            .tint(Palette.ink3)
        }
    }

    private var advancedVisible: Bool { advanced || setup.needsSource }

    /// The download problem to show beside the primary button: only while 高级选项 (which shows it under the link) is folded.
    static func foldedProblem(_ problem: String?, advancedVisible: Bool) -> String? {
        advancedVisible ? nil : problem
    }

    /// 「恢复官方地址」 is offered whenever the link is not the built-in one (and there is one).
    static func offersRestore(url: String, official: String = BaseSetup.defaultURL) -> Bool {
        !official.isEmpty && url.trimmingCharacters(in: .whitespacesAndNewlines) != official
    }

    @ViewBuilder private var restoreButton: some View {
        if Self.offersRestore(url: setup.url) {
            Button("恢复官方地址") { setup.url = BaseSetup.defaultURL; setup.sha256 = "" }.buttonStyle(.cc)
        }
    }

    @ViewBuilder private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text("下载链接").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
                NodeField(text: $setup.url, placeholder: "https://…/cchouse-base-arm64.tar.zst")
                // The official URL's hash is pinned in the app: no field to show or edit.
                if !setup.usesOfficialSHA256 {
                    NodeField(text: $setup.sha256, placeholder: "SHA-256（可选，建议填写发布页公布的值）")
                }
            }
            if let p = setup.downloadProblem {
                Text(p).font(.system(size: 12)).foregroundStyle(setup.needsSource ? Palette.amber : Palette.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                restoreButton
                if setup.resumable != nil {
                    Button("从头下载") { setup.startDownload(resume: false) }.buttonStyle(.cc).disabled(setup.downloadProblem != nil)
                }
                if setup.needsSource {
                    Button("下载") { setup.startDownload(resume: true) }.buttonStyle(.cc).disabled(setup.downloadProblem != nil)
                }
                Spacer(minLength: 0)
                Button { setup.chooseImport() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.arrow.down").font(.system(size: 11.5, weight: .semibold))
                        Text("导入本地运行环境…")
                    }
                }
                .buttonStyle(.cc)
            }
            Text("可导入已下载的 .tar.zst 文件或解压后的文件夹；安装前同样会完整校验。")
                .font(.system(size: 11.5)).foregroundStyle(Palette.ink3).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A failure in plain words, with the technical reason folded underneath (for bug reports).
struct FailureNote: View {
    let message: String
    let detail: String?
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ErrorNote(text: message)
            if let detail, !detail.isEmpty {
                DisclosureGroup(isExpanded: $open) {
                    Text(detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.ink3)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("详细原因").font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                }
                .tint(Palette.ink3)
            }
        }
    }
}
