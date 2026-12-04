import XCTest
@testable import CCHCore

final class RuntimeManifestTests: XCTestCase {
    private let fixture = """
    {
      "schema_version": 1,
      "manifest_version": "test-20261204",
      "disk_id": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "required_free_bytes": 10000000000,
      "mirrors": {
        "debian_cloud": [{"base_url": "https://cloud.example.org/images/cloud/trixie/", "allowed_hosts": ["cloud.example.org"]}],
        "debian_main": [{"base_url": "https://main.example.org/debian/", "allowed_hosts": ["main.example.org"]}],
        "debian_security": [{"base_url": "https://security.example.org/debian-security/", "allowed_hosts": ["security.example.org"]}],
        "snapshot": {
          "base_url": "https://snapshot.example.org/archive/",
          "allowed_hosts": ["snapshot.example.org"],
          "timestamp": "20261204T000000Z",
          "max_concurrency": 2
        }
      },
      "debian_image": {
        "build": "20261130-2678",
        "relative_path": "20261130-2678/debian-arm64.tar.xz",
        "size_bytes": 320000000,
        "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      },
      "packages_index": {
        "resource": "guest/Packages",
        "sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
      },
      "deb_packages": [
        {
          "name": "chromium", "version": "1.0", "arch": "arm64", "archive": "debian_security",
          "pool_path": "pool/updates/main/c/chromium/chromium_1.0_arm64.deb",
          "filename": "chromium_1.0_arm64.deb",
          "size_bytes": 81000000,
          "sha256": "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
        },
        {
          "name": "common-data", "version": "1.0", "arch": "all", "archive": "debian_main",
          "pool_path": "pool/main/c/common-data/common-data_1.0_all.deb",
          "filename": "common-data_1.0_all.deb",
          "size_bytes": 900000,
          "sha256": "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        }
      ],
      "claude_code": {
        "version": "2.0.0",
        "zst_url": "https://downloads.example.org/2.0.0/claude.zst",
        "zst_size_bytes": 58000000,
        "zst_sha256": "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
        "raw_url": "https://cdn.example.org/2.0.0/claude",
        "raw_size_bytes": 187000000,
        "raw_sha256": "0000000000000000000000000000000000000000000000000000000000000000",
        "allowed_hosts": ["downloads.example.org", "cdn.example.org"]
      }
    }
    """

    func testValidSignedSchemaDecodesValidatesAndRoundTrips() throws {
        let manifest = try decode(fixture)
        try manifest.validate()
        XCTAssertEqual(manifest.debPackages.map(\.archive), [.debianSecurity, .debianMain])
        XCTAssertEqual(manifest.debPackages.map(\.arch), ["arm64", "all"])
        XCTAssertEqual(try JSONDecoder().decode(RuntimeManifest.self, from: JSONEncoder().encode(manifest)), manifest)
    }

