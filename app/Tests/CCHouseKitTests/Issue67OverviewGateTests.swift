import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

/// Issue #67 (#50): 概览's write controls follow the account's lifecycle refusal. Checked on the real
/// WorkspaceView through its accessibility tree (enabled state, help text, press), not on source text.
@MainActor
final class Issue67OverviewGateTests: XCTestCase {
    private var root: URL!
    private var model: AppModel!
    private var window: NSWindow?

    private func prepareModel(mode: NetworkMode) throws {
        _ = NSApplication.shared
        // Short root under /tmp: control.sock must fit a unix socket path.
        root = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch67-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let store = AccountStore(paths: paths)
        try store.prepareDirectories()
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let proxy: AccountConfig.Proxy? = mode == .fixedNode
            ? .init(mode: "single", proto: "socks5", endpointLabel: "example.invalid:1080", keychainRef: "fixture") : nil
        var config = AccountConfig(id: AccountID("audit")!, displayName: "示例账号", macAddress: "02:11:22:33:44:55",
                                   cpus: 2, memoryMiB: 2048, network: mode, proxy: proxy, machineIdB64: "AAAA")
        config.sharedFolders = [.init(id: "project", hostPath: project.path, guestMount: "/home/claude/share/project")]
        try store.save(config)
        model = try AppModel(paths: paths)
    }

    override func tearDown() {
        setAssistiveClient(false)
        window?.contentView = nil
        window?.close()
        model?.shutdownControl()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    func testEmptyOverviewOpensExtensionsWithoutASidebarGroup() throws {
        try prepareModel(mode: .offline)
        let rt = try XCTUnwrap(model.selected)
        XCTAssertFalse(model.sidebarExtensions(for: rt, services: model.sidebarServices(for: rt)).hasRows)
        let host = show(WorkspaceView(rt: rt))
        let browse = try button("浏览扩展", in: host)
        XCTAssertTrue(browse.isEnabled)
        XCTAssertTrue(browse.press())
        guard case .extensions? = model.sheet else { return XCTFail("Expected extension management") }
    }

    func testResetPermitDisablesOverviewWritesAndKeepsReadsUntilItFinishes() throws {
        try prepareModel(mode: .offline)
        let rt = try XCTUnwrap(model.selected)
        let permit = try XCTUnwrap(rt.beginOperation(.reset))
        let refusal = try XCTUnwrap(rt.lifecycleRefusal)
        let host = show(WorkspaceView(rt: rt))

        for label in ["添加", "绑定网络"] {
            let control = try button(label, in: host)
            XCTAssertFalse(control.isEnabled, "\(label) is writable while upgrading")
            XCTAssertEqual(control.help, refusal, "\(label) does not say why it is unavailable")
            _ = control.press()
        }
        // An enabled press would only reach the backend's second line of defence: a toast, an error or a dropped sheet.
        XCTAssertNil(model.toast, "a control still reached the backend refusal")
        XCTAssertNil(model.dialog)
        XCTAssertNil(model.sheet)
        XCTAssertTrue(try button("复制路径", in: host).isEnabled, "read-only copy path must stay usable")

        rt.finishOperation(permit)
        XCTAssertNil(rt.lifecycleRefusal)
        settle(host)
        for label in ["添加", "绑定网络", "复制路径"] {
            let control = try button(label, in: host)
            XCTAssertTrue(control.isEnabled, "\(label) stays disabled after the upgrade finished")
            XCTAssertNotEqual(control.help, refusal, label)
        }
        // 绑定网络 is the one write safe to press here (添加 would open the real folder chooser).
        XCTAssertTrue(try button("绑定网络", in: host).press())
        guard case .replaceNode(let target)? = model.sheet else { return XCTFail("绑定网络 did not open the node sheet") }
        XCTAssertTrue(target === rt)
    }

    func testResetPermitDisablesFixedNodeProbeControl() throws {
        try prepareModel(mode: .fixedNode)
        let rt = try XCTUnwrap(model.selected)
        let permit = try XCTUnwrap(rt.beginOperation(.reset))
        let refusal = try XCTUnwrap(rt.lifecycleRefusal)
        // Mount the control used by the online fixed-node card without starting a VM or probing a node.
        let host = show(NodeProbeButton(rt: rt))
        let probe = try button("检测", in: host)
        XCTAssertFalse(probe.isEnabled)
        XCTAssertEqual(probe.help, refusal)
        _ = probe.press()
        XCTAssertNil(model.toast, "a disabled probe reached the runtime action")
        XCTAssertNil(model.dialog, "a disabled probe must not show an error")
        XCTAssertFalse(rt.checking)

        rt.finishOperation(permit)
        settle(host)
        let availableProbe = try button("检测", in: host)
        XCTAssertTrue(availableProbe.isEnabled)
        XCTAssertNotEqual(availableProbe.help, refusal)
        XCTAssertTrue(availableProbe.press())
        guard case .error(let message)? = model.dialog else { return XCTFail("Expected a persistent probe error") }
        XCTAssertEqual(message, "请先启动环境，再检测网络。")
        XCTAssertNil(model.toast)
    }

    // MARK: rendering and accessibility

    private func show<V: View>(_ view: V) -> NSView {
        // SwiftUI builds its accessibility tree only once an assistive client asks for one.
        setAssistiveClient(true)
        let host = NSHostingView(rootView: AnyView(view.environmentObject(model).environment(\.colorScheme, .light)))
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 720, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        self.window = window
        host.frame = CGRect(x: 0, y: 0, width: 720, height: 600)
        settle(host)
        return host
    }

    /// The AppKit attribute an assistive app sets (the modern protocol has no setter on NSApplication).
    private func setAssistiveClient(_ on: Bool) {
        _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber, with: "AXEnhancedUserInterface")
    }

    private func settle(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
    }

    /// SwiftUI's nodes answer the NSAccessibility methods without declaring the protocol: call them dynamically.
    private struct Control {
        let node: AnyObject
        var role: NSAccessibility.Role? { node.accessibilityRole?() }
        var label: String? { node.accessibilityLabel?() ?? node.accessibilityTitle?() }
        var isEnabled: Bool { node.isAccessibilityEnabled?() ?? false }
        var help: String? { node.accessibilityHelp?() }
        var children: [AnyObject] { (node.accessibilityChildren?() ?? []).map { $0 as AnyObject } }
        @discardableResult func press() -> Bool { node.accessibilityPerformPress?() ?? false }
    }

    private func button(_ label: String, in host: NSView) throws -> Control {
        var found: [Control] = []
        func visit(_ control: Control, depth: Int) {
            guard depth < 40 else { return }
            if control.role == .button, [control.label, control.help].contains(where: { $0?.contains(label) == true }) { found.append(control) }
            for child in control.children { visit(Control(node: child), depth: depth + 1) }
        }
        visit(Control(node: host), depth: 0)
        XCTAssertEqual(found.count, 1, "expected exactly one \(label) button")
        return try XCTUnwrap(found.first, label)
    }
}
