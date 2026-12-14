import CryptoKit
import Foundation
import XCTest
@testable import CCHCore

final class DesktopAppIndexTests: XCTestCase {
    private static let now = DesktopAppRules.date("2026-12-10T12:00:00Z")!
    private static let diskA = String(repeating: "a", count: 64)
    private static let manifestDigest = String(repeating: "b", count: 64)
    private static let artifactDigest = String(repeating: "c", count: 64)
    private static let iconDigest = String(repeating: "d", count: 64)
    private static let pkgURL = "https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/example.deb"
    private let signer = Curve25519.Signing.PrivateKey()

    func testV2IndexWithValidIconDecodesAndVerifies() throws {
        let icon = IndexIconRef(url: "https://cchouse.app/apps/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 1234)
        let envelope = try signedIndex(version: 2, domainVersion: 2, serial: 4, icon: icon)
        let index = try DesktopAppIndex.verify(envelope, keys: [signer.publicKey], now: Self.now)
        XCTAssertEqual(index.version, 2)
        XCTAssertEqual(index.serial, 4)
        XCTAssertEqual(index.apps.first?.icon, icon)
    }

    func testV2IndexWithoutIconIsOptional() throws {
        let envelope = try signedIndex(version: 2, domainVersion: 2, serial: 4, icon: nil)
        let index = try DesktopAppIndex.verify(envelope, keys: [signer.publicKey], now: Self.now)
        XCTAssertEqual(index.version, 2)
        XCTAssertNil(index.apps.first?.icon)
    }

    func testCrossDomainSignaturesAreRejected() throws {
        let icon = IndexIconRef(url: "https://cchouse.app/apps/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 512)
        let v2SignedAsV1 = try signedIndex(version: 2, domainVersion: 1, serial: 4, icon: icon)
        XCTAssertThrowsError(try DesktopAppIndex.verify(v2SignedAsV1, keys: [signer.publicKey], now: Self.now)) {
            XCTAssertEqual($0 as? DesktopAppError, .invalidSignature)
        }

        let v1SignedAsV2 = try signedIndex(version: 1, domainVersion: 2, serial: 4, icon: nil)
        XCTAssertThrowsError(try DesktopAppIndex.verify(v1SignedAsV2, keys: [signer.publicKey], now: Self.now)) {
            XCTAssertEqual($0 as? DesktopAppError, .invalidSignature)
        }
    }

    func testV1PayloadRejectsIconField() throws {
        let icon = IndexIconRef(url: "https://cchouse.app/apps/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 512)
        let v1WithIcon = try signedIndex(version: 1, domainVersion: 1, serial: 4, icon: icon)
        XCTAssertThrowsError(try DesktopAppIndex.verify(v1WithIcon, keys: [signer.publicKey], now: Self.now)) {
            XCTAssertEqual($0 as? DesktopAppError, .invalidDocument)
        }

        let v1WithNullIcon = try signedIndex(version: 1, domainVersion: 1, serial: 4, rawIconJSON: "null")
        XCTAssertThrowsError(try DesktopAppIndex.verify(v1WithNullIcon, keys: [signer.publicKey], now: Self.now))
    }

    func testV2RejectsMalformedIconRefs() throws {
        let d = Self.iconDigest
        let other = String(repeating: "e", count: 64)
        let badRefs: [(String, String)] = [
            ("http scheme", #"{"url":"http://cchouse.app/apps/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("wrong host", #"{"url":"https://evil.example/apps/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("plugin category", #"{"url":"https://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("digest mismatch", #"{"url":"https://cchouse.app/apps/icons/\#(other).png","sha256":"\#(d)","size":100}"#),
            ("query string", #"{"url":"https://cchouse.app/apps/icons/\#(d).png?v=1","sha256":"\#(d)","size":100}"#),
            ("fragment", #"{"url":"https://cchouse.app/apps/icons/\#(d).png#top","sha256":"\#(d)","size":100}"#),
            ("port", #"{"url":"https://cchouse.app:443/apps/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("uppercase host", #"{"url":"https://CCHOUSE.APP/apps/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("uppercase digest", #"{"url":"https://cchouse.app/apps/icons/\#(d.uppercased()).png","sha256":"\#(d.uppercased())","size":100}"#),
            ("short digest", #"{"url":"https://cchouse.app/apps/icons/abcd.png","sha256":"abcd","size":100}"#),
            ("zero size", #"{"url":"https://cchouse.app/apps/icons/\#(d).png","sha256":"\#(d)","size":0}"#),
            ("negative size", #"{"url":"https://cchouse.app/apps/icons/\#(d).png","sha256":"\#(d)","size":-1}"#),
            ("oversized", #"{"url":"https://cchouse.app/apps/icons/\#(d).png","sha256":"\#(d)","size":65537}"#),
            ("extra key", #"{"url":"https://cchouse.app/apps/icons/\#(d).png","sha256":"\#(d)","size":100,"extra":1}"#),
        ]
        for (label, rawIcon) in badRefs {
            let env = try signedIndex(version: 2, domainVersion: 2, serial: 4, rawIconJSON: rawIcon)
            XCTAssertThrowsError(try DesktopAppIndex.verify(env, keys: [signer.publicKey], now: Self.now), label)
        }
    }

    func testIndexStateAllowsOneWayV1ToV2UpgradeAndPreservesMonotonicSerial() throws {
        let icon = IndexIconRef(url: "https://cchouse.app/apps/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 1024)
        let v1s4 = try DesktopAppIndex.verify(
            try signedIndex(version: 1, domainVersion: 1, serial: 4, issuedAt: "2026-12-10T00:00:00Z",
                            revoked: [.init(id: DesktopAppRules.appID, version: "1.0.0")]),
            keys: [signer.publicKey], now: Self.now
        )
        let v2s4 = try DesktopAppIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 4, issuedAt: "2026-12-10T00:00:00Z",
                            icon: icon, revoked: [.init(id: DesktopAppRules.appID, version: "1.0.0")]),
            keys: [signer.publicKey], now: Self.now
        )
        let v2s4DroppedRev = try DesktopAppIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 4, issuedAt: "2026-12-10T00:00:00Z",
                            icon: icon, revoked: []),
            keys: [signer.publicKey], now: Self.now
        )
        let v2s4EarlierIssued = try DesktopAppIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 4, issuedAt: "2026-12-09T23:59:59Z",
                            icon: icon, revoked: [.init(id: DesktopAppRules.appID, version: "1.0.0")]),
            keys: [signer.publicKey], now: Self.now
        )
        let v2s4Equivocation = try DesktopAppIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 4, issuedAt: "2026-12-10T01:00:00Z",
                            icon: icon, revoked: [.init(id: DesktopAppRules.appID, version: "1.0.0")]),
            keys: [signer.publicKey], now: Self.now
        )
        let v1s3 = try DesktopAppIndex.verify(
            try signedIndex(version: 1, domainVersion: 1, serial: 3),
            keys: [signer.publicKey], now: Self.now
        )
        let v2s3 = try DesktopAppIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 3, icon: icon),
            keys: [signer.publicKey], now: Self.now
        )
        let v1s5 = try DesktopAppIndex.verify(
            try signedIndex(version: 1, domainVersion: 1, serial: 5,
                            revoked: [.init(id: DesktopAppRules.appID, version: "1.0.0")]),
            keys: [signer.publicKey], now: Self.now
        )

        let stateV1 = try DesktopIndexState(accepting: v1s4, after: nil)
        XCTAssertNil(stateV1.indexVersion)
        XCTAssertEqual(stateV1.effectiveIndexVersion, 1)

        // Revocation drop or earlier issued_at at same serial is rejected.
        XCTAssertThrowsError(try DesktopIndexState(accepting: v2s4DroppedRev, after: stateV1)) {
            XCTAssertEqual($0 as? DesktopAppError, .rollback)
        }
        XCTAssertThrowsError(try DesktopIndexState(accepting: v2s4EarlierIssued, after: stateV1)) {
            XCTAssertEqual($0 as? DesktopAppError, .rollback)
        }
        XCTAssertThrowsError(try DesktopIndexState(accepting: v2s3, after: stateV1)) {
            XCTAssertEqual($0 as? DesktopAppError, .rollback)
        }

        // Same-serial v1 -> v2 upgrade succeeds and round-trips through JSON.
        let stateV2 = try DesktopIndexState(accepting: v2s4, after: stateV1)
        XCTAssertEqual(stateV2.indexVersion, 2)
        XCTAssertTrue(stateV2.matches(v2s4))
        let encoded = try JSONEncoder().encode(stateV2)
        let decoded = try PluginJSON.decode(DesktopIndexState.self, from: encoded, limit: DesktopAppIndex.maxBytes)
        XCTAssertEqual(decoded, stateV2)

        // Idempotent v2 acceptance works; downgrade to v1 or v2 equivocation at same serial fails.
        XCTAssertEqual(try DesktopIndexState(accepting: v2s4, after: stateV2), stateV2)
        XCTAssertThrowsError(try DesktopIndexState(accepting: v1s4, after: stateV2)) {
            XCTAssertEqual($0 as? DesktopAppError, .rollback)
        }
        XCTAssertThrowsError(try DesktopIndexState(accepting: v2s4Equivocation, after: stateV2)) {
            XCTAssertEqual($0 as? DesktopAppError, .rollback)
        }
        XCTAssertThrowsError(try DesktopIndexState(accepting: v1s3, after: stateV2)) {
            XCTAssertEqual($0 as? DesktopAppError, .rollback)
        }

        // Higher serial always advances cleanly.
        let stateV1Next = try DesktopIndexState(accepting: v1s5, after: stateV2)
        XCTAssertEqual(stateV1Next.serial, 5)
        XCTAssertEqual(stateV1Next.effectiveIndexVersion, 1)
    }

    private func signedIndex(version: Int, domainVersion: Int, serial: UInt64,
                             issuedAt: String = "2026-12-10T00:00:00Z",
                             expiresAt: String = "2026-12-20T00:00:00Z",
                             icon: IndexIconRef? = nil,
                             rawIconJSON: String? = nil,
                             revoked: [DesktopRevocation] = []) throws -> Data {
        let iconFragment: String
        if let rawIconJSON {
            iconFragment = #","icon":\#(rawIconJSON)"#
        } else if let icon {
            iconFragment = #","icon":{"url":"\#(icon.url)","sha256":"\#(icon.sha256)","size":\#(icon.size)}"#
        } else {
            iconFragment = ""
        }
        let revokedJSON = revoked.map { #"{"id":"\#($0.id)","version":"\#($0.version)"}"# }.joined(separator: ",")
        let payload = Data("""
        {"format":"cchouse-desktop-app-index","version":\(version),"serial":\(serial),"issued_at":"\(issuedAt)","expires_at":"\(expiresAt)","apps":[{"id":"claude-desktop","name":"Claude Desktop","version":"2.0.0","min_app_version":"0.1.25"\(iconFragment),"variants":[{"base_disk_id":"\(Self.diskA)","architecture":"arm64","manifest_sha256":"\(Self.manifestDigest)","manifest_size":128,"artifacts":[{"sha256":"\(Self.artifactDigest)","size":10,"url":"\(Self.pkgURL)"}]}]}],"revoked":[\(revokedJSON)]}
        """.utf8)
        let domain = "cchouse-desktop-app-index-v\(domainVersion)\0"
        let sig = try signer.signature(for: Data(domain.utf8) + payload)
        return Data("""
        {"payload":"\(DesktopAppRules.base64URL(payload))","signatures":[{"key_id":"\(DesktopAppRules.keyID(signer.publicKey))","sig":"\(DesktopAppRules.base64URL(sig))"}]}
        """.utf8)
    }
}
