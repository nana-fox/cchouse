import CCHCore
import SwiftUI

extension AppModel {
    var interfaceLocale: Locale {
        switch global.interfaceLanguage {
        case "zh": return Locale(identifier: "zh-Hans")
        case "en": return Locale(identifier: "en")
        default: return Locale(identifier: Locale.preferredLanguages.first ?? "zh-Hans")
        }
    }

    func words(_ chinese: String, _ english: String) -> String {
        interfaceLocale.language.languageCode?.identifier == "en" ? english : chinese
    }

    func interfaceText(_ chinese: String) -> String {
        guard interfaceLocale.language.languageCode?.identifier == "en",
              let path = Bundle.main.path(forResource: "en", ofType: "lproj"),
              let bundle = Bundle(path: path) else { return chinese }
        return bundle.localizedString(forKey: chinese, value: chinese, table: nil)
    }

    func setInterfaceLanguage(_ value: String) {
        global.interfaceLanguage = ["en", "zh"].contains(value) ? value : nil
        store.saveState(global)
    }
}

struct InterfaceLanguagePicker: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Menu {
            Picker("Language", selection: Binding(get: { model.global.interfaceLanguage ?? "system" },
                                                   set: model.setInterfaceLanguage)) {
                Text(model.words("跟随系统", "System default")).tag("system")
                Text(verbatim: "简体中文").tag("zh")
                Text(verbatim: "English").tag("en")
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(model.words("语言", "Language"), systemImage: "globe")
        }
        .help("语言 / Language")
        .accessibilityIdentifier("interface.language")
    }
}

struct FirstUseSidebar: View {
    @EnvironmentObject private var model: AppModel

    private var active: Int {
        switch model.firstUseStage {
        case .welcome, .preview: return 0
        case .configure: return 1
        case .review, .progress: return 2
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                   let logo = NSImage(contentsOf: url) {
                    Image(nsImage: logo).resizable().frame(width: 34, height: 34)
                }
                Text(verbatim: "cchouse").font(.system(size: 23, weight: .bold))
            }.padding(.bottom, 25)
            Text(model.words("设置步骤", "Setup steps"))
                .font(.caption.weight(.semibold)).foregroundStyle(Color(hex: 0xBDCAED))
            ForEach(Array([model.words("了解产品", "Welcome"), model.words("环境设置", "Configure"),
                           (model.canCreateAccount ? model.words("完成设置", "Finish setup") : model.words("准备运行环境", "Prepare runtime"))].enumerated()), id: \.offset) { index, title in
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(index == active ? Color(hex: 0xF4D6A2) : .clear)
                        Circle().strokeBorder(index == active ? Color.clear : Color(hex: 0x62738E))
                        if index < active { Image(systemName: "checkmark").font(.caption) }
                        else { Text(verbatim: "\(index + 1)").font(.caption.weight(.semibold)) }
                    }
                    .frame(width: 25, height: 25)
                    .foregroundStyle(index == active ? Color(hex: 0x292822) : .white)
                    Text(title).font(.headline)
                    Spacer()
                    if index == active { Image(systemName: "chevron.right").font(.caption2) }
                }
                .padding(10)
                .background(.white.opacity(index == active ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(index == active ? 0.18 : 0)))
            }
            Spacer(minLength: 8)
            FirstUseSidebarArtwork()
            InterfaceLanguagePicker().tint(.white).environment(\.colorScheme, .dark)
        }
        .padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .background {
            LinearGradient(colors: [Color(hex: 0x142643), Color(hex: 0x0E1D37)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(RadialGradient(colors: [Color(hex: 0x293E67), .clear], center: .topLeading,
                                        startRadius: 0, endRadius: 350))
                .ignoresSafeArea()
        }
    }
}

