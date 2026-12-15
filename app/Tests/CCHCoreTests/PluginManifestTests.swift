import CryptoKit
import Foundation
import XCTest
@testable import CCHCore

final class PluginManifestTests: XCTestCase {
    private static let manifest = #"{"schema":0,"id":"hello-http","name":"Hello HTTP","version":"0.1.0","arch":"linux-arm64","entry":"bin/hello-http","health":{"path":"/healthz"},"http":{"methods":["GET"],"path_prefixes":["/v1/"],"response_types":["text/plain"]},"capabilities":["http"]}"#

    func testManifestDefaultsAndLiteralArgs() throws {
        let withArgs = Self.manifest.replacingOccurrences(of: #""health":"#, with: #""args":["$literal","--quiet"],"health":"#)
        let manifest = try PluginManifest.decode(Data(withArgs.utf8))
        XCTAssertEqual(manifest.name, "Hello HTTP")
        XCTAssertEqual(manifest.args, ["$literal", "--quiet"])
        XCTAssertEqual(manifest.health.intervalMS, 5000)
        XCTAssertEqual(manifest.resources.memoryMaxMiB, 256)
        XCTAssertEqual(manifest.resources.cpuMaxPct, 100)
        XCTAssertEqual(manifest.resources.pidsMax, 128)
    }

    func testManifestRejectsUnexpectedJSONAndInvalidValues() {
        let substitutions = [
            (#""schema":0"#, #""schema":0.0"#),
            (#""schema":0"#, #""schema":0,"\u0073chema":0"#),
            (#""schema":0"#, #""schema":0,"env":{}"#),
            (#""schema":0"#, #""schema":0,"listen_port":1234"#),
            (#""schema":0"#, #""schema":0,"resources":{"uid":1000}"#),
            (#""schema":0"#, #""schema":0,"description":null"#),
            (#""schema":0"#, #""schema":0,"args":["\u0000"]"#),
            (#""path":"/healthz""#, #""path":"/healthz","interval_ms":"5000""#),
            (#""path":"/healthz""#, #""path":"/healthz","extra":true"#),
            (#""path":"/healthz""#, #""path":"/a/%2E%2e/b""#),
            (#""methods":["GET"]"#, #""methods":["GET","GET"]"#),
            (#""methods":["GET"]"#, #""methods":["GET"],"extra_request_headers":["cookie"]"#),
            (#""methods":["GET"]"#, #""methods":["GET"],"extra_request_headers":["x-forwarded-hello"]"#),
            (#""path_prefixes":["/v1/"]"#, #""path_prefixes":["/v1"]"#),
            (#""text/plain""#, #""text/event-stream""#),
            (#""bin/hello-http""#, #""bin/../hello-http""#),
            (#""Hello HTTP""#, #""\u202eHello HTTP""#),
            (#""0.1.0""#, #""00.1.0""#),
        ]
        for (original, replacement) in substitutions {
            let input = Self.manifest.replacingOccurrences(of: original, with: replacement)
            XCTAssertNotEqual(input, Self.manifest)
            XCTAssertThrowsError(try PluginManifest.decode(Data(input.utf8)), replacement)
        }
        let bytes = Data(Self.manifest.utf8)
        XCTAssertThrowsError(try PluginManifest.decode(Data([0xef, 0xbb, 0xbf]) + bytes))
        XCTAssertThrowsError(try PluginManifest.decode(bytes + Data([0xff])))
        XCTAssertThrowsError(try PluginManifest.decode(bytes + Data(repeating: 32, count: PluginManifest.maxBytes)))
    }

    func testFrozenTreeVector() throws {
        struct Vector: Decodable {
            let sha256: String
            let entry: String
            let directories: [String]
            let files: [String: String]
        }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/plugin-tree-sha256.json")
        let vector = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: fixture))
        var nodes = vector.directories.reversed().map { PluginTreeDigest.Node($0, contents: .directory) }
        for (path, text) in vector.files {
            let content = Data(text.utf8)
            let digest = PluginTreeDigest.hex(SHA256.hash(data: content))
            nodes.append(.init(path, contents: .file(length: content.count, sha256: digest,
                                                     executable: path == vector.entry)))
        }
        XCTAssertEqual(PluginTreeDigest.digest(nodes), vector.sha256)
    }

    func testPathsKeepLayout3AndRejectInvalidPathParameters() throws {
        let paths = CCHPaths(root: FileManager.default.temporaryDirectory)
        let account = try XCTUnwrap(AccountID("hello-http"))
        XCTAssertEqual(DataLayout.currentVersion, "3")
        XCTAssertEqual(paths.accountPluginsFile(account).lastPathComponent, "plugins.json")
        XCTAssertTrue(try XCTUnwrap(paths.pluginSecret(account, pluginID: "hello-http")).path
            .hasSuffix("/secrets/plugins/hello-http/hello-http.json"))
        let hostActivation = paths.pluginHostActivationFile
        XCTAssertEqual(hostActivation.path, paths.root.appendingPathComponent("secrets/host-activation/state.json").path)
        let sameName = try XCTUnwrap(AccountID("host-activation"))
        XCTAssertNotEqual(hostActivation, FileSecretStore(root: paths.root).file(sameName))
        XCTAssertNil(paths.pluginSecret(account, pluginID: "../hello-http"))
        XCTAssertNil(paths.pluginArtifact("../hello-http"))
    }

    /// HR-3: Host plugin ID validation enforces <= 27 bytes to match guest `cchp-<id>` <= 32 bytes.
    func testPluginIDMaxLengthIs27Bytes() throws {
        let valid27 = String(repeating: "a", count: 27)
        let invalid28 = String(repeating: "a", count: 28)
        let invalid32 = String(repeating: "a", count: 32)

        let okManifest = Self.manifest.replacingOccurrences(of: #""id":"hello-http""#, with: #""id":"\#(valid27)""#)
        XCTAssertEqual(try PluginManifest.decode(Data(okManifest.utf8)).id, valid27)

        for bad in [invalid28, invalid32] {
            let badManifest = Self.manifest.replacingOccurrences(of: #""id":"hello-http""#, with: #""id":"\#(bad)""#)
            XCTAssertThrowsError(try PluginManifest.decode(Data(badManifest.utf8)), "Expected \(bad.count)-byte plugin ID to fail")
        }

        let paths = CCHPaths(root: FileManager.default.temporaryDirectory)
        let account32 = try XCTUnwrap(AccountID(String(repeating: "b", count: 32)))
        XCTAssertNotNil(paths.pluginSecret(account32, pluginID: valid27))
        XCTAssertNil(paths.pluginSecret(account32, pluginID: invalid28))
    }
}
