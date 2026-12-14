import CCHCore
import CryptoKit
import Darwin
import Foundation
import os
import XCTest
@testable import CCHouseKit

final class PluginIndexTests: XCTestCase {
    private static let fixedNow = Date(timeIntervalSince1970: 1796126400) // 2026-12-01T12:00:00Z
    private static let issued = "2026-12-01T00:00:00Z"
    private static let expires = "2026-12-02T00:00:00Z"
    private static let archiveDigest = String(repeating: "a", count: 64)
    private static let iconDigest = String(repeating: "b", count: 64)
    private static let archiveURL = "https://cchouse.app/plugins/magpie.tar.gz"
    private let signingKey = Curve25519.Signing.PrivateKey()
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots {
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            while let child = enumerator?.nextObject() as? URL {
                if (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    _ = chmod(child.path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        StubProtocol.set(nil)
    }

    func testV2PluginIndexWithAndWithoutIcon() throws {
        let icon = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 7349)
        let withIcon = try PluginIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 3, icon: icon),
            keys: [signingKey.publicKey], now: Self.fixedNow
        )
        XCTAssertEqual(withIcon.version, 2)
        XCTAssertEqual(withIcon.serial, 3)
        XCTAssertEqual(withIcon.plugins.first?.icon, icon)

        let withoutIcon = try PluginIndex.verify(
            try signedIndex(version: 2, domainVersion: 2, serial: 3, icon: nil),
            keys: [signingKey.publicKey], now: Self.fixedNow
        )
        XCTAssertEqual(withoutIcon.version, 2)
        XCTAssertNil(withoutIcon.plugins.first?.icon)
    }

    func testCrossDomainSignaturesAndV1IconRejected() throws {
        let icon = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 128)
        let v2SignedAsV1 = try signedIndex(version: 2, domainVersion: 1, serial: 3, icon: icon)
        XCTAssertThrowsError(try PluginIndex.verify(v2SignedAsV1, keys: [signingKey.publicKey], now: Self.fixedNow)) {
            XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
        }

        let v1SignedAsV2 = try signedIndex(version: 1, domainVersion: 2, serial: 3, icon: nil)
        XCTAssertThrowsError(try PluginIndex.verify(v1SignedAsV2, keys: [signingKey.publicKey], now: Self.fixedNow)) {
            XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
        }

