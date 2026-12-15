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

        func stepping(by delta: Int) -> Self {
            let all = Self.allCases
            guard let index = all.firstIndex(of: self) else { return self }
            let next = min(max(index + delta, 0), all.count - 1)
            return all[next]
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
    static let websiteURL = URL(string: "https://cchouse.app/docs/")!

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
                lead: "",
                bullets: [
                    .init(icon: "person.2.crop.square.stack", title: "独立登录",
                          detail: "各自保存网页与终端登录状态，切换不用重登。"),
                    .init(icon: "network.badge.shield.half.filled", title: "独立网络",
                          detail: "支持为每个账号单独设置出口，断开时自动暂停联网。"),
                    .init(icon: "folder.badge.gearshape", title: "文件隔离",
                          detail: "仅可读写你授权的项目文件夹。"),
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
                lead: "",
                bullets: [],
                networkCards: [
                    .init(title: "独立网络", badge: "推荐",
                          detail: "每个账号可单独设置出口，请核对 IP；断开时暂停联网。",
                          recommended: true),
                    .init(title: "本机网络", badge: "免设置",
                          detail: "直接通过这台 Mac 上网，共用出口 IP。",
                          recommended: false),
                ],
                footnote: "也可先选「离线」，稍后再绑定网络。",
                primaryActionTitle: primary,
                secondaryActionTitle: secondary,
                docsLinkTitle: docsLink
            )
        case .start:
            return Self(
                surface: surface,
                slide: slide,
                headline: "建好后这样用",
                lead: "创建后自动启动，联网后可在浏览器或终端登录。",
                bullets: [
                    .init(icon: "safari", title: "浏览器",
                          detail: "在「浏览器」页登录 claude.ai。"),
                    .init(icon: "terminal", title: "终端",
                          detail: "添加项目文件夹后，在「终端」输入 claude。"),
                    .init(icon: "apple.terminal", title: "外部终端",
                          detail: "在偏好设置启用命令行后，可在 Mac 终端运行 cch claude。"),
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
