import AppKit
@testable import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class ProviderSnapshotTests: XCTestCase {
    private var cases: [(String, ProviderDisplay)] {
        typealias Provider = GuestPluginProtocol.Management.Provider
        let rows = [Provider(id: "a", name: "Claude Code", kind: .subscription,
                             source: .discovered, enabled: true, modelCount: 0),
                    Provider(id: "b", name: "Anthropic", kind: .api,
                             source: .configured, enabled: true, modelCount: 3)]
        let known = ProviderDirectory(models: .unknown, complete: true, total: 2, providers: rows)
        let empty = ProviderDirectory(models: .empty, complete: true, total: 0, providers: [])
        return [
            ("正在检测", .init(loading: true)),
            ("确认空", .init(directory: empty)),
            ("刷新后仍为空", .init(directory: empty, notice: "已更新")),
            ("读取不全且为空", .init(directory: .init(models: .unknown, complete: false, total: 0, providers: []))),
            ("读取不全", .init(directory: .init(models: .unknown, complete: false, total: 2, providers: rows))),
            ("识别成功", .init(directory: known)),
            ("正在刷新", .init(directory: known, loading: true)),
            ("刷新成功", .init(directory: known, notice: "已更新")),
            ("已识别后刷新失败", .init(directory: known, showingPrevious: true, notice: "刷新失败")),
            ("首次失败", .init(notice: "刷新失败")),
            ("仅 API", .init(directory: .init(models: .available, complete: true, total: 1, providers: [rows[1]]))),
            ("空列表后刷新失败，提示已消失", .init()),
            ("旧版本", .init(unsupported: true)),
            ("有兼容更新", .init(unsupported: true, updateAvailable: true)),
            ("环境组件旧", .init(unsupported: true, environmentUnsupported: true)),
            ("无法自动升级", .init(unsupported: true, environmentUnsupported: true, canAutoUpgrade: false)),
            ("无供应商但模型可用", .init(directory: .init(models: .available, complete: true, total: 0, providers: []))),
        ]
    }

    func testProviderMatrix() throws {
        var matrix = """
        # Magpie 订阅识别

        由 ProviderSnapshotTests 生成。仅在服务运行且可通信时显示。

        | 情况 | 版本提示 | 订阅状态 | 右侧操作 | 反馈 | 新接入 |
        | --- | --- | --- | --- | --- | --- |

        """
        for (name, display) in cases {
            let button = display.actionTitle ?? (display.canRefresh ? "刷新" : "转圈，禁用")
            let access = display.blocks(.init(isOn: false)) ? "识别到供应商后可接入。" : "照常"
            matrix += "| \(name) | \(display.title.isEmpty ? "—" : display.title) | \(display.subscriptionTitle ?? "—") | \(button) | \(display.notice ?? "—") | \(access) |\n"
        }
        matrix += """

        ## 控制台

        | 情况 | 提示 |
        | --- | --- |

        """
        let actions: [(String, ConsoleAction)] = [
            ("打开控制台", .open), ("正在打开…", .opening), ("旧环境，可重启更新", .restart),
            ("无法自动升级", .upgradeSystem), ("旧插件", .update), ("浏览器暂停", .failed(.paused)),
            ("浏览器不可用", .failed(.browser)), ("网页端点不可用", .failed(.endpoint)),
            ("实例已变", .failed(.stale)), ("忙", .failed(.busy))
        ]
        for (name, action) in actions { matrix += "| \(name) | \(action.hint) |\n" }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../docs/ux/matrix/providers.md").standardizedFileURL
        if ProcessInfo.processInfo.environment["CCH_UPDATE_GOLDEN"] == "1" {
            try Data(matrix.utf8).write(to: url, options: .atomic)
        } else {
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), matrix)
        }
    }

    func testRunningCardShowsOnlyPluginResultAndRecheck() throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/cch-detail-\(UUID().uuidString.prefix(12))")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let activation = PluginHostActivation(paths: paths, home: root.appendingPathComponent("home"))
        let store = AccountStore(paths: paths, secrets: MemorySecretStore(), hostActivation: activation)
        try store.prepareDirectories()
        let account = AccountConfig(id: try XCTUnwrap(AccountID("demo")), displayName: "示例环境",
                                    macAddress: "02:11:22:33:44:55", cpus: 2, memoryMiB: 2048,
                                    network: .offline, proxy: nil, machineIdB64: "AAAA")
        _ = try store.save(account)
        let model = try AppModel(paths: paths, secrets: store.secrets, hostActivation: activation)
        defer { model.shutdownControl() }
        let rt = try XCTUnwrap(model.selected)
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApp.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let facts = PluginRowSpec.Facts(phase: .running, enabled: true, toggleAllowed: true,
                                        guestReady: true, port: 12345)
        let preview = ExtensionsCard.Preview.rows([("Magpie", .derive(facts, name: "Magpie"))])
        let display = ProviderDisplay(directory: .init(models: .unknown, complete: true, total: 0, providers: []))
        let view = ProviderContent(display: display, refresh: {}) {
            ExtensionsCard(rt: rt, serviceID: "magpie", preview: preview)
        }
        let host = NSHostingView(rootView: view.environmentObject(model))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 540, height: 250),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        host.frame = window.contentLayoutRect
        var labels = Set<String>()
        func visit(_ node: AnyObject, depth: Int) {
            guard depth < 40 else { return }
            if let label = node.accessibilityLabel?() ?? node.accessibilityTitle?() { labels.insert(label) }
            let value = NSSelectorFromString("accessibilityValue")
            if let element = node as? NSObject, element.responds(to: value),
               let text = element.perform(value)?.takeUnretainedValue() as? String { labels.insert(text) }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject, depth: depth + 1) }
        }
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            labels.removeAll()
            visit(host, depth: 0)
            if labels.contains("未识别到 Claude 订阅") && labels.contains("重新识别 Claude 订阅") { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.025))
        }
        XCTAssertTrue(labels.contains("Magpie"))
        XCTAssertTrue(labels.contains("打开控制台"))
        XCTAssertTrue(labels.contains(ConsoleAction.open.hint))
        XCTAssertTrue(labels.contains("未识别到 Claude 订阅"), "缺少插件的空状态")
        XCTAssertTrue(labels.contains("重新识别 Claude 订阅"), "缺少订阅重检按钮")
        XCTAssertFalse(labels.contains("运行中 · 示例环境"))
    }

    func testWholeWindow() throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/cch-providers-\(UUID().uuidString.prefix(12))")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let home = root.appendingPathComponent("host-home")
        let activation = PluginHostActivation(paths: paths, home: home)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore(), hostActivation: activation)
        try store.prepareDirectories()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let id = try XCTUnwrap(AccountID("demo"))
        let config = AccountConfig(id: id, displayName: "示例环境", macAddress: "02:11:22:33:44:55",
                                   cpus: 2, memoryMiB: 2048, network: .fixedNode,
                                   proxy: .init(mode: "single", proto: "socks5", endpointLabel: "示例",
                                                keychainRef: AccountConfig.keychainRef(for: id)), machineIdB64: "AAAA")
        _ = try store.save(config)
        let model = try AppModel(paths: store.paths, secrets: store.secrets, hostActivation: activation)
        defer { model.shutdownControl() }
        model.selectedID = id
        let rt = try XCTUnwrap(model.selected)
        let manifest = try PluginManifest.decode(Data(#"""
        {"schema":0,"id":"magpie","name":"Magpie","version":"0.1.6069","arch":"linux-arm64",
         "entry":"bin/magpie","health":{"path":"/healthz"},"capabilities":["http"],
         "http":{"methods":["GET"],"path_prefixes":["/v1/"],"response_types":["text/plain"]}}
        """#.utf8))
        let digest = String(repeating: "a", count: 64)
        model.store.pluginLibrary?.plugins = [.init(manifest: manifest, sha256: digest, treeSHA256: digest,
                                       source: .local, now: Date())]
        var settings = AccountPluginSettings()
        settings.plugins["magpie"] = .init(enabled: false)
        try settings.write(rt.id, in: paths)
        rt.plugins.refreshListeners()
        let output = ProcessInfo.processInfo.environment["CCH_PROVIDER_SHOTS"]
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 940, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.title = "cchouse"
        defer { window.close() }
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            model.extensionsCatalog.beginSheetSession(target: rt)
            rt.config = config
            model.desktopPreview = .init(account: rt.id, installed: true, window: false)
            let states = cases.map { ($0.0, Optional($0.1), PluginPhase.running) }
                + [("服务未运行", nil, .stopped), ("环境未开", nil, .waitingVM), ("网络暂停", nil, .paused)]
            for (name, display, phase) in states {
                let facts = PluginRowSpec.Facts(phase: phase, enabled: phase != .stopped, toggleAllowed: true,
                                                guestReady: true, port: 12345, hostEligible: true,
                                                runtimeAvailability: phase == .running ? .forwarding : .unavailable)
                let card = ExtensionsCard(rt: rt, serviceID: "magpie",
                                          preview: .rows([("Magpie", .derive(facts, name: "Magpie"))]))
                let view = NavigationSplitView {
                    SidebarView().navigationSplitViewColumnWidth(min: 168, ideal: 184, max: 250)
                } detail: {
                    ScrollView {
                        Group {
                            if let display {
                                ProviderContent(display: display, refresh: {}) { card }
                            } else {
                                card
                            }
                        }
                        .frame(maxWidth: 680).padding(32).frame(maxWidth: .infinity)
                    }.background(Palette.canvas)
                }
                try render(view, name: name, dark: dark)
            }
            let app = ExtensionsSheetSpec.IndexItem(id: DesktopGuest.appID, name: DesktopAppUX.name,
                                                    version: "2.0.0", description: nil)
            let item = ExtensionsSheetSpec.IndexItem(id: "magpie", name: "Magpie", version: "0.1.6071", description: nil)
            let desktop = DesktopAppRowSpec.derive(.init(installed: true, update: true))
            let overview = NavigationSplitView {
                SidebarView().navigationSplitViewColumnWidth(min: 168, ideal: 184, max: 250)
            } detail: {
                ScrollView {
                    VStack(spacing: 16) {
                        NodeCard(rt: rt, compact: false)
                        ClaudeCard(rt: rt, compact: false)
                        FoldersCard(rt: rt)
                        ExtensionsCard(rt: rt, preview: .rows([]), application: ("Claude", desktop))
                    }.padding(20)
                }.background(Palette.canvas)
            }
            try render(overview, name: "概览更新", dark: dark)
            for message in ["环境状态已变化，请重试", "应用列表已更新"] {
                model.toast = .init(message: message)
                try render(overview.overlay(alignment: .top) { ToastView() }, name: message, dark: dark)
                model.toast = nil
            }
            for (name, local, hasKey) in [("手动安装", true, true), ("官方更新", false, true),
                                          ("退出后可更新", false, true), ("无本机缓存", false, true),
                                          ("尚未安装", true, false), ("离线", true, false)] {
                let offline = name == "离线"
                model.desktopPreview = hasKey ? .init(account: rt.id, installed: true, window: false,
                                                      active: name == "退出后可更新") : nil
                if !hasKey { model.extensionsCatalog.endSheetSession() }
                if offline {
                    rt.config.network = .offline
                    rt.config.proxy = nil
                }
                let services = ExtensionsSheetSpec.derive(
                    listing: .loaded([item]),
                    library: [.init(id: item.id, name: item.name, version: "0.1.6069", description: nil, local: local)],
                    updateVersions: [item.id: item.version],
                    account: .init(name: config.displayName,
                                   access: offline ? .disallowed(ExtensionsSheetSpec.networkRequiredHelp) : .allowed,
                                   installedPluginIDs: hasKey ? [item.id] : []))
                let apps = DesktopExtensionsCatalog.spec(
                    listing: .loaded([app]),
                    library: hasKey && name != "无本机缓存" ? [.init(id: app.id, name: app.name, version: "1.0.0", description: nil, local: false)] : [],
                    account: .init(state: hasKey ? .update(current: "1.0.0", target: app.version,
                                                          timing: name == "退出后可更新" ? .afterExit : .now)
                                     : offline ? .blocked(reason: DesktopAppUX.binding, help: DesktopAppUX.binding, isError: false)
                                     : .notCached))
                let sheet = ExtensionsSheet(catalog: model.extensionsCatalog, preview: services, applicationPreview: apps)
                // Render the actual sheet in a separate host so its window sizer never resizes the parent.
                let panel = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 456, height: 340),
                                     styleMask: .borderless, backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.ignoresMouseEvents = true
                panel.appearance = window.appearance
                panel.animationBehavior = .none
                defer { panel.close() }
                let content = NSHostingView(rootView: sheet.environmentObject(model)
                    .environment(\.colorScheme, dark ? .dark : .light))
                panel.contentView = content
                content.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                content.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let image = NSImage(size: content.bounds.size)
                image.addRepresentation(bitmap)
                try render(OverviewView(rt: rt).overlay {
                    Color.black.opacity(0.22)
                    Image(nsImage: image).background(Palette.canvas).clipShape(RoundedRectangle(cornerRadius: 14))
                }, name: name, dark: dark)
            }
        }

        func render<V: View>(_ view: V, name: String, dark: Bool) throws {
            let host = NSHostingView(rootView: view.environmentObject(model)
                .environment(\.colorScheme, dark ? .dark : .light))
            host.appearance = window.appearance
            window.contentView = host
            window.setContentSize(NSSize(width: 940, height: 600))
            window.orderBack(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(output == nil ? 0.035 : 0.2))
            let frame = try XCTUnwrap(host.superview)
            frame.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let rep = try XCTUnwrap(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
            frame.effectiveAppearance.performAsCurrentDrawingAppearance {
                frame.cacheDisplay(in: frame.bounds, to: rep)
            }
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 5000)
            if let output {
                let file = (dark ? "深色-" : "浅色-") + name + ".png"
                try png.write(to: URL(fileURLWithPath: output).appendingPathComponent(file))
            }
        }
    }
}