    func testInvalidSchemaVersionAndEmptyPackagesAreRejected() throws {
        try reject(#""schema_version": 1"#, with: #""schema_version": 2"#, as: .unsupportedSchemaVersion(2))
        let empty = try XCTUnwrap(fixture.range(of: #""deb_packages": \[[\s\S]*?\]"#, options: .regularExpression))
        XCTAssertThrowsError(try decode(fixture.replacingCharacters(in: empty, with: #""deb_packages": []"#)).validate()) {
            XCTAssertEqual($0 as? RuntimeManifest.ValidationError, .emptyDebPackages)
        }
    }

    func testMirrorURLsRequireHTTPSAndTheirOwnAllowedHostWithoutUserinfo() throws {
        try reject("https://cloud.example.org", with: "http://cloud.example.org", as: .invalidURL("mirrors.debian_cloud[0]"))
        try reject("https://main.example.org", with: "https://main.example.org.evil.example", as: .invalidURL("mirrors.debian_main[0]"))
        var withUserInfo = try XCTUnwrap(URLComponents(string: "https://security.example.org"))
        withUserInfo.user = "fixture-user"
        withUserInfo.password = "fixture-password"
        try reject("https://security.example.org", with: try XCTUnwrap(withUserInfo.string), as: .invalidURL("mirrors.debian_security[0]"))
        try reject("https://snapshot.example.org", with: "http://snapshot.example.org", as: .invalidURL("mirrors.snapshot"))
        try reject(#"["snapshot.example.org"]"#, with: "[]", as: .emptyAllowedHosts("mirrors.snapshot"))
    }

    func testClaudeURLsRequireHTTPSAndAllowedHostsWithoutUserinfo() throws {
        try reject("https://downloads.example.org", with: "http://downloads.example.org", as: .invalidURL("claude_code.zst_url"))
        try reject("https://cdn.example.org", with: "https://other.example.org", as: .invalidURL("claude_code.raw_url"))
        try reject("https://cdn.example.org", with: "https://@cdn.example.org", as: .invalidURL("claude_code.raw_url"))
        try reject(#"["downloads.example.org", "cdn.example.org"]"#, with: "[]", as: .emptyAllowedHosts("claude_code.zst_url"))
    }

    func testURLsAllowTheDefaultPortAndRejectOtherPortsQueriesAndFragments() throws {
        let explicitDefault = fixture.replacingOccurrences(of: "https://cloud.example.org", with: "https://cloud.example.org:443")
        try decode(explicitDefault).validate()
        try reject("https://cloud.example.org", with: "https://cloud.example.org:8443", as: .invalidURL("mirrors.debian_cloud[0]"))
        try reject("/images/cloud/trixie/", with: "/images/cloud/trixie/?variant=alternate", as: .invalidURL("mirrors.debian_cloud[0]"))
        try reject("/2.0.0/claude.zst", with: "/2.0.0/claude.zst#asset", as: .invalidURL("claude_code.zst_url"))
        try reject("https://cdn.example.org", with: "https://cdn.example.org:80", as: .invalidURL("claude_code.raw_url"))
    }

    func testEachMirrorGroupRequiresASource() throws {
        for field in ["debian_cloud", "debian_main", "debian_security"] {
            let range = try XCTUnwrap(fixture.range(of: #""\#(field)": \[\{[^\n]+\}\]"#, options: .regularExpression))
            try reject(String(fixture[range]), with: #""\#(field)": []"#, as: .emptyMirrors("mirrors.\(field)"))
        }
    }

    func testClaudeVersionAndDebianArchitecturesFollowTheRuntimeContract() throws {
        let prerelease = fixture.replacingOccurrences(of: #""version": "2.0.0""#, with: #""version": "2.0.0-preview.1""#)
        try decode(prerelease).validate()
        try reject(#""version": "2.0.0""#, with: #""version": "../2.0.0""#, as: .invalidClaudeVersion)
        try reject(#""version": "2.0.0""#, with: #""version": "12345.0.0""#, as: .invalidClaudeVersion)
        try reject(#""arch": "arm64""#, with: #""arch": "amd64""#, as: .invalidDebArchitecture("amd64"))
        try reject(#""arch": "all""#, with: #""arch": "ALL""#, as: .invalidDebArchitecture("ALL"))
    }

    func testEveryDigestRequires64LowercaseHexBytes() throws {
        let fields = [
            ("a", "disk_id"), ("b", "debian_image.sha256"), ("c", "packages_index.sha256"),
            ("d", "deb_packages[0].sha256"), ("f", "claude_code.zst_sha256"), ("0", "claude_code.raw_sha256")
        ]
        for (digit, field) in fields {
            try reject(String(repeating: digit, count: 64), with: String(repeating: "A", count: 64), as: .invalidSHA256(field))
        }
        try reject(String(repeating: "a", count: 64), with: String(repeating: "0", count: 63), as: .invalidSHA256("disk_id"))
        try reject(String(repeating: "a", count: 64), with: String(repeating: "g", count: 64), as: .invalidSHA256("disk_id"))
    }

    func testRelativePathsAndFilenamesStayInsideTheirDestination() throws {
        for path in ["", "/disk.tar.xz", "a/../disk.tar.xz", "a/%2e%2e/disk.tar.xz", "https://other.example.org/disk"] {
            try reject("20261130-2678/debian-arm64.tar.xz", with: path, as: .invalidRelativePath("debian_image.relative_path"))
        }
        try reject("pool/main/c/common-data/", with: "pool/../", as: .invalidRelativePath("deb_packages[1].pool_path"))
        try reject(#""filename": "common-data_1.0_all.deb""#, with: #""filename": "outside/file.deb""#,
                   as: .invalidRelativePath("deb_packages[1].filename"))
        try reject("guest/Packages", with: #"guest/\u0000Packages"#, as: .invalidRelativePath("packages_index.resource"))
    }

    func testZeroSizesAndDuplicateFilenamesAreRejected() throws {
        for (size, field) in [
            ("10000000000", "required_free_bytes"), ("320000000", "debian_image.size_bytes"),
            ("81000000", "deb_packages[0].size_bytes"), ("58000000", "claude_code.zst_size_bytes"),
            ("187000000", "claude_code.raw_size_bytes")
        ] {
            try reject(size, with: "0", as: .invalidSize(field))
        }
        try reject(#""filename": "common-data_1.0_all.deb""#, with: #""filename": "chromium_1.0_arm64.deb""#,
                   as: .duplicateFilename("chromium_1.0_arm64.deb"))
        try reject(#""filename": "common-data_1.0_all.deb""#, with: #""filename": "CHROMIUM_1.0_ARM64.DEB""#,
                   as: .duplicateFilename("CHROMIUM_1.0_ARM64.DEB"))
    }

    func testSnapshotRequiresPinnedTimestampAndConcurrencyOfOneOrTwo() throws {
        try decode(fixture.replacingOccurrences(of: #""max_concurrency": 2"#, with: #""max_concurrency": 1"#)).validate()
        for limit in [0, 3] {
            try reject(#""max_concurrency": 2"#, with: #""max_concurrency": \#(limit)"#, as: .invalidSnapshotConcurrency(limit))
        }
        try reject("20261204T000000Z", with: "latest", as: .invalidSnapshotTimestamp)
    }

    private func decode(_ json: String) throws -> RuntimeManifest {
        try JSONDecoder().decode(RuntimeManifest.self, from: Data(json.utf8))
    }

    private func reject(_ text: String, with replacement: String, as expected: RuntimeManifest.ValidationError,
                        file: StaticString = #filePath, line: UInt = #line) throws {
        let changed = fixture.replacingOccurrences(of: text, with: replacement)
        XCTAssertNotEqual(changed, fixture, file: file, line: line)
        let manifest = try decode(changed)
        XCTAssertThrowsError(try manifest.validate(), file: file, line: line) {
            XCTAssertEqual($0 as? RuntimeManifest.ValidationError, expected, file: file, line: line)
        }
    }
}
