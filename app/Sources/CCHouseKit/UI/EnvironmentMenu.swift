import AppKit
import CCHCore

/// Built on each open. Bind actions to the actual runtimes, never to changing list indices.
@MainActor
final class EnvironmentMenu: NSObject, NSMenuDelegate {
    enum Icon: Equatable {
        case flag(String), symbol(String)

        static func derive(mode: NetworkMode, pending: Bool, location: String?) -> Self {
            switch mode {
            case .hostDirect: return .symbol("laptopcomputer")
            case .offline: return .symbol("wifi.slash")
            case .fixedNode:
                if !pending, let location, let flag = AccountStatusSpec.flag(for: location) { return .flag(flag) }
                return .symbol("network")
            }
        }
    }

    private enum Command {
        case select(AccountRuntime, Row)
        case power(wasOn: Bool)
        case action(MoreMenuSpec.Action)
        case create, restore
    }

    let menu = NSMenu()
    private let model: AppModel
    private let current: AccountRuntime

    init(model: AppModel, current: AccountRuntime, cliInstalled: Bool? = nil) {
        self.model = model
        self.current = current
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
        let others = model.runtimes.filter { $0 !== current }
        if !others.isEmpty {
            menu.addItem(.sectionHeader(title: "其他环境"))
            for target in others {
                let row = Row(target)
                let item = add(row.name, .select(target, row))
                item.attributedTitle = row.title(highlighted: false)
                item.toolTip = row.name
                item.setAccessibilityLabel("\(row.name)，\(row.status.menuText)")
            }
            menu.addItem(.sectionHeader(title: "当前环境"))
        }

        let spec = model.moreMenuSpec(for: current, cliInstalled: cliInstalled)
        let header = SidebarRow.headerStatus(in: spec)
        if let header { menu.addItem(withTitle: header, action: nil, keyEquivalent: "").isEnabled = false }
        let power = current.powerControl
        let toggle = add(PowerControlSpec.title(power.vmState), .power(wasOn: power.isOn))
        toggle.isEnabled = power.toggleRefusal == nil
        toggle.toolTip = power.toggleRefusal
        if power.toggleRefusal != header { setReason(power.toggleRefusal, on: toggle) }

        let management = NSMenu(title: "管理环境")
        management.autoenablesItems = false
        management.delegate = self
        for action in [.restart] + MoreMenuSpec.managementActions {
            guard let item = spec.item(for: action) else { continue }
            let entry = add(item.menuTitle, .action(action), to: action == .restart ? menu : management)
            entry.isEnabled = item.isEnabled
            entry.toolTip = item.action == .copyCommand ? current.id.cliAttachCommand : item.disabledReason
            setReason(MoreMenu.menuSubtitle(for: item, headerStatus: header), on: entry)
            if item.danger && item.isEnabled {
                destructiveItem = entry
                setDestructiveTitle(entry, highlighted: false)
            }
        }
        menu.addItem(withTitle: management.title, action: nil, keyEquivalent: "").submenu = management
        menu.addItem(.separator())
        add("新建环境", .create).isEnabled = model.canCreateAccount
        add("从备份恢复", .restore).isEnabled = model.canCreateAccount
    }

    private func setReason(_ reason: String?, on item: NSMenuItem) {
        guard let reason else { return }
        if #available(macOS 14.4, *) { item.subtitle = reason }
        else { item.title += "（\(reason)）" }
    }