        let v1WithIcon = try signedIndex(version: 1, domainVersion: 1, serial: 3, icon: icon)
        XCTAssertThrowsError(try PluginIndex.verify(v1WithIcon, keys: [signingKey.publicKey], now: Self.fixedNow)) {
            XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
        }
    }

    func testV2PluginIconRejectsAppCategoryAndMalformedRefs() throws {
        let d = Self.iconDigest
        let other = String(repeating: "c", count: 64)
        let badRefs: [(String, String)] = [
            ("apps category", #"{"url":"https://cchouse.app/apps/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("http", #"{"url":"http://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("wrong host", #"{"url":"https://evil.example/plugins/icons/\#(d).png","sha256":"\#(d)","size":100}"#),
            ("digest mismatch", #"{"url":"https://cchouse.app/plugins/icons/\#(other).png","sha256":"\#(d)","size":100}"#),
            ("zero size", #"{"url":"https://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":0}"#),
            ("oversized", #"{"url":"https://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":65537}"#),
            ("extra key", #"{"url":"https://cchouse.app/plugins/icons/\#(d).png","sha256":"\#(d)","size":100,"x":1}"#),
        ]
        for (label, rawIcon) in badRefs {
            let env = try signedIndex(version: 2, domainVersion: 2, serial: 3, rawIconJSON: rawIcon)
            XCTAssertThrowsError(try PluginIndex.verify(env, keys: [signingKey.publicKey], now: Self.fixedNow), label) {
                XCTAssertEqual($0 as? PluginStoreError, .pluginInvalid)
            }
        }
    }

    func testFetchOfficialIndexPrefersV2FallsBackToV1AndPersistsAcrossRestart() async throws {
        let paths = try makeRoot()
        let store = PluginArtifactStore(paths: paths, keys: [signingKey.publicKey],
                                        https: PluginHTTPS(testProtocol: StubProtocol.self),
                                        now: { Self.fixedNow })
        let icon = IndexIconRef(url: "https://cchouse.app/plugins/icons/\(Self.iconDigest).png",
                                sha256: Self.iconDigest, size: 512)
        let v1s3 = try signedIndex(version: 1, domainVersion: 1, serial: 3, icon: nil)
        let v2s3 = try signedIndex(version: 2, domainVersion: 2, serial: 3, icon: icon)

        // 1. v2 returns 404 -> transparent fallback to v1.
        let requested = OSAllocatedUnfairLock(initialState: [URL]())
        StubProtocol.set { request in
            if let url = request.url { requested.withLock { $0.append(url) } }
            if request.url == PluginIndex.officialV2URL { return (404, Data()) }
            if request.url == PluginIndex.officialURL { return (200, v1s3) }
            return (404, Data())
        }
        let first = try await store.fetchOfficialIndex()
        XCTAssertEqual(first.version, 1)
        XCTAssertEqual(first.serial, 3)
        XCTAssertEqual(requested.withLock { $0 }, [PluginIndex.officialV2URL, PluginIndex.officialURL])
        XCTAssertEqual(try store.acceptedIndex().serial, 3)
        XCTAssertEqual(try store.acceptedIndex().version, 1)

        // 2. Now v2 is deployed at the SAME serial=3 -> one-way v1 -> v2 upgrade succeeds & persists!
        requested.withLock { $0.removeAll() }
        StubProtocol.set { request in
            if let url = request.url { requested.withLock { $0.append(url) } }
            if request.url == PluginIndex.officialV2URL { return (200, v2s3) }
            return (500, Data())
        }
        let upgraded = try await store.fetchOfficialIndex()
        XCTAssertEqual(upgraded.version, 2)
        XCTAssertEqual(upgraded.serial, 3)
        XCTAssertEqual(upgraded.plugins.first?.icon, icon)
        XCTAssertEqual(requested.withLock { $0 }, [PluginIndex.officialV2URL])

        // 3. Offline restart reads persisted v2 index cleanly.
        let reloaded = try PluginArtifactStore(paths: paths, keys: [signingKey.publicKey],
                                               now: { Self.fixedNow }).acceptedIndex()
        XCTAssertEqual(reloaded.version, 2)
        XCTAssertEqual(reloaded.plugins.first?.icon, icon)

        // 4. Downgrade back to v1 serial=3 or rolled-back v2 serial=2 is rejected as rollback.
        do {
            _ = try await store.acceptSignedIndex(v1s3)
            XCTFail("Expected rollback when downgrading v2 serial=3 to v1 serial=3")
        } catch {
            XCTAssertEqual(error as? PluginStoreError, .indexRollback)
        }
        let v2s2 = try signedIndex(version: 2, domainVersion: 2, serial: 2, icon: icon)
        StubProtocol.set { request in
            if request.url == PluginIndex.officialV2URL { return (200, v2s2) }
            return (200, v1s3)
        }
        do {
            _ = try await store.fetchOfficialIndex()
            XCTFail("Expected rollback without falling back to v1")
        } catch {
            XCTAssertEqual(error as? PluginStoreError, .indexRollback)
        }

        // 5. Higher serial v1 (serial=4) is still accepted if v2 is unavailable.
        let v1s4 = try signedIndex(version: 1, domainVersion: 1, serial: 4, icon: nil)
        StubProtocol.set { request in
            if request.url == PluginIndex.officialV2URL { return (404, Data()) }
            if request.url == PluginIndex.officialURL { return (200, v1s4) }
            return (404, Data())
        }
        let next = try await store.fetchOfficialIndex()
        XCTAssertEqual(next.version, 1)
        XCTAssertEqual(next.serial, 4)
    }

    private func makeRoot() throws -> CCHPaths {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cch-pidx-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try DataLayout.prepare(root)
        roots.append(root)
        return CCHPaths(root: root)
    }

    private func signedIndex(version: Int, domainVersion: Int, serial: UInt64,
                             icon: IndexIconRef? = nil, rawIconJSON: String? = nil) throws -> Data {
        let iconFragment: String
        if let rawIconJSON {
            iconFragment = #","icon":\#(rawIconJSON)"#
        } else if let icon {
            iconFragment = #","icon":{"url":"\#(icon.url)","sha256":"\#(icon.sha256)","size":\#(icon.size)}"#
        } else {
            iconFragment = ""
        }
        let raw = Data("""
        {"format":"cchouse-plugin-index","version":\(version),"serial":\(serial),"issued_at":"\(Self.issued)","expires_at":"\(Self.expires)","plugins":[{"id":"magpie","name":"Magpie","version":"0.1.0","sha256":"\(Self.archiveDigest)","size":1024,"url":"\(Self.archiveURL)"\(iconFragment)}]}
        """.utf8)
        let domain = "cchouse-plugin-index-v\(domainVersion)\0"
        let sig = try signingKey.signature(for: Data(domain.utf8) + raw)
        let keyID = String(PluginTreeDigest.hex(SHA256.hash(data: signingKey.publicKey.rawRepresentation)).prefix(16))
        return Data("""
        {"payload":"\(DesktopAppRules.base64URL(raw))","signatures":[{"key_id":"\(keyID)","sig":"\(DesktopAppRules.base64URL(sig))"}]}
        """.utf8)
    }

    private final class StubProtocol: URLProtocol {
        private static let handler = OSAllocatedUnfairLock<(@Sendable (URLRequest) -> (Int, Data))?>(initialState: nil)

        static func set(_ block: (@Sendable (URLRequest) -> (Int, Data))?) {
            handler.withLock { $0 = block }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let block = Self.handler.withLock({ $0 }), let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            let (status, body) = block(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": "\(body.count)"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client?.urlProtocol(self, didLoad: body) }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
}
