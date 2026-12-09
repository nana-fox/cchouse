import Foundation

struct OnboardingSpec: Equatable, Encodable {
    enum Slide: String, CaseIterable, Identifiable, Codable {
        case isolation
        case network
        case start

        var id: String { rawValue }

        var tabTitle: String {
            switch self {
            case .isolation: return "多开不串号"
            case .network: return "网络怎么选"
            case .start: return "怎么开始用"
            }
        }
    }

    enum Surface: String, CaseIterable, Codable {
        case setup
        case welcome
        case guideSheet
    }

    struct Bullet: Equatable, Encodable {
        let icon: String
        let title: String
        let detail: String
    }

    struct NetworkCard: Equatable, Encodable {
        let title: String
        let badge: String
        let detail: String
        let recommended: Bool
    }

    static let pageCardWidth: CGFloat = 520
    static let sheetTitle = "使用说明"
    static let fullDocsTitle = "完整说明"
    static let dismissTitle = "好"
    static let restoreTitle = "从备份恢复…"
    static let newAccountTitle = "新建账号"
    static let websiteURL = URL(string: "https://cchouse.app")!

    let surface: Surface
    let slide: Slide
    let headline: String
    let lead: String
    let bullets: [Bullet]
    let networkCards: [NetworkCard]
    let footnote: String?
    let primaryActionTitle: String?
    let secondaryActionTitle: String?
    let docsLinkTitle: String?

    static func derive(surface: Surface, slide: Slide) -> Self {
        let primary: String?
        let secondary: String?
        let docsLink: String?
        switch surface {
        case .setup:
            primary = nil
            secondary = nil
            docsLink = nil
        case .welcome:
            primary = newAccountTitle
            secondary = restoreTitle
            docsLink = nil
        case .guideSheet:
            primary = dismissTitle
            secondary = nil
            docsLink = fullDocsTitle
        }

        switch slide {
        case .isolation:
            return Self(
                surface: surface,
                slide: slide,
                headline: "多个 Claude 账号，同时在线不串号",
                lead: "每个账号都有自己的浏览器、终端和登录状态，互不影响。",
                bullets: [
                    .init(icon: "person.2.crop.square.stack", title: "独立登录",
                          detail: "各自保存网页与终端登录状态，随时切换不用退出重登。"),
                    .init(icon: "network.badge.shield.half.filled", title: "独立网络",
                          detail: "各用各的代理 IP；代理一旦断开就自动暂停联网，不漏本机 IP。"),
                    .init(icon: "folder.badge.gearshape", title: "文件隔离",
                          detail: "只能访问你添加的项目文件夹，碰不到电脑里的其他私人文件。"),
                ],
                networkCards: [],
                footnote: nil,
                primaryActionTitle: primary,
                secondaryActionTitle: secondary,
                docsLinkTitle: docsLink
            )
        case .network:
            return Self(
                surface: surface,
                slide: slide,
                headline: "选一种联网方式",
                lead: "新建账号时，按你手头的情况选择即可：",
                bullets: [],
                networkCards: [
                    .init(title: "独立代理", badge: "推荐",
                          detail: "每个账号走你自己的代理，IP 互相独立。代理断开时自动暂停联网，不会改用本机网络。",
                          recommended: true),
                    .init(title: "本机网络", badge: "免设置",
                          detail: "不用任何代理设置，直接用这台 Mac 的网络。多个账号会共用同一个 IP。",
                          recommended: false),
                ],
                footnote: "也可以先选「离线」，以后再随时绑定代理。",
                primaryActionTitle: primary,
                secondaryActionTitle: secondary,
                docsLinkTitle: docsLink
            )
        case .start:
            return Self(
                surface: surface,
                slide: slide,
                headline: "建好后这样用",
                lead: "账号创建后会自动启动，网页对话和终端写代码都能直接开始：",
                bullets: [
                    .init(icon: "safari", title: "浏览器",
                          detail: "在顶部「浏览器」页直接登录 claude.ai 对话。"),
                    .init(icon: "terminal", title: "终端",
                          detail: "在「概览」添加项目文件夹，切到「终端」输入 claude。"),
                    .init(icon: "apple.terminal", title: "外部终端",
                          detail: "可选在偏好设置（⌘,）启用终端命令，在项目目录直接运行 cch claude。"),
                ],
                networkCards: [],
                footnote: nil,
                primaryActionTitle: primary,
                secondaryActionTitle: secondary,
                docsLinkTitle: docsLink
            )
        }
    }
}
