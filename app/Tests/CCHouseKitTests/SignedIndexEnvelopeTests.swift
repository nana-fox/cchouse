import CryptoKit
import Foundation
import XCTest
@testable import CCHCore
@testable import CCHouseKit

final class SignedIndexEnvelopeTests: XCTestCase {
    private let signer = Curve25519.Signing.PrivateKey()
    private let desktop = "cchouse-desktop-app-index"
    private let plugin = "cchouse-plugin-index"
    private let expires = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01T00:00:00Z

    func testCanonicalUnpaddedBase64URL() {
        XCTAssertEqual(SignedIndexEnvelope.decodeBase64URL("-_8"), Data([0xfb, 0xff]))
        XCTAssertEqual(SignedIndexEnvelope.decodeBase64URL("AA"), Data([0]))
        XCTAssertEqual(SignedIndexEnvelope.decodeBase64URL("AAAA"), Data([0, 0, 0]))
        for text in ["", "A", "AA==", "-_8=", "+/8", "A A", "AA\n", "AB", "-_9"] {
            XCTAssertNil(SignedIndexEnvelope.decodeBase64URL(text), text)
        }
    }

    func testStrictUTCRoundTrip() {
        XCTAssertEqual(SignedIndexEnvelope.date("2026-01-01T00:00:00Z"), expires)
        for text in ["2026-02-29T00:00:00Z", "2026-01-01T24:00:00Z",
                     "2026-01-01T00:00:00.0Z", "2026-01-01T00:00:00+00:00"] {
            XCTAssertNil(SignedIndexEnvelope.date(text), text)
        }
    }

    func testExpirationBoundaries() throws {
        let app = try envelope(desktop)
        let plugins = try envelope(plugin)
        let keys = [signer.publicKey]
        XCTAssertNoThrow(try DesktopAppIndex.verify(app, keys: keys, now: expires.addingTimeInterval(-1)))
        XCTAssertThrowsError(try DesktopAppIndex.verify(app, keys: keys, now: expires)) {
            XCTAssertEqual($0 as? DesktopAppError, .expired)
        }
        XCTAssertNoThrow(try PluginIndex.verify(plugins, keys: keys, now: expires))
        XCTAssertThrowsError(try PluginIndex.verify(plugins, keys: keys, now: expires.addingTimeInterval(1))) {
            XCTAssertEqual($0 as? PluginStoreError, .indexExpired)
        }
    }

    func testSignaturesBindDomainVersionAndKeyID() throws {
        let now = expires.addingTimeInterval(-1)
        let keys = [signer.publicKey]
        let otherID = DesktopAppRules.keyID(Curve25519.Signing.PrivateKey().publicKey)
        for data in try [envelope(desktop, domain: plugin), envelope(desktop, signedVersion: 2),
                         envelope(desktop, version: 2, signedVersion: 1), envelope(desktop, keyID: otherID)] {
            XCTAssertThrowsError(try DesktopAppIndex.verify(data, keys: keys, now: now)) {
                XCTAssertEqual($0 as? DesktopAppError, .invalidSignature)
            }
        }
        for data in try [envelope(plugin, domain: desktop), envelope(plugin, signedVersion: 2),
                         envelope(plugin, version: 2, signedVersion: 1), envelope(plugin, keyID: otherID)] {
            XCTAssertThrowsError(try PluginIndex.verify(data, keys: keys, now: now)) {
                XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
            }
        }
    }

    func testDesktopAuthenticatesBeforeValidatingPayload() throws {
        let keys = [signer.publicKey]
        let now = expires.addingTimeInterval(-1)
        let unauthenticated = try envelope(desktop, domain: plugin, serial: 0)
        XCTAssertThrowsError(try DesktopAppIndex.verify(unauthenticated, keys: keys, now: now)) {
            XCTAssertEqual($0 as? DesktopAppError, .invalidSignature)
        }
        for malformed in try [envelope(desktop, serial: 0), envelope(desktop, keyID: "not-hex")] {
            XCTAssertThrowsError(try DesktopAppIndex.verify(malformed, keys: keys, now: now)) {
                XCTAssertEqual($0 as? DesktopAppError, .invalidDocument)
            }
        }
    }

    func testDesktopOnlyKeyLimitsAndDuplicateSignatureIDs() throws {
        let now = expires.addingTimeInterval(-1)
        let keys = [signer.publicKey, Curve25519.Signing.PrivateKey().publicKey, Curve25519.Signing.PrivateKey().publicKey]
        let app = try envelope(desktop)
        for invalidKeys in [[], keys] {
            XCTAssertThrowsError(try DesktopAppIndex.verify(app, keys: invalidKeys, now: now)) {
                XCTAssertEqual($0 as? DesktopAppError, .invalidSignature)
            }
        }
        XCTAssertNoThrow(try DesktopAppIndex.verify(app, keys: Array(keys.prefix(2)), now: now))
        let duplicate = try envelope(desktop, count: 2)
        XCTAssertThrowsError(try DesktopAppIndex.verify(duplicate, keys: [signer.publicKey], now: now)) {
            XCTAssertEqual($0 as? DesktopAppError, .invalidDocument)
        }
        XCTAssertNoThrow(try PluginIndex.verify(envelope(plugin, count: 4), keys: keys, now: now))
        for count in [0, 5] {
            XCTAssertThrowsError(try PluginIndex.verify(envelope(plugin, count: count), keys: keys, now: now)) {
                XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
            }
        }
    }

    func testEnvelopeAndSignatureRejectUnknownFieldsAndMalformedValues() throws {
        let signature = ["key_id": "0123456789abcdef", "sig": DesktopAppRules.base64URL(Data(count: 64))]
        func decode(_ entry: [String: String], payload: String = "AA", extra: Bool = false) throws {
            var fields: [String: Any] = ["payload": payload, "signatures": [entry]]
            if extra { fields["extra"] = true }
            let data = try JSONSerialization.data(withJSONObject: fields)
            _ = try PluginJSON.decode(SignedIndexEnvelope.self, from: data, limit: 1024)
        }
        XCTAssertNoThrow(try decode(signature))
        XCTAssertThrowsError(try decode(signature, extra: true))
        XCTAssertThrowsError(try decode(signature, payload: "AB"))
        for (field, value) in [("extra", "x"), ("key_id", "0123456789ABCDEf"), ("key_id", "abc"),
                               ("sig", "AA"), ("sig", String(repeating: "A", count: 85) + "B")] {
            var invalid = signature
            invalid[field] = value
            XCTAssertThrowsError(try decode(invalid), field)
        }
    }

    private func envelope(_ format: String, domain: String? = nil, serial: Int = 1, version: Int = 1,
                          signedVersion: Int? = nil, keyID: String? = nil, count: Int = 1) throws -> Data {
        let entries = format == desktop ? #""apps":[],"revoked":[]"# : #""plugins":[]"#
        let raw = Data("""
        {"format":"\(format)","version":\(version),"serial":\(serial),
         "issued_at":"2025-12-31T00:00:00Z","expires_at":"2026-01-01T00:00:00Z",\(entries)}
        """.utf8)
        let prefix = Data("\(domain ?? format)-v\(signedVersion ?? version)\0".utf8)
        let sig = try signer.signature(for: prefix + raw)
        let signature = ["key_id": keyID ?? DesktopAppRules.keyID(signer.publicKey),
                         "sig": DesktopAppRules.base64URL(sig)]
        return try JSONSerialization.data(withJSONObject: [
            "payload": DesktopAppRules.base64URL(raw), "signatures": Array(repeating: signature, count: count)
        ])
    }
}
