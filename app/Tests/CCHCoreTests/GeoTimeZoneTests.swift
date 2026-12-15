import Foundation
import XCTest
@testable import CCHCore

final class GeoTimeZoneTests: XCTestCase {
    func testStrictIANAAllowlistMatchesContract() {
        for valid in [
            "Etc/UTC",
            "UTC",
            "Asia/Tokyo",
            "Europe/Istanbul",
            "America/Los_Angeles",
            "America/Argentina/Buenos_Aires",
            "America/Port-au-Prince",
            "Etc/GMT+8",
            "Etc/GMT-14",
        ] {
            XCTAssertTrue(GeoTimeZone.isValidIANA(valid), "expected valid: \(valid)")
            XCTAssertEqual(GeoTimeZone.validated(valid), valid)
        }

        for invalid in [
            "",
            "/Etc/UTC",
            "Etc/UTC/",
            "Etc//UTC",
            "../etc/passwd",
            "Asia/../Etc/UTC",
            "Asia/.",
            "Asia/..",
            "Asia/Tokyo\n",
            "Asia/Tokyo\0",
            "Asia/Tokyo ",
            "posix/Asia/Tokyo",
            "right/UTC",
            "localtime",
            "zone.tab",
            "+VERSION",
            "-Etc/UTC",
            "America/Argentina/Buenos_Aires/Extra",
            "Asia/東京",
            "Asia/" + String(repeating: "a", count: 33),
            "A/" + String(repeating: "b", count: 32) + "/" + String(repeating: "c", count: 32),
        ] {
            XCTAssertFalse(GeoTimeZone.isValidIANA(invalid), "expected rejected: \(invalid)")
            XCTAssertNil(GeoTimeZone.validated(invalid))
        }
    }

    func testFixedNodeResolutionNeverReadsOrFallsBackToHostTimezone() {
        var hostEvaluated = false
        func readHost() -> String? {
            hostEvaluated = true
            return "Asia/Shanghai"
        }

        // 1. Fresh valid live probe wins over persisted.
        XCTAssertEqual(
            GeoTimeZone.resolve(
                mode: .fixedNode,
                liveProbeTimezone: "Asia/Tokyo",
                persistedProbeTimezone: "Europe/London",
                hostTimezone: readHost()
            ),
            "Asia/Tokyo"
        )
        // 2. Missing or malformed live probe falls back to persisted valid timezone.
        XCTAssertEqual(
            GeoTimeZone.resolve(
                mode: .fixedNode,
                liveProbeTimezone: nil,
                persistedProbeTimezone: "Europe/Istanbul",
                hostTimezone: readHost()
            ),
            "Europe/Istanbul"
        )
        XCTAssertEqual(
            GeoTimeZone.resolve(
                mode: .fixedNode,
                liveProbeTimezone: "../etc/passwd",
                persistedProbeTimezone: "America/New_York",
                hostTimezone: readHost()
            ),
            "America/New_York"
        )
        // 3. No valid live or persisted timezone falls back strictly to Etc/UTC (NEVER host).
        XCTAssertEqual(
            GeoTimeZone.resolve(
                mode: .fixedNode,
                liveProbeTimezone: nil,
                persistedProbeTimezone: nil,
                hostTimezone: readHost()
            ),
            "Etc/UTC"
        )
        XCTAssertEqual(
            GeoTimeZone.resolve(
                mode: .fixedNode,
                liveProbeTimezone: "bad/tz/value/too/deep",
                persistedProbeTimezone: "/etc/localtime",
                hostTimezone: readHost()
            ),
            "Etc/UTC"
        )
        XCTAssertFalse(hostEvaluated, "fixed_node must never read the macOS host timezone")
    }

    func testHostDirectAndOfflineFollowHostTimezoneWithEtcUTCFallback() {
        for mode in [NetworkMode.hostDirect, .offline] {
            XCTAssertEqual(
                GeoTimeZone.resolve(
                    mode: mode,
                    liveProbeTimezone: "Asia/Tokyo",
                    persistedProbeTimezone: "Europe/London",
                    hostTimezone: "America/Los_Angeles"
                ),
                "America/Los_Angeles"
            )
            XCTAssertEqual(
                GeoTimeZone.resolve(
                    mode: mode,
                    liveProbeTimezone: "Asia/Tokyo",
                    persistedProbeTimezone: "Europe/London",
                    hostTimezone: "../invalid"
                ),
                "Etc/UTC"
            )
            XCTAssertEqual(
                GeoTimeZone.resolve(
                    mode: mode,
                    liveProbeTimezone: nil,
                    persistedProbeTimezone: nil,
                    hostTimezone: nil
                ),
                "Etc/UTC"
            )
        }
    }

