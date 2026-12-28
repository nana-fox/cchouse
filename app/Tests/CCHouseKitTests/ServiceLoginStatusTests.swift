import AppKit
import SwiftUI
import XCTest
@testable import CCHouseKit

@MainActor
final class ServiceLoginStatusTests: XCTestCase {
    private let cases: [(String, Bool?)] = [("已确认登录", true), ("已确认退出", false), ("无有效结果", nil)]

    func testLoginMatrix() throws {
        let rows = cases.map { "| \($0.0) | \(ServiceLoginStatus.label($0.1)) |" }
        let text = (["# 服务扩展详情", "", "| 环境里的 Claude Code | 状态行 |", "| --- | --- |"] + rows)
            .joined(separator: "\n") + "\n"
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../docs/ux/matrix/service-login.md").standardizedFileURL
        if ProcessInfo.processInfo.environment["CCH_UPDATE_GOLDEN"] == "1" {
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    func testLoginLineFitsAndRendersInBothAppearances() throws {
        _ = NSApplication.shared
        for scheme in [ColorScheme.light, .dark] {
            for (name, login) in cases {
                let line = ServiceLoginStatus.line(login).fixedSize().padding(4)
                    .background(Palette.canvas).environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: line)
                renderer.scale = 1
                let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertLessThan(rep.pixelsWide, 400, name)
                XCTAssertGreaterThan(rep.pixelsHigh, 10, name)
                let background = try XCTUnwrap(rep.colorAt(x: 0, y: 0))
                let hasText = (0..<rep.pixelsHigh).contains { y in
                    (0..<rep.pixelsWide).contains { x in rep.colorAt(x: x, y: y) != background }
                }
                XCTAssertTrue(hasText, name)
            }
        }
    }
}
