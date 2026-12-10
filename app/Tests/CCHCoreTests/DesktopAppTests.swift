import CryptoKit
import XCTest
@testable import CCHCore

final class DesktopAppTests: XCTestCase {
    let payload = Data(#"{"format":"cchouse-desktop-app-index","version":1,"serial":1,"issued_at":"2026-12-10T00:00:00Z","expires_at":"2026-12-11T00:00:00Z","apps":[],"revoked":[]}"#.utf8)
    let manifest = Data(#"{"version":1,"app_id":"claude-desktop","app_version":"1:2.0~rc1-1","base_disk_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","architecture":"arm64","packages":[{"name":"claude-desktop","version":"1:2.0~rc1-1","architecture":"arm64","size":9,"sha256":"97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"}],"base_packages":[],"ext4_peak_bytes":1073741824,"ext4_peak_inodes":4096,"apfs_growth_bytes":1200000000,"keyring_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}"#.utf8)
    let packageDigest = "97accc7293a3380ffa30e06c1efa796c4e690ed3144ea8cd18b60b55896e9760"

    func testSharedByteVectors() throws {
        let publicKey = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
        let bytes = Data(stride(from: 0, to: publicKey.utf8.count, by: 2).map {
            UInt8(String(Array(publicKey)[$0...$0 + 1]), radix: 16)!
        })
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
        let sig = "PAuS2oBrsc1mhfvCcPsrhKING6K2GabsAMNp_KhG02ElV627dxqprZFd83QvtOQtTbHwYuNzHkV1dnelRAclAw"
        let envelope = Data("""
        {"payload":"\(DesktopAppRules.base64URL(payload))","signatures":[{"key_id":"21fe31dfa154a261","sig":"\(sig)"}]}
        """.utf8)
        let now = try XCTUnwrap(DesktopAppRules.date("2026-12-10T12:00:00Z"))
        let index = try DesktopAppIndex.verify(envelope, keys: [key], now: now)
        XCTAssertEqual(index.payloadDigest, "c328502fa5f04bd34232c9d9b353da5a9ab347257e691215c6749eca8642b70f")
        XCTAssertFalse(DesktopAppIndex.productionKeys.contains { DesktopAppRules.keyID($0) == "21fe31dfa154a261" })
        XCTAssertThrowsError(try DesktopAppIndex.verify(envelope, now: now))
        XCTAssertThrowsError(try DesktopAppIndex.verify(envelope, keys: [key], now: index.expires))
        let verified = try DesktopAppManifest.decode(manifest)
        XCTAssertEqual(DesktopAppRules.digest(manifest), "fd2ee2569423d316e913871ad7b1d56e0a6914813d9196d0209332ef43c99c81")
        XCTAssertEqual(verified.packages.map(\.sha256), [packageDigest])
        XCTAssertEqual(DesktopAppRules.digest(Data("test deb\n".utf8)), packageDigest)
        XCTAssertNotEqual(DesktopAppRules.digest(Data("test deb\r".utf8)), packageDigest)
        XCTAssertThrowsError(try DesktopAppManifest.decode(Data([0xef, 0xbb, 0xbf]) + manifest))
        for field in [#""version":1,"#, #""extra":1,"#, #""extra":null,"#] {
            XCTAssertThrowsError(try DesktopAppManifest.decode(Data("{".utf8) + Data(field.utf8) + manifest.dropFirst()))
        }
    }

    func testProductionKeysArePrimaryThenBackup() {
        let keys = DesktopAppIndex.productionKeys
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotEqual(keys.first?.rawRepresentation, keys.last?.rawRepresentation)
        XCTAssertEqual(keys.map(DesktopAppRules.keyID), ["56983ecc22cfa583", "84e4881db61dabfd"])
    }

    func testDebianOrderingAndEquivalence() throws {
        let values = try ["1:2.0~rc1-1", "1:2.0-1", "1:2.0-1+b1", "2:1.0-1"].map {
            try XCTUnwrap(DebianVersion($0))
        }
        XCTAssertEqual(values.reversed().sorted().map(\.rawValue), values.map(\.rawValue))
        XCTAssertEqual(DebianVersion("0:1.00-0"), DebianVersion("1.0"))
        XCTAssertLessThan(try XCTUnwrap(DebianVersion("1~~")), try XCTUnwrap(DebianVersion("1~")))
        XCTAssertNotNil(DebianVersion("1:1:2:"))
        for invalid in ["", "a1", "-1", "1:", "1-", "1/2", "1_2", "１", "1\n"] {
            XCTAssertNil(DebianVersion(invalid), invalid)
        }
    }
}
