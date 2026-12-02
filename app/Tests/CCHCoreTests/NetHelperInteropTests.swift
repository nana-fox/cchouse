import CCHCore
import Foundation
import XCTest

/// Cross-checks the Rust `cch-nethelper xray-config` output against the Swift-side invariants.
/// Uses CCH_NETHELPER, else the official build at ../rust/target/release/cch-nethelper. Missing = failure, not skip.
final class NetHelperInteropTests: XCTestCase {
    static var helperPath: String? {
        if let p = ProcessInfo.processInfo.environment["CCH_NETHELPER"], !p.isEmpty { return p }
        let p = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../rust/target/release/cch-nethelper").standardizedFileURL.path
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }

    func render(_ helper: String, exit: String, front: String?) throws -> [String: Any] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: helper)
        p.arguments = ["xray-config"]
        let i = Pipe(), o = Pipe(), e = Pipe()
        p.standardInput = i; p.standardOutput = o; p.standardError = e
        try p.run()
        let req: [String: Any] = ["exit": exit, "front": front ?? NSNull(), "listen_port": 10880, "user": "u-test", "pass": "p-test"]
        i.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: req))
        try i.fileHandleForWriting.close()
        let out = o.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, String(decoding: e.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [String: Any])
    }

    func testRustConfigsPassSwiftValidation() throws {
        let helper = try XCTUnwrap(Self.helperPath, "cch-nethelper not built: run cargo build --release in rust/")
        let cases: [(String, String?)] = [
            ("socks5://user:pass@192.0.2.10:1080", nil),
            ("vless://11111111-1111-1111-1111-111111111111@192.0.2.20:443?security=reality&sni=example.com&pbk=Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBrjqnAw&sid=01&fp=chrome&type=tcp", nil),
            ("trojan://secret@192.0.2.30:443?sni=example.com", nil),
            ("socks5://user:pass@203.0.113.42:1080",
             "vless://11111111-1111-1111-1111-111111111111@192.0.2.20:443?security=reality&sni=example.com&pbk=Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBrjqnAw&sid=01&fp=chrome&type=tcp"),
        ]
        for (exit, front) in cases {
            let cfg = try render(helper, exit: exit, front: front)
            XCTAssertNoThrow(try XrayConfig.validate(cfg), "\(exit) front=\(front ?? "-")")
            XCTAssertNoThrow(try XrayConfig.validate(XrayConfig.withDiagnosticsLogging(cfg)))
        }
    }
}