    private func add(_ title: String, _ command: Command, to parent: NSMenu? = nil) -> NSMenuItem {
        let item = (parent ?? menu).addItem(withTitle: title, action: #selector(run(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        return item
    }

    @objc private func run(_ item: NSMenuItem) {
        guard item.isEnabled, model.canPresentGlobalSheet, model.selected === current,
              let command = item.representedObject as? Command else { return }
        switch command {
        case .select(let target, _):
            guard model.runtime(target.id) === target else { return }
            model.selectedID = target.id
        case .power(let wasOn):
            guard current.powerControl.isOn == wasOn, current.powerControl.toggleRefusal == nil else { return }
            model.powerToggle(current)
        case .action(let action):
            guard model.moreMenuSpec(for: current).item(for: action)?.isEnabled == true else { return }
            model.performMoreMenuAction(action, for: current)
        case .create: model.newAccount()
        case .restore: model.restoreBackup()
        }
    }

    private weak var highlightedRow: NSMenuItem?
    private weak var destructiveItem: NSMenuItem?

    private func setDestructiveTitle(_ item: NSMenuItem, highlighted: Bool) {
        item.attributedTitle = NSAttributedString(string: item.title, attributes: [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: highlighted ? NSColor.white : NSColor.systemRed
        ])
    }

    func menu(_ menu: NSMenu, willHighlight highlighted: NSMenuItem?) {
        if let destructiveItem, menu === destructiveItem.menu {
            setDestructiveTitle(destructiveItem, highlighted: highlighted === destructiveItem)
            return
        }
        if let old = highlightedRow, case .select(_, let row) = old.representedObject as? Command {
            old.attributedTitle = row.title(highlighted: false)
        }
        highlightedRow = nil
        if let highlighted, case .select(_, let row) = highlighted.representedObject as? Command {
            highlighted.attributedTitle = row.title(highlighted: true)
            highlightedRow = highlighted
        }
    }

    /// Native attributed titles keep AppKit's menu tracking, keyboard navigation and accessibility.
    private struct Row {
        let name: String
        let icon: Icon
        let status: AccountStatusSpec

        @MainActor init(_ target: AccountRuntime) {
            name = target.config.displayName
            status = target.accountStatus
            let running = target.vmState == .running
            let mode = running ? target.bootedMode ?? target.mode : target.mode
            let probe = running ? target.displayedProbe : target.config.lastProbe
            icon = Icon.derive(mode: mode, pending: NodeWizard.needsBinding(target), location: probe?.location)
        }

        private static let secondary = NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let value: CGFloat = dark ? 0.60 : 0.45
            return NSColor(srgbRed: value, green: value, blue: value, alpha: 1)
        }

        func title(highlighted: Bool) -> NSAttributedString {
            let ink = highlighted ? NSColor.white : Self.secondary
            let font = NSFont.menuFont(ofSize: 0)
            let nameX: CGFloat = 26, rightX: CGFloat = 214, gap: CGFloat = 14
            let result = NSMutableAttributedString()
            switch icon {
            case .flag(let flag): result.append(NSAttributedString(string: flag))
            case .symbol(let symbol): result.append(attachment(symbol, size: 12, color: ink, offset: -2))
            }
            let suffix = NSMutableAttributedString()
            if status.dot != .neutral {
                suffix.append(attachment("circle.fill", size: 6, color: status.dot.statusBarColor, offset: 1.5))
                suffix.append(NSAttributedString(string: " "))
            }
            suffix.append(NSAttributedString(string: status.menuText, attributes: [.foregroundColor: ink]))
            suffix.addAttribute(.font, value: font, range: NSRange(location: 0, length: suffix.length))
            let available = rightX - nameX - gap - ceil(suffix.size().width)
            // Tabs and line breaks in a saved name must not create extra columns or rows.
            var display = name.components(separatedBy: CharacterSet.newlines.union(.controlCharacters))
                .joined(separator: " ")
            func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
            if width(display) > available {
                while !display.isEmpty && width(display + "…") > available { display.removeLast() }
                display += "…"
            }
            result.append(NSAttributedString(string: "\t" + display + "\t"))
            result.append(suffix)
            let style = NSMutableParagraphStyle()
            style.tabStops = [NSTextTab(textAlignment: .left, location: nameX),
                              NSTextTab(textAlignment: .right, location: rightX)]
            result.addAttributes([.font: font, .paragraphStyle: style], range: NSRange(location: 0, length: result.length))
            return result
        }

        private func attachment(_ symbol: String, size: CGFloat, color: NSColor, offset: CGFloat) -> NSAttributedString {
            let config = NSImage.SymbolConfiguration(pointSize: size, weight: .regular)
                .applying(.init(paletteColors: [color]))
            guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return NSAttributedString(string: "") }
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = CGRect(origin: CGPoint(x: 0, y: offset), size: image.size)
            return NSAttributedString(attachment: attachment)
        }
    }
}
