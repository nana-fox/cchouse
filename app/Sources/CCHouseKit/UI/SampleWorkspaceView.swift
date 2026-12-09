import SwiftUI

/// Interactive fixtures for the welcome flow. All three tabs share only this view's local state.
struct SampleWorkspaceView: View {
    @EnvironmentObject private var model: AppModel
    @State private var tab: AppModel.Tab = .overview
    @State private var openedBrief = false
    @State private var listedFiles = false
    @State private var expandedProject = false
    var back: () -> Void

    private func t(_ chinese: String, _ english: String) -> String { model.words(chinese, english) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(t("示例工作区", "Sample workspace")).font(.title.bold())
                Spacer()
                Button(action: back) {
                    Label(t("返回设置助理", "Back to setup"), systemImage: "chevron.left")
                }.buttonStyle(.cc).accessibilityIdentifier("sample.back")
            }
            Text(t("在「工作」环境里试用浏览器、终端和项目文件夹。示例在本地运行，无需下载或登录。",
                   "Explore the browser, terminal and project folder in the Work environment. This local demo needs no download or sign-in."))
                .foregroundStyle(Palette.ink2).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "briefcase.fill").font(.title3)
                        .frame(width: 36, height: 36).background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(t("工作", "Work")).font(.headline)
                        Text(t("独立账号环境", "Isolated environment")).font(.caption).foregroundStyle(.white.opacity(0.78))
                    }
                    Spacer()
                    Label(t("独立代理", "Dedicated proxy"), systemImage: "network").font(.callout)
                }
                .padding(16).foregroundStyle(.white)
                .background(LinearGradient(colors: [Color(hex: 0x1D3656), Color(hex: 0x304E6A)],
                                           startPoint: .leading, endPoint: .trailing))
                HStack(spacing: 8) {
                    ForEach(AppModel.Tab.allCases) { item in
                        Button(tabTitle(item)) { tab = item }
                            .buttonStyle(.plain).font(.headline)
                            .padding(.horizontal, 12).padding(.vertical, 5)
                            .background(item == tab ? Palette.accentSoft : .clear, in: Capsule())
                            .foregroundStyle(item == tab ? Palette.accent : Palette.ink2)
                            .accessibilityAddTraits(item == tab ? .isSelected : [])
                            .accessibilityIdentifier("sample.tab." + item.rawValue)
                    }
                }.padding(10)
                Divider()
                Group {
                    switch tab {
                    case .overview: overview
                    case .browser: browser
                    case .terminal: terminal
                    }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.canvas)
            }
            .background(Palette.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Palette.hairline2))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tabTitle(_ item: AppModel.Tab) -> String {
        switch item {
        case .overview: return t("概览", "Overview")
        case .browser: return t("浏览器", "Browser")
        case .terminal: return t("终端", "Terminal")
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                entry(.browser, title: t("打开 Claude 网页", "Open Claude web"),
                      subtitle: t("查看项目简报", "Read the project brief"))
                entry(.terminal, title: t("打开终端", "Open terminal"),
                      subtitle: t("浏览项目文件", "Explore project files"))
            }
            VStack(alignment: .leading, spacing: 10) {
                Button { expandedProject.toggle() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill").foregroundStyle(Palette.accent).font(.title3)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(t("项目文件夹", "Project folder")).font(.headline)
                            Text(verbatim: "launch-notes").font(.callout.monospaced()).foregroundStyle(Palette.ink2)
                        }
                        Spacer()
                        Image(systemName: expandedProject ? "chevron.down" : "chevron.right")
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("sample.project")
                if expandedProject {
                    Divider()
                    Label("brief.md", systemImage: "doc.text")
                    Label("checklist.md", systemImage: "checklist")
                }
            }
            .padding(14).background(Palette.cardSurface, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func entry(_ target: AppModel.Tab, title: String, subtitle: String) -> some View {
        let web = target == .browser
        return Button { tab = target } label: {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: web ? "safari" : "terminal").font(.system(size: 16, weight: .medium))
                    Text(verbatim: web ? "Claude" : "$ ls")
                        .font(web ? .system(size: 26, design: .serif) : .system(size: 22, design: .monospaced))
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .foregroundStyle(Color(hex: web ? 0x5E3F32 : 0xC3EADA))
                .background(LinearGradient(colors: web ? [Color(hex: 0xF6EBDE), Color(hex: 0xEBD2BF)] :
                                                            [Color(hex: 0x1D3445), Color(hex: 0x152635)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
                VStack(alignment: .leading, spacing: 4) {
                    HStack { Text(title).font(.headline); Spacer(); Image(systemName: "arrow.up.right") }
                    Text(subtitle).font(.caption).foregroundStyle(Palette.ink2)
                }.padding(12)
            }
            .background(Palette.cardSurface).clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("sample." + target.rawValue)
    }

    private var browser: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("claude.ai", systemImage: "lock.fill")
                .font(.caption).foregroundStyle(Palette.ink2).padding(10)
                .frame(maxWidth: .infinity).background(Palette.controlSurface)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: "Claude").font(.system(size: 28, design: .serif))
                Text(t("示例对话 · 发布计划", "Sample conversation · Launch plan")).foregroundStyle(Palette.ink2)
                if openedBrief {
                    Text(t("帮我整理一份发布清单。", "Help me put together a launch checklist."))
                        .padding(10).background(Palette.accentSoft, in: RoundedRectangle(cornerRadius: 10))
                    Text(t("先确认发布范围，再完成测试，最后整理更新说明。可以在 checklist.md 中逐项勾选。",
                           "Confirm the scope, finish testing, then write the release notes. Track each step in checklist.md."))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Button(t("查看示例对话", "View sample conversation")) { openedBrief = true }
                        .buttonStyle(.cc).accessibilityIdentifier("sample.browser.example")
                }
            }.padding(18)
        }.background(Palette.cardSurface, in: RoundedRectangle(cornerRadius: 10))
    }

    private var terminal: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(t("终端 · 工作", "Terminal · Work"), systemImage: "terminal")
                .font(.headline).foregroundStyle(.white.opacity(0.75))
            Divider().overlay(.white.opacity(0.2))
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "$ pwd")
                Text(verbatim: "/home/demo/launch-notes").foregroundStyle(Color(hex: 0xA6D6C2))
                if listedFiles {
                    Text(verbatim: "$ ls")
                    Text(verbatim: "brief.md    checklist.md").foregroundStyle(Color(hex: 0xA6D6C2))
                }
            }.font(.body.monospaced())
            if !listedFiles {
                Button(t("运行示例命令 ls", "Run sample command ls")) { listedFiles = true }
                    .buttonStyle(.cc).environment(\.colorScheme, .dark).accessibilityIdentifier("sample.terminal.example")
            }
        }
        .padding(18).frame(maxWidth: .infinity, minHeight: 188, alignment: .topLeading)
        .foregroundStyle(.white).background(Color(hex: 0x182936), in: RoundedRectangle(cornerRadius: 10))
    }
}
