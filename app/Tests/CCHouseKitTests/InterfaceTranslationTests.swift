import Foundation
import CCHCore
import XCTest
@testable import CCHouseKit

@MainActor
final class InterfaceTranslationTests: XCTestCase {
    private func bundle() throws -> Bundle {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-language-\(UUID()).bundle")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.cchouse.language-test",
            "CFBundlePackageType": "BNDL", "CFBundleLocalizations": ["en", "zh-Hans"]], format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/en.lproj")
        try FileManager.default.copyItem(at: source, to: resources.appendingPathComponent("en.lproj"))
        return try XCTUnwrap(Bundle(url: root))
    }

    func testSamePathAndSharedFolderNoticesAreEnglish() throws {
        let bundle = try bundle()
        XCTAssertEqual(InterfaceTranslation.english("同路径设置已更新；已打开的终端会话请重新 cd 或重开会话", bundle: bundle),
                       "Same-path setting updated. Run cd again or reopen any terminal sessions that are already open.")
        XCTAssertEqual(InterfaceTranslation.english("共享文件夹已更新；已打开的终端会话请重新 cd 或重开会话", bundle: bundle),
                       "Shared folders updated. Run cd again or reopen any terminal sessions that are already open.")
    }

    func testDynamicMessagesPreserveChineseNamesPathsAndPercentSigns() throws {
        let bundle = try bundle()
        let name = "新建账号（工作）%@"
        XCTAssertEqual(InterfaceTranslation.format(InterfaceTranslation.english("%@ 已登录", bundle: bundle), arguments: [name]), "\(name) signed in")
        let path = "/Volumes/私人资料/100%/文件夹%@"
        XCTAssertEqual(InterfaceTranslation.format(InterfaceTranslation.english("已添加 %@", bundle: bundle), arguments: [path]), "Added \(path)")
        XCTAssertEqual(InterfaceTranslation.format(InterfaceTranslation.english("删除 %@？", bundle: bundle), arguments: [name]), "Delete \(name)?")
    }

    func testNamesThatLookLikeOtherMessagesAreNeverReparsed() throws {
        let bundle = try bundle()
        let localize = { InterfaceTranslation.english($0, bundle: bundle) }
        let name = "Claude Code 已更新到 2.0"
        XCTAssertEqual(InterfaceTranslation.format(localize("%@ 已关机"), arguments: [name]), name + " shut down")
        XCTAssertEqual(InterfaceTranslation.format(localize("账号：%@（%@）"), arguments: ["测试（内测）", "dev"]),
                       "Account: 测试（内测） (dev)")
    }

    func testLayoutRefusalKeepsDirectoriesAndVersionsIntact() throws {
        let bundle = try bundle()
        let localize = { InterfaceTranslation.english($0, bundle: bundle) }
        let path = "/Volumes/备份（旧版）/目录」%@"
        for refusal: DataLayout.Refusal in [.unmarked(root: path), .unsupportedVersion(root: path, version: "old-2"), .notDirectory(root: path), .io(root: path, reason: "EIO fixture")] {
            let result = InterfaceTranslation.layoutRefusal(refusal, localize: localize)
            XCTAssertTrue(result.contains(path))
            XCTAssertFalse(result.contains("无法"))
            XCTAssertFalse(result.contains("请使用"))
        }
    }

    func testCompositeUpdateWaitIsEntirelyEnglish() throws {
        let bundle = try bundle()
        let result = PreferencesSheet.updateSubtitle(.rateLimited(URL(string: "https://example.invalid")!, retryAfterSeconds: 90), current: "1.0",
                                                       localize: { InterfaceTranslation.english($0, bundle: bundle) })
        XCTAssertEqual(result, "Update checks are limited. Try again in about 2 minutes.")
    }

    func testTemplateFormattingSupportsReorderingAndOpaqueArguments() {
        XCTAssertEqual(InterfaceTranslation.format("%2$@ then %1$@", arguments: ["用户%@", "100%/路径"]), "100%/路径 then 用户%@")
        XCTAssertEqual(InterfaceTranslation.format("%@ + %@", arguments: ["A%@", "B"]), "A%@ + B")
    }

    func testProxyFailureTranslatesOnlyPresentationAndKeepsDiagnosticValues() throws {
        let bundle = try bundle()
        let source = "「连接代理」未通过：缺少检测组件\n详细原因：fixture.invalid:1080"
        XCTAssertEqual(InterfaceTranslation.english(source, bundle: bundle),
                       "“Connect to proxy” failed: Missing proxy-check component\nDetails: fixture.invalid:1080")
        XCTAssertEqual(source, "「连接代理」未通过：缺少检测组件\n详细原因：fixture.invalid:1080")
    }

    func testSafetyWarningsRetainScopeAndIrreversibility() throws {
        let bundle = try bundle()
        let deletion = InterfaceTranslation.english("不可恢复。Mac 上的文件不受影响。", bundle: bundle)
        XCTAssertTrue(deletion.contains("cannot be undone"))
        XCTAssertTrue(deletion.contains("Files on your Mac are unaffected"))
        let reset = InterfaceTranslation.english("将清空账号内文件与登录，代理与共享文件夹保留。", bundle: bundle)
        XCTAssertTrue(reset.contains("will be erased"))
        XCTAssertTrue(reset.contains("proxy and shared folders will be kept"))
    }

    func testUnknownAndOversizedDiagnosticsRemainAvailable() throws {
        let bundle = try bundle()
        let unknown = "opaque-diagnostic: 诊断原文 fixture.invalid"
        XCTAssertEqual(InterfaceTranslation.english(unknown, bundle: bundle), unknown)
        let long = String(repeating: "诊断", count: 20000)
        XCTAssertEqual(InterfaceTranslation.english(long, bundle: bundle), long)
    }

    func testEveryCatalogTemplatePreservesItsOpaqueArguments() throws {
        let bundle = try bundle()
        let language = try XCTUnwrap(bundle.url(forResource: "en", withExtension: "lproj"))
        let data = try Data(contentsOf: language.appendingPathComponent("Localizable.strings"))
        let catalog = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: String])
        for (key, _) in catalog where key.contains("%@") {
            let count = key.components(separatedBy: "%@").count - 1
            let arguments = (0..<count).map { "__参数\($0)_%@__" }
            let input = InterfaceTranslation.format(key, arguments: arguments)
            let translated = InterfaceTranslation.format(InterfaceTranslation.english(key, bundle: bundle), arguments: arguments)
            XCTAssertNotEqual(translated, input, key)
            for argument in arguments { XCTAssertTrue(translated.contains(argument), key + " lost " + argument) }
        }
    }
}
