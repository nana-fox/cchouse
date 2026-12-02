import XCTest
@testable import CCHGateway

/// The reserved table comes from the gateway itself (FFI); Swift has no copy. These tests pin the
/// FFI contract and check it against the gateway's own source table, so a drift fails here.
final class ReservedIPv4Tests: XCTestCase {
    /// Parses `range([a, b, c, d], p)` entries from rust/cch-gateway/src/policy.rs.
    func rustSourceTable() throws -> [String] {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../rust/cch-gateway/src/policy.rs").standardizedFileURL
        let text = try String(contentsOf: src, encoding: .utf8)
        let re = try NSRegularExpression(pattern: #"range\(\[(\d+),\s*(\d+),\s*(\d+),\s*(\d+)\],\s*(\d+)\)"#)
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { m in
            let g = (1...5).map { String(text[Range(m.range(at: $0), in: text)!]) }
            return "\(g[0]).\(g[1]).\(g[2]).\(g[3])/\(g[4])"
        }
    }

    func testFFITableMatchesGatewaySource() throws {
        let ffi = ReservedIPv4.ranges.map(\.description)
        XCTAssertFalse(ffi.isEmpty)
        XCTAssertEqual(ffi, try rustSourceTable())
    }

    func testCoversFakeIPAndPrivateSpaceAtEdges() {
        for ip in ["198.18.0.1", "198.19.255.255", "10.1.2.3", "127.0.0.1", "192.168.1.1", "100.64.0.1",
                   "169.254.1.1", "172.16.0.1", "0.0.0.0", "224.0.0.1", "255.255.255.255", "not-an-ip", "01.2.3.4"] {
            XCTAssertTrue(ReservedIPv4.isReserved(ip), ip)
        }
        // RFC 5737 TEST-NET ranges count as reserved (policy.rs), so the public samples avoid them.
        for ip in ["8.8.8.8", "1.1.1.1", "198.20.0.1", "172.32.0.1", "100.128.0.1", "9.9.9.9"] {
            XCTAssertFalse(ReservedIPv4.isReserved(ip), ip)
        }
    }

    func testNetworksAreAligned() {
        for r in ReservedIPv4.ranges {
            XCTAssertLessThanOrEqual(r.prefix, 32)
            XCTAssertEqual(r.network & r.mask, r.network, "\(r)")
        }
    }
}
