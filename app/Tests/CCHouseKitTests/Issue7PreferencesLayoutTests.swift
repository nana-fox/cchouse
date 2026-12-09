import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

/// Issue #7: at its default width, 偏好设置 truncated 「新账号的配置」's description and both
/// CPU / memory tiers (they shared one row).
@MainActor
final class Issue7PreferencesLayoutTests: XCTestCase {
    /// What the sheet leaves for a row: its fixed width minus the horizontal padding.
    private var contentWidth: CGFloat { PreferencesSheet.width - 2 * PreferencesSheet.horizontalPadding }

    /// The width a view takes when nothing is truncated (no width proposed).
    private func naturalWidth<V: View>(_ view: V) -> CGFloat {
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.width
    }

    func testTierRowFitsTheDefaultSheetWidth() throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: "/tmp/cchtier-" + String(UUID().uuidString.prefix(8)))
        let model = try AppModel(paths: CCHPaths(root: root), secrets: MemorySecretStore())
        defer { model.shutdownControl(); try? FileManager.default.removeItem(at: root) }
        model.setInterfaceLanguage("zh")
        XCTAssertEqual(PreferencesSheet.width, 456, "fixture: the standard sheet width (docs/ux/README.md §6)")
        for tier in SizeTier.allCases {
            let row = naturalWidth(TierPreferenceRow(selection: .constant(tier)).environmentObject(model))
            XCTAssertLessThanOrEqual(row, contentWidth,
                                     "\(tier): 「新账号的配置」 needs \(row)pt untruncated but the sheet gives it \(contentWidth)pt")
        }
    }
}

extension Issue7PreferencesLayoutTests {
    /// Every segment gets an equal share of the row; each tier title has to fit its share.
    func testEachTierTitleFitsItsSegment() {
        _ = NSApplication.shared
        let share = (contentWidth - TierSegmentedControl.chrome) / CGFloat(SizeTier.allCases.count)
        for tier in SizeTier.allCases {
            let title = naturalWidth(TierSegmentedControl.segmentLabel(tier, active: true))
            XCTAssertLessThanOrEqual(title, share, "「\(TierSegmentedControl.title(tier))」 needs \(title)pt, its segment has \(share)pt")
        }
    }

    func testTierSegmentsSpellOutCPUAndMemory() {
        XCTAssertEqual(TierSegmentedControl.title(.light), "轻量 2 核 / 3 GB")
        XCTAssertEqual(TierSegmentedControl.title(.standard), "标准 4 核 / 6 GB")
        XCTAssertEqual(TierSegmentedControl.accessibilityLabel(.light), "轻量：2 核 CPU，3 GB 内存")
        XCTAssertEqual(TierSegmentedControl.accessibilityLabel(.standard), "标准：4 核 CPU，6 GB 内存")
    }
}