    func testAccountConfigProbeTimezoneBackwardCompatibility() throws {
        // Legacy JSON without `timezone` decodes cleanly.
        let legacyJSON = Data("""
        {
          "id": "work",
          "display_name": "Work",
          "mac_address": "02:11:22:33:44:55",
          "cpus": 2,
          "memory_mib": 3072,
          "network": {"mode": "fixed_node"},
          "proxy": {
            "mode": "single",
            "protocol": "socks5",
            "endpoint_label": "node-1",
            "keychain_ref": "cchouse.proxy.work"
          },
          "last_probe": {
            "ip": "203.0.113.42",
            "location": "Tokyo, JP",
            "isp": "Example ISP",
            "latency_ms": 42,
            "checked_at": "2026-12-15T00:00:00Z"
          },
          "shared_folders": [],
          "clipboard_sync": true,
          "created_at": "2026-12-15T00:00:00Z"
        }
        """.utf8)
        let decodedLegacy = try AccountConfig.decode(legacyJSON)
        XCTAssertEqual(decodedLegacy.lastProbe?.ip, "203.0.113.42")
        XCTAssertNil(decodedLegacy.lastProbe?.timezone)

        // New JSON with valid `timezone` round-trips cleanly and tolerates unknown extra keys.
        let withTZJSON = Data("""
        {
          "id": "work",
          "display_name": "Work",
          "mac_address": "02:11:22:33:44:55",
          "cpus": 2,
          "memory_mib": 3072,
          "network": {"mode": "fixed_node"},
          "proxy": {
            "mode": "single",
            "protocol": "socks5",
            "endpoint_label": "node-1",
            "keychain_ref": "cchouse.proxy.work"
          },
          "last_probe": {
            "ip": "203.0.113.42",
            "location": "Tokyo, JP",
            "isp": "Example ISP",
            "latency_ms": 42,
            "checked_at": "2026-12-15T00:00:00Z",
            "timezone": "Asia/Tokyo",
            "future_unknown_field": {"nested": true}
          },
          "shared_folders": [],
          "clipboard_sync": true,
          "created_at": "2026-12-15T00:00:00Z"
        }
        """.utf8)
        let decodedWithTZ = try AccountConfig.decode(withTZJSON)
        XCTAssertEqual(decodedWithTZ.lastProbe?.timezone, "Asia/Tokyo")

        let reencoded = try decodedWithTZ.encoded()
        let roundTripped = try AccountConfig.decode(reencoded)
        XCTAssertEqual(roundTripped.lastProbe?.timezone, "Asia/Tokyo")

        // Verify an older decoder struct (without `timezone`) ignores the new field cleanly.
        struct LegacyProbe: Decodable {
            let ip: String
            let location: String
            let isp: String
            let latency_ms: Int
        }
        let encodedProbe = try AccountConfig.encoder.encode(decodedWithTZ.lastProbe!)
        let legacyDecoded = try AccountConfig.decoder.decode(LegacyProbe.self, from: encodedProbe)
        XCTAssertEqual(legacyDecoded.ip, "203.0.113.42")

        // Malformed timezone in JSON is stripped to nil without breaking config load.
        let malformedTZJSON = Data("""
        {
          "ip": "203.0.113.42",
          "location": "Tokyo, JP",
          "isp": "Example ISP",
          "latency_ms": 42,
          "checked_at": "2026-12-15T00:00:00Z",
          "timezone": "../../etc/passwd"
        }
        """.utf8)
        let decodedBad = try AccountConfig.decoder.decode(AccountConfig.Probe.self, from: malformedTZJSON)
        XCTAssertNil(decodedBad.timezone)
    }

    func testSyncGeoWireFormatAndValidation() throws {
        let valid = GuestProtocol.Request.syncGeo(timezone: "Asia/Tokyo")
        XCTAssertNil(valid.validate())
        let line = try valid.line(id: "42")
        XCTAssertEqual(line.last, 0x0A)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        XCTAssertEqual(obj["id"] as? String, "42")
        XCTAssertEqual(obj["op"] as? String, "sync_geo")
        XCTAssertEqual(obj["timezone"] as? String, "Asia/Tokyo")

        XCTAssertNil(GuestProtocol.Request.syncGeo(timezone: "Etc/UTC").validate())
        XCTAssertNotNil(GuestProtocol.Request.syncGeo(timezone: "../etc/passwd").validate())
        XCTAssertNotNil(GuestProtocol.Request.syncGeo(timezone: "/Etc/UTC").validate())
        XCTAssertNotNil(GuestProtocol.Request.syncGeo(timezone: "").validate())
    }

    func testProxyProbeParsesCountryCodeAndTimezoneAndDropsMalformed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-geo-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeFakeHelper(_ stdout: String) throws -> URL {
            let url = dir.appendingPathComponent("helper-\(UUID().uuidString)")
            try "#!/bin/sh\ncat >/dev/null\nprintf '%s' '\(stdout)'\n".write(to: url, atomically: true, encoding: .utf8)
            chmod(url.path, 0o755)
            return url
        }

        let probe = ProxyProbe(proxy: .init(ipv4: "127.0.0.1", port: 10880), timeout: 3)
        let okHelper = try makeFakeHelper(
            #"{"ip":"203.0.113.42","location":"Tokyo, JP","country":"Japan","country_code":"jp","city":"Tokyo","isp":"Example ISP","timezone":"Asia/Tokyo","latency_ms":55}"#
        )
        let ok = try probe.exitIP(helper: okHelper)
        XCTAssertEqual(ok.countryCode, "JP")
        XCTAssertEqual(ok.timezone, "Asia/Tokyo")

        let badTZHelper = try makeFakeHelper(
            #"{"ip":"203.0.113.42","location":"Tokyo, JP","country":"Japan","country_code":"JP","city":"Tokyo","isp":"Example ISP","timezone":"../etc/shadow","latency_ms":55}"#
        )
        let sanitized = try probe.exitIP(helper: badTZHelper)
        XCTAssertEqual(sanitized.countryCode, "JP")
        XCTAssertNil(sanitized.timezone)
    }
}