struct FirstUseView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var wizard: NodeWizard
    @State private var estimate: UInt64?

    private func t(_ chinese: String, _ english: String) -> String { model.words(chinese, english) }
    private var restoring: Bool { model.global.firstEnvironment?.restore == true }
    private var runtimeReady: Bool { !model.showsSetupPage }
    private var networkModeTitle: String {
        let title = NodeSheetSpec.modeOptions.first { $0.mode == wizard.netMode }?.title ?? ""
        switch wizard.netMode {
        case .fixedNode: return t(title, "Fixed proxy")
        case .hostDirect: return t(title, "Mac network")
        case .offline: return t(title, "Offline")
        }
    }

    var body: some View {
        Group {
            if model.firstUseStage == .progress || model.baseSetup.isWorking {
                BaseSetupView(setup: model.baseSetup, backToReview: model.returnToFirstUseReview)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch model.firstUseStage {
                        case .welcome: welcome
                        case .configure: configure
                        case .review: review
                        case .preview: SampleWorkspaceView { model.firstUseStage = .welcome }
                        case .progress: EmptyView()
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: 744, alignment: .leading)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .accessibilityIdentifier("first-use")
        .task(id: model.firstUseStage) {
            guard model.firstUseStage == .review, !runtimeReady else { return }
            estimate = nil
            estimate = await model.baseSetup.estimatedDownloadBytes()
        }
    }

    private func heading(_ title: String, _ description: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title.bold()).foregroundStyle(Palette.ink)
            Text(description).font(.body).foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var welcome: some View {
        Group {
            Label(t("欢迎使用 cchouse", "Welcome to cchouse"), systemImage: "laptopcomputer")
                .font(.subheadline.weight(.semibold)).foregroundStyle(Palette.ink2)
            heading(t("给每个 Claude 账号一个独立空间", "A separate space for each Claude account"),
                    t("一个「环境」就是运行在你 Mac 上的一台独立虚拟机，有自己的浏览器和终端。工作号和个人号可以分别登录，切换时各自保留登录状态。",
                      "An environment is a virtual machine on your Mac with its own browser and terminal. Sign in to work and personal accounts separately and keep both sessions when you switch."))
            FirstUseArtwork(personal: t("个人", "Personal"), work: t("工作", "Work"))
            VStack(alignment: .leading, spacing: 8) {
                Text(t("第一次使用怎么开始？", "How do I get started?")).font(.headline)
                Text(runtimeReady
                       ? t("运行环境已经准备好。给环境起名并选择联网方式，即可创建第一个环境。", "The runtime is ready. Name your first environment and choose how it connects to get started.")
                       : t("先给环境起名，再选择联网方式。首次使用需要下载 Linux 系统、内置浏览器和 Claude Code，以后添加账号可以复用这些组件。最后一步会显示下载大小，由你决定何时开始。",
                           "Name the environment and choose how it connects. The first setup downloads Linux, the built-in browser and Claude Code. Future accounts reuse these components. Review the size before deciding when to download."))
                    .font(.body).foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
                Button(t("预览示例工作区", "Preview a sample workspace")) { model.firstUseStage = .preview }
                    .buttonStyle(.ccLink)
            }
            HStack {
                Button(t("从备份恢复", "Restore from backup")) { reviewIntent(restore: true) }.buttonStyle(.cc).accessibilityIdentifier("first-use.restore")
                Spacer()
                Button(model.global.firstEnvironment == nil ? t("设置第一个环境", "Set up my first environment") : t("继续设置", "Continue setup")) {
                    model.rememberFirstUse(restore: false)
                    model.firstUseStage = .configure
                }.buttonStyle(.ccPrimary)
            }
        }
    }

    @ViewBuilder private var configure: some View {
        heading(t("设置第一个环境", "Set up your first environment"),
                runtimeReady
                    ? t("运行环境已准备好，设置后即可创建，无需重新下载。", "The runtime is ready. Set up your first environment without another download.")
                    : t("选择网络方式后，还可以在下载前核对设置。", "Choose how this environment connects, then review your settings before downloading."))
        NodeSheetPage(wizard: wizard).content
        if wizard.phase == .edit && wizard.netMode == .hostDirect {
            Text(t("与这台 Mac 共用出口 IP。", "Shares this Mac’s public IP.")).foregroundStyle(.secondary)
        }
        HStack {
            Button(t("返回", "Back")) {
                wizard.returnToEdit()
                model.rememberFirstUse(restore: false)
                model.firstUseStage = .welcome
            }.buttonStyle(.cc)
            Spacer()
            switch wizard.phase {
            case .edit where wizard.createsWithoutNode, .passed:
                Button(t("核对设置", "Review setup")) { reviewIntent(restore: false) }
                    .buttonStyle(.ccPrimary).disabled(wizard.nameError != nil)
            case .edit:
                Button(t("检测节点", "Check proxy")) { wizard.runCheck() }
                    .buttonStyle(.ccPrimary).disabled(wizard.validationError != nil || !wizard.dialReady)
            case .failed:
                Button(t("重新设置", "Edit settings")) { wizard.returnToEdit() }.buttonStyle(.cc)
            default: EmptyView()
            }
        }
        .onChange(of: wizard.name) { model.rememberFirstUse(restore: false) }
        .onChange(of: wizard.netMode) { model.rememberFirstUse(restore: false) }
    }

    private func reviewIntent(restore: Bool) {
        model.rememberFirstUse(restore: restore)
        model.firstUseStage = .review
    }

    private var review: some View {
        Group {
            heading(runtimeReady ? t("核对环境设置", "Review environment settings") : t("核对运行环境", "Review runtime setup"),
                    runtimeReady
                        ? t("运行环境已经就绪，确认后即可继续。", "The runtime is ready. Confirm your settings to continue.")
                        : t("Linux 系统、内置浏览器和 Claude Code 只需在这台 Mac 上准备一次。下载支持暂停和继续。",
                            "Prepare Linux, the built-in browser and Claude Code once on this Mac. You can pause and resume the download."))
            if restoring {
                LabeledContent(t("完成后", "Next"), value: t("从备份恢复为新环境", "Restore a new environment from backup"))
            } else {
                LabeledContent(t("环境名称", "Environment name"), value: wizard.displayName)
                LabeledContent(t("联网方式", "Network"), value: networkModeTitle)
            }
            if runtimeReady {
                LabeledContent(t("运行环境", "Runtime"), value: t("已就绪，无需重新下载", "Ready — no download needed"))
            } else {
                LabeledContent(t("预计下载", "Estimated download"), value: estimate.map {
                    ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .decimal)
                } ?? (model.baseSetup.manifest == nil ? t("组件清单不可用", "Component manifest unavailable") : t("正在读取组件清单…", "Reading component manifest…")))
            }
            HStack {
                Button(t("返回", "Back")) {
                    if !restoring { wizard.returnToEdit() }
                    model.firstUseStage = restoring ? .welcome : .configure
                }.buttonStyle(.cc)
                Button(runtimeReady ? t("稍后设置", "Set up later") : t("稍后下载", "Download later")) { model.firstUseStage = .welcome }.buttonStyle(.cc)
                Spacer()
                Button(runtimeReady ? (restoring ? t("选择备份", "Choose backup") : t("创建环境", "Create environment")) : t("开始下载", "Start download")) {
                    model.confirmFirstUse()
                }.buttonStyle(.ccPrimary).accessibilityIdentifier("first-use.confirm")
            }
        }
    }

}
