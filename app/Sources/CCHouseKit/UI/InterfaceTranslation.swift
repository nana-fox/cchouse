import Foundation
import CCHCore

/// Translates presentation strings only. Template arguments (names, paths, versions and IPs)
/// remain opaque; only the explicitly listed diagnostic/template fields are translated again.
@MainActor
enum InterfaceTranslation {
    @MainActor private final class Catalog {
        let strings: [String: String]
        let templates: [Template]

        init(strings: [String: String]) {
            self.strings = strings
            templates = strings.filter { legacyDiagnosticKeys.contains($0.key) }
                .compactMap { Template(key: $0.key, value: $0.value) }
                .sorted { $0.literalCount > $1.literalCount }
        }
    }

    private struct Template {
        let key: String
        let value: String
        let pattern: NSRegularExpression
        let literalCount: Int

        init?(key: String, value: String) {
            let parts = key.components(separatedBy: "%@")
            guard parts.count > 1, parts.count <= 9 else { return nil }
            literalCount = parts.joined().count
            guard literalCount >= 2,
                  let pattern = try? NSRegularExpression(pattern: "\\A" + parts.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "(.*?)") + "\\z",
                                                         options: [.dotMatchesLineSeparators]) else { return nil }
            self.key = key
            self.value = value
            self.pattern = pattern
        }
    }

    private static var byURL: [URL: Catalog] = [:]
    private static var byData: [Data: Catalog] = [:]

    static func current(_ text: String) -> String {
        if let model = AppModel.shared { return model.interfaceText(text) }
        guard Locale.preferredLanguages.first?.hasPrefix("en") == true else { return text }
        return english(text, bundle: .main)
    }

    static func currentFormat(_ key: String, arguments: [String]) -> String {
        format(current(key), arguments: arguments)
    }

    static func layoutRefusal(_ refusal: DataLayout.Refusal, localize: (String) -> String) -> String {
        func message(_ key: String, _ arguments: String...) -> String { format(localize(key), arguments: arguments) }
        switch refusal {
        case .legacyCLI(let root, _), .unmarked(let root):
            return message("此目录含旧版或未知数据，请移走后重新打开。\n%@", root)
        case .unsupportedVersion(let root, let version):
            return message("数据目录「%@」的布局版本是「%@」，当前 cchouse 只认识版本 %@。请使用匹配版本的 cchouse，或先备份移走该目录。", root, version, DataLayout.currentVersion)
        case .notDirectory(let root):
            return message("数据目录「%@」不是文件夹，cchouse 无法启动。", root)
        case .io(let root, let reason):
            return message("无法检查数据目录「%@」：%@", root, reason)
        }
    }

    static func folderWarning(_ warning: FolderPolicy.Warning, localize: (String) -> String) -> String {
        switch warning {
        case .sensitive(let name):
            return format(localize("「%@」存放密钥或凭据，共享后账号环境可直接读取。确定要共享吗？"), arguments: [name])
        default:
            return localize(warning.message)
        }
    }

    static func english(_ text: String, bundle: Bundle) -> String {
        guard let language = bundle.url(forResource: "en", withExtension: "lproj"),
              let catalog = catalog(at: language.appendingPathComponent("Localizable.strings")) else { return text }
        return render(text, catalog: catalog, depth: 0)
    }

    /// Use before interpolation for newly authored UI messages.
    nonisolated static func format(_ template: String, arguments: [String]) -> String {
        let placeholders = try! NSRegularExpression(pattern: "%([1-9][0-9]*\\$)?@")
        let matches = placeholders.matches(in: template, range: NSRange(template.startIndex..., in: template))
        var result = template
        for (offset, match) in matches.enumerated().reversed() {
            let numbered = Range(match.range(at: 1), in: template).map { String(template[$0].dropLast()) }.flatMap(Int.init)
            let index = numbered.map { $0 - 1 } ?? offset
            guard arguments.indices.contains(index), let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: arguments[index])
        }
        return result
    }

    private static func catalog(at url: URL) -> Catalog? {
        if let existing = byURL[url] { return existing }
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let existing = byData[data] { byURL[url] = existing; return existing }
        guard let strings = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: String] else { return nil }
        let catalog = Catalog(strings: strings)
        byURL[url] = catalog
        byData[data] = catalog
        return catalog
    }

    private static func render(_ text: String, catalog: Catalog, depth: Int) -> String {
        if let exact = catalog.strings[text] { return exact }
        guard depth < 4, text.utf8.count <= 32768 else { return text }
        for template in catalog.templates {
            guard let match = template.pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { continue }
            var arguments = (1..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
            for index in translatedArguments[template.key] ?? [] where arguments.indices.contains(index) {
                arguments[index] = render(arguments[index], catalog: catalog, depth: depth + 1)
            }
            return format(template.value, arguments: arguments)
        }
        if text.contains("\n") {
            return text.components(separatedBy: "\n").map { render($0, catalog: catalog, depth: depth + 1) }.joined(separator: "\n")
        }
        return text
    }

    // These captures are app-authored states/errors, never user names or paths.
    private static let translatedArguments: [String: [Int]] = [
        "「%@」未通过：%@": [0, 1],
        "中转代理：%@": [0],
        "版本 %@ · 下载缓存 %@%@": [0, 1, 2],
        "检查受限，请约 %@后再试": [0],
        "添加失败：%@": [0], "撤销失败：%@": [0], "重启失败：%@": [0],
        "启动失败：%@": [0], "输入失败：%@": [0], "导出诊断包失败：%@": [0],
        "恢复失败：%@": [0], "导出失败：%@": [0],
        "已创建，但启动失败：%@": [0], "已重置，启动失败：%@": [0],
    ]

    // Compatibility for existing raw diagnostic strings and numeric UI formatters only.
    // Account names, paths, dates and composed UI messages use explicit key + arguments.
    private static let legacyDiagnosticKeys: Set<String> = [
        "「%@」未通过：%@", "详细原因：%@", "中转代理：%@", "找不到服务器 %@",
        "保存失败：%@", "绑定代理失败：%@", "检测失败：%@", "检查失败：%@",
        "添加失败：%@", "撤销失败：%@", "重启失败：%@", "重置失败：%@", "删除失败：%@",
        "启动失败：%@", "输入失败：%@", "导出诊断包失败：%@", "恢复失败：%@", "导出失败：%@",
        "已创建，但启动失败：%@", "已重置，启动失败：%@",
        "每次测出的 IP 都不同（%@），这是轮换 IP 的代理。请换用固定 IP 的代理。",
        "测出的 IP %@ 不是公网地址，通常是本机代理软件开了 fake-ip。请关闭 fake-ip，或换用远程代理。",
        "%@ 分钟前", "%@ 分钟后重置", "%@ 小时 %@ 分后重置", "昨天 %@",
        "%@月%@日 %@:%@ 重置", "%@月%@日 %@:%@", "%@ 秒", "%@ 分钟",
    ]
}
