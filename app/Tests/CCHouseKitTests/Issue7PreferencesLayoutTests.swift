import AppKit
import CCHCore
import SwiftUI
import XCTest
@testable import CCHouseKit

/// Preferences sheet layout & retirement of the legacy account size tier selector (#351).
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

    func testPreferencesSheetRetiresTierSelector() throws {
        XCTAssertEqual(PreferencesSheet.width, 456, "fixture: the standard sheet width (docs/ux/README.md §6)")
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CCHouseKit/UI/PreferencesSheet.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(source.contains("新账号的配置"), "PreferencesSheet must not show the retired tier selector")
        XCTAssertFalse(source.contains("TierPreferenceRow"))
        XCTAssertFalse(source.contains("TierSegmentedControl"))
        XCTAssertFalse(source.contains("defaultTier"))
        XCTAssertFalse(source.contains("setTier"))
    }

    func testAppearanceModeControlFitsTheDefaultSheetWidth() {
        _ = NSApplication.shared
        XCTAssertLessThanOrEqual(AppearancePreferenceRows.modeWidth, contentWidth)
        let share = (AppearancePreferenceRows.modeWidth - CCSegmented<AppearanceMode>.chrome(size: .compact24, count: AppearanceMode.allCases.count)) / CGFloat(AppearanceMode.allCases.count)
        for mode in AppearanceMode.allCases {
            let label = naturalWidth(CCSegmented<AppearanceMode>.segmentLabel(mode.label, active: true, size: .compact24))
            XCTAssertLessThanOrEqual(label, share, "「\(mode.label)」 needs \(label)pt, its segment has \(share)pt")
        }
    }
}
