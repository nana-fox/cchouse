import CCHCore
import SwiftUI

/// 「获取系统底包」: the main window's first screen while base/ is missing or too old, and the
/// 偏好设置 → 系统底包 sheet. Download (URL + optional SHA-256) or import (.tar.zst / folder).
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
                    Button { model.sheet = nil } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .medium)) }
                        .buttonStyle(IconButtonStyle())
                        .disabled(setup.isWorking)
                }
                .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 6)
                content.padding(.horizontal, 22).padding(.bottom, 22)
            }
            .frame(width: 460)
            .background(Color.white)
            .interactiveDismissDisabled(setup.isWorking)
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

    private var title: String { model.baseOutdated && model.baseAvailable ? "更新系统底包" : "获取系统底包" }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("所有账号共用的 Debian 13 隔离环境，只需安装一次，之后新建账号秒级克隆。底包不含任何个人信息；Claude Code 会在账号首次联网时自动安装。")
                .font(.system(size: 13)).foregroundStyle(Palette.ink2).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 18)
            if model.baseOutdated && model.baseAvailable {
                NoteBox(tone: .amber, text: "当前底包\(model.baseVersion.map { "（\($0)）" } ?? "")版本过旧，不支持 ~/share 与本机网络。已有账号不受影响，重置环境后改用新底包。")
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
                Text("校验通过前不会改动现有底包；取消不会留下任何文件。").font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                Spacer()
                Button("取消") { setup.cancel() }.buttonStyle(.cc)
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("从链接下载").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.ink2)
                NodeField(text: $setup.url, placeholder: "https://…/cchouse-base-arm64.tar.zst")
                NodeField(text: $setup.sha256, placeholder: "SHA-256（可选，建议填写 Release 页公布的值）")
                    .disabled(setup.usesOfficialSHA256)
            }
            if let p = setup.downloadProblem {
                // Empty URL is a choice to make (import or paste a link), not an error.
                Text(p).font(.system(size: 12)).foregroundStyle(setup.needsSource ? Palette.amber : Palette.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if setup.usesOfficialSHA256 {
                Text("官方底包：下载后强制校验内置的 SHA-256").font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
            }
            Button { setup.startDownload() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 12.5, weight: .semibold))
                    Text("下载并安装")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(CCButtonStyle(kind: .primary, large: true))
            .disabled(setup.downloadProblem != nil)

            HStack(spacing: 10) {
                Rectangle().fill(Palette.hairline2).frame(height: 0.5)
                Text("或").font(.system(size: 11.5)).foregroundStyle(Palette.ink3)
                Rectangle().fill(Palette.hairline2).frame(height: 0.5)
            }
            .padding(.vertical, 2)

            Button { setup.chooseImport() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 12.5, weight: .semibold))
                    Text("导入本地底包…")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(CCButtonStyle(kind: .normal, large: true))
            Text("支持 .tar.zst 压缩包，或含 debian13-arm64.raw / .efi / manifest.json 的底包文件夹。安装前校验 manifest 能力与 SHA-256。")
                .font(.system(size: 11.5)).foregroundStyle(Palette.ink3).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            if case .failed(let msg) = setup.state { ErrorNote(text: msg) }
        }
    }
}
