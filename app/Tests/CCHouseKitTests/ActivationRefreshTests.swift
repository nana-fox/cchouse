import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class ActivationRefreshTests: XCTestCase {
    private let configured = "暂不可用"
    private let changed = "需要处理"

    func testLastRefreshBeforeWindowAttachmentNeedsNoFurtherSignal() throws {
        try withCard(attachImmediately: false) { view, _ in
            try waitFor(configured, in: view)
        }
    }

    func testBothExternalChangesAppearWhileSiblingWritesContinue() throws {
        try withCard(attachImmediately: true) { view, file in
            try waitFor(configured, in: view)
            let original = try Data(contentsOf: file)
            let sibling = file.deletingLastPathComponent().appendingPathComponent("unrelated")
            func writeSibling() throws {
                try Data("noise".utf8).write(to: sibling, options: .atomic)
            }
            try writeSibling()
            try Data("{}".utf8).write(to: file, options: .atomic)
            try waitFor(changed, in: view, during: writeSibling)
            try original.write(to: file, options: .atomic)
            try waitFor(configured, in: view, during: writeSibling)
            try writeSibling()
        }
    }

    func testLateReadAfterSwitchingAwayAndBack() throws {
        let a = try XCTUnwrap(AccountID("first"))
        let b = try XCTUnwrap(AccountID("second"))
        let reads = ExtensionsCard.ActivationReads()
        reads.select(a)
        let old = reads.revision
        reads.select(b)
        reads.accept(.absent, for: a, revision: old)
        XCTAssertNil(reads.snapshot(for: b))
        reads.select(a)
        reads.accept(.absent, for: a, revision: old)
        XCTAssertNil(reads.snapshot(for: a))
    }

    func testExplicitRefreshDuringSuspendedReadFinishesWithoutMoreEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = CCHPaths(root: root)
        let host = PluginHostActivation(paths: paths, home: root)
        let id = try XCTUnwrap(AccountID("fixture"))
        let reads = ExtensionsCard.ActivationReads()
        let started = expectation(description: "first read suspended")
        let replacement = expectation(description: "latest read")
        let (gate, release) = AsyncStream<Void>.makeStream()
        var attempts = 0
        let observer = Task {
            await reads.observe(id, in: paths, activation: host) {
                attempts += 1
                if attempts == 1 {
                    started.fulfill()
                    for await _ in gate { break }
                } else {
                    XCTAssertNil(reads.snapshot(for: id))
                    replacement.fulfill()
                }
                return .absent
            }
        }
        defer { observer.cancel() }
        await fulfillment(of: [started], timeout: 2)
        for _ in 0..<8 { reads.refresh() }
        release.finish()
        await fulfillment(of: [replacement], timeout: 2)
        XCTAssertEqual(reads.snapshot(for: id), .absent)
        XCTAssertEqual(attempts, 2)
    }

    func testQuietBusyFileGetsOnlyOneRetryDespiteWatcherRegistration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let host = PluginHostActivation(paths: paths, home: root)
        let id = try XCTUnwrap(AccountID("fixture"))
        let reads = ExtensionsCard.ActivationReads()
        let retried = expectation(description: "lock retry")
        var attempts = 0
        let observer = Task {
            await reads.observe(id, in: paths, activation: host) {
                attempts += 1
                if attempts == 2 { retried.fulfill() }
                return .unknown
            }
        }
        defer { observer.cancel() }
        await fulfillment(of: [retried], timeout: 2)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(reads.snapshot(for: id), .unknown)
    }

    func testCreationDuringReadAndLaterSiblingEventCannotPublishStaleAbsence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = CCHPaths(root: root)
        let host = PluginHostActivation(paths: paths, home: root)
        let file = try XCTUnwrap(host.watchedSettingsFile)
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let id = try XCTUnwrap(AccountID("fixture"))
        let reads = ExtensionsCard.ActivationReads()
        let next = expectation(description: "rerun after the original read returns")
        var attempts = 0
        let observer = Task {
            await reads.observe(id, in: paths, activation: host) {
                attempts += 1
                if attempts == 1 {
                    // There was no inode to watch when the read began.
                    do {
                        try Data("{}".utf8).write(to: file, options: .atomic)
                        try Data().write(to: directory.appendingPathComponent("noise"))
                    } catch { XCTFail("fixture write failed: \(error)") }
                } else if attempts == 2 {
                    XCTAssertNil(reads.snapshot(for: id))
                    next.fulfill()
                }
                return .absent
            }
        }
        defer { observer.cancel() }
        await fulfillment(of: [next], timeout: 2)
        XCTAssertEqual(reads.snapshot(for: id), .absent)
    }

    private func waitFor(_ status: String, in view: NSView, during write: () throws -> Void = {}) throws {
        func label(_ node: AnyObject, depth: Int) -> String? {
            guard depth < 40 else { return nil }
            if let text = node.accessibilityLabel?() ?? node.accessibilityTitle?(),
               text.hasPrefix(PluginRowSpec.HostCheckbox.title) { return text }
            for child in node.accessibilityChildren?() ?? [] {
                if let result = label(child as AnyObject, depth: depth + 1) { return result }
            }
            return nil
        }
        let expected = "\(PluginRowSpec.HostCheckbox.title)，\(status)"
        let deadline = ContinuousClock.now + .seconds(4)
        var actual: String?
        repeat {
            try write()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            view.layoutSubtreeIfNeeded()
            actual = label(view, depth: 0)
            if actual == expected { return }
        } while ContinuousClock.now < deadline
        _ = try XCTUnwrap(actual == expected ? actual : nil, "Expected \(expected), saw \(actual ?? "no checkbox")")
    }

    private func withCard(attachImmediately: Bool, test: (NSView, URL) throws -> Void) throws {
        let root = URL(fileURLWithPath: "/tmp/cch-refresh-\(UUID().uuidString.prefix(8))")
        let paths = CCHPaths(root: root)
        let home = root.appendingPathComponent("home")
        let host = PluginHostActivation(paths: paths, home: home)
        let store = AccountStore(paths: paths, secrets: MemorySecretStore(), hostActivation: host)
        try store.prepareDirectories()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let account = try XCTUnwrap(AccountID("fixture"))
        try store.save(AccountConfig(id: account, displayName: "Fixture", macAddress: "02:11:22:33:44:55",
                                     cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "AAAA"))
        let model = try AppModel(paths: paths, secrets: store.secrets, hostActivation: host)
        defer { model.shutdownControl() }
        let entry = try ExtensionsUXFixture.entry()
        let artifact = try ExtensionsUXFixture.installHostManifest(for: entry, in: paths)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: artifact.path) }
        var library = PluginLibrary()
        library.plugins = [entry]
        model.store.pluginLibrary = library
        var settings = AccountPluginSettings()
        settings.plugins[entry.id] = .init(enabled: true)
        try settings.write(account, in: paths)
        try XCTUnwrap(model.selected).plugins.refreshListeners()
        let instance = settings.accountInstanceUUID
        let credential = try PluginCredential(instance: instance, plugin: entry.id, port: 12345)
        let directory = try XCTUnwrap(PluginDirectory.openRoot(root, prepare: false))
            .ensureDirectory("secrets", mode: 0o700).ensureDirectory("plugins", mode: 0o700)
            .ensureDirectory(account.rawValue, mode: 0o700)
        try directory.writePrivate(JSONEncoder().encode(credential), to: "\(entry.id).json")
        let reference = PluginHostActivation.Reference(account: account, accountInstanceUUID: instance,
                                                       pluginID: entry.id, tokenVersion: credential.tokenVersion)
        try host.use(reference, endpoint: .init(port: credential.hostPort, token: credential.token)) {
            HostPluginActivation.endpoint(for: $0, in: paths)
        }
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApp.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 560, height: 260),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let card = ExtensionsCard(rt: try XCTUnwrap(model.selected)).environmentObject(model)
        if attachImmediately {
            window.contentViewController = NSHostingController(rootView: card)
        } else {
            let view = NSHostingView(rootView: card)
            view.layoutSubtreeIfNeeded()
            // Give SwiftUI distinct updates before attachment, then leave the card entirely idle.
            for _ in 0..<8 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.contentView = view
        }
        try test(XCTUnwrap(window.contentView), XCTUnwrap(host.watchedSettingsFile))
        XCTAssertFalse(window.isVisible)
    }
}
