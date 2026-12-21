import Darwin
import XCTest
@testable import CCHCore

// Regression tests for the M1b security review (app/M1B-REVIEW.md, Codex P1 items).

final class SecretStorePolicyTests: XCTestCase {
    func testXCTestAlwaysUsesMemory() {
        XCTAssertTrue(SecretStorePolicy.isUnderTest)
        XCTAssertEqual(SecretStorePolicy.choose(environment: [:]), .memory)
        XCTAssertEqual(SecretStorePolicy.choose(environment: ["CCH_SECRET_STORE": "file"]), .memory)
        XCTAssertTrue(SecretStorePolicy.make(root: URL(fileURLWithPath: "/nonexistent")) is MemorySecretStore)
    }

    func testRuntimeDefaultIsFile() {
        XCTAssertEqual(SecretStorePolicy.choose(environment: [:], isUnderTest: false), .file)
        XCTAssertEqual(SecretStorePolicy.choose(environment: ["CCHOUSE_HOME": "/tmp/x"], isUnderTest: false), .file)
        for v in ["keychain", "file", "system", ""] {
            XCTAssertEqual(SecretStorePolicy.choose(environment: ["CCH_SECRET_STORE": v], isUnderTest: false), .file, v)
        }
        XCTAssertEqual(SecretStorePolicy.choose(environment: ["CCH_SECRET_STORE": "MEMORY"], isUnderTest: false), .memory)
    }

    func testFactoryRootsFileStoreInHome() throws {
        let root = URL(fileURLWithPath: "/tmp/cch-home-x")
        let s = try XCTUnwrap(SecretStorePolicy.make(root: root, kind: .file) as? FileSecretStore)
        XCTAssertEqual(s.directory.path, "/tmp/cch-home-x/secrets")
        XCTAssertEqual(s.file(AccountID("cc01")!).lastPathComponent, "cc01.json")
        XCTAssertEqual(s.kind, .file)
    }
}

final class SecretStoreTests: XCTestCase {
    var root: URL!
    let id = AccountID("cc01")!
    let secret = ProxySecret(exit: "socks5://u:p@192.0.2.1:1080", front: nil)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cch-secrets-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func mode(_ url: URL) -> mode_t {
        var st = stat(); lstat(url.path, &st); return st.st_mode & 0o777
    }

    func testMemoryStoreRoundTrip() throws {
        let s = MemorySecretStore()
        XCTAssertEqual(s.kind, .memory)
        XCTAssertNil(try s.load(id))
        try s.save(secret, for: id)
        XCTAssertEqual(try s.load(id), secret)
        s.delete(id)
        XCTAssertNil(try s.load(id))
    }

    func testFileStoreIsPrivate() throws {
        let s = FileSecretStore(root: root)
        XCTAssertNil(try s.load(id))
        try s.save(secret, for: id)
        XCTAssertEqual(try s.load(id), secret)
        XCTAssertEqual(mode(s.file(id)), 0o600)
        XCTAssertEqual(mode(s.directory), 0o700)
        // Overwrite keeps 0600 and leaves no temp files behind.
        try s.save(ProxySecret(exit: "socks5://u:q@192.0.2.1:1080"), for: id)
        XCTAssertEqual(mode(s.file(id)), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: s.directory.path), ["cc01.json"])
        try s.delete(id)
        XCTAssertNil(try s.load(id))
    }

    func testFileStoreRejectsLooseModeAndSymlink() throws {
        let s = FileSecretStore(root: root)
        try s.save(secret, for: id)
        chmod(s.file(id).path, 0o644)
        XCTAssertThrowsError(try s.load(id))
        chmod(s.file(id).path, 0o700)
        XCTAssertThrowsError(try s.load(id))
        try s.delete(id)
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try FileOps.writeAtomically(JSONEncoder().encode(secret), to: elsewhere, mode: 0o600)
        try FileManager.default.createSymbolicLink(atPath: s.file(id).path, withDestinationPath: elsewhere.path)
        XCTAssertThrowsError(try s.load(id))
    }

    func testFileStoreRejectsSymlinkedAndLooseSecretsDirectory() throws {
        let outside = root.appendingPathComponent("outside-secrets", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let decoy = outside.appendingPathComponent("\(id.rawValue).json")
        try FileOps.writeAtomically(JSONEncoder().encode(secret), to: decoy, mode: 0o600)

        let s = FileSecretStore(root: root)
        try FileManager.default.createSymbolicLink(atPath: s.directory.path, withDestinationPath: outside.path)
        XCTAssertThrowsError(try s.load(id))
        XCTAssertThrowsError(try s.save(secret, for: id))
        XCTAssertThrowsError(try s.stageReplacement(secret, for: id, transaction: UUID()))
        XCTAssertThrowsError(try s.delete(id))
        XCTAssertThrowsError(try s.accountIDs())

        try FileManager.default.removeItem(at: s.directory)
        try s.save(secret, for: id)
        chmod(s.directory.path, 0o755)
        XCTAssertThrowsError(try s.load(id))
        XCTAssertThrowsError(try s.save(secret, for: id))
        chmod(s.directory.path, 0o700)
        XCTAssertEqual(try s.load(id), secret)
    }

    func testFileStoreRejectsHardlinkedAndOversizedSecretFiles() throws {
        let s = FileSecretStore(root: root)
        try s.save(secret, for: id)
        let hardlink = root.appendingPathComponent("hardlink.json")
        XCTAssertEqual(link(s.file(id).path, hardlink.path), 0)
        XCTAssertThrowsError(try s.load(id))
        unlink(hardlink.path)
        XCTAssertEqual(try s.load(id), secret)

        let huge = Data(repeating: UInt8(ascii: "a"), count: 70_000)
        try FileOps.writeAtomically(huge, to: s.file(id), mode: 0o600)
        XCTAssertThrowsError(try s.load(id))
    }

    func testFileStoreDecodeErrorDoesNotLeakRawSecretContent() throws {
        let s = FileSecretStore(root: root)
        try s.save(secret, for: id)
        let sentinel = "SUPER_SECRET_TOKEN_9f8e7d6c5b"
        let corrupt = Data("{\"exit\": \"socks5://\(sentinel)@192.0.2.1:1080\", \"replacementID\": 12345}".utf8)
        try FileOps.writeAtomically(corrupt, to: s.file(id), mode: 0o600)
        XCTAssertThrowsError(try s.load(id)) { error in
            XCTAssertTrue(error is FileSecretStore.Failure, "expected FileSecretStore.Failure, got \(type(of: error))")
            let rendered = "\(error) \(String(describing: error))"
            XCTAssertFalse(rendered.contains(sentinel), "error leaked secret content: \(rendered)")
            XCTAssertFalse(rendered.contains("typeMismatch"), "error leaked raw DecodingError details: \(rendered)")
        }
    }

    func testFileStoreSupportsSymlinkedDataRootWhileGuardingSecretsSubdir() throws {
        let realRoot = root.appendingPathComponent("real-home", isDirectory: true)
        let linkedRoot = root.appendingPathComponent("linked-home", isDirectory: true)
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: linkedRoot.path, withDestinationPath: realRoot.path)

        let s = FileSecretStore(root: linkedRoot)
        try s.save(secret, for: id)
        XCTAssertEqual(try s.load(id), secret)
        XCTAssertEqual(try s.accountIDs(), [id])
        try s.delete(id)
        XCTAssertNil(try s.load(id))
    }

    func testWriteAtomicallyCreatesWithModeAndRefusesNothingElse() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let f = root.appendingPathComponent("x")
        try FileOps.writeAtomically(Data("a".utf8), to: f, mode: 0o600)
        XCTAssertEqual(mode(f), 0o600)
        try FileOps.writeAtomically(Data("b".utf8), to: f, mode: 0o600)
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "b")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["x"])
        XCTAssertNoThrow(try FileOps.syncDirectory(root))
        XCTAssertThrowsError(try FileOps.syncDirectory(f))
    }
}

final class NetGateTests: XCTestCase {
    func testClosedGateRefusesSetProxy() throws {
        let g = NetGate()
        XCTAssertFalse(g.acceptsTraffic)
        XCTAssertThrowsError(try g.admit(g.current))
        let gen = g.open()
        XCTAssertNoThrow(try g.admit(gen))
        g.close() // entering .stopping
        XCTAssertThrowsError(try g.admit(gen)) { XCTAssertEqual($0 as? NetGate.Revoked, .init(generation: gen)) }
    }

    func testStaleGenerationIsRefused() throws {
        let g = NetGate()
        let first = g.open()
        let second = g.advance()
        XCTAssertNotEqual(first, second)
        XCTAssertThrowsError(try g.admit(first))
        XCTAssertNoThrow(try g.admit(second))
        // Reopening after a stop never revives an old probe's generation.
        g.close()
        let third = g.open()
        XCTAssertThrowsError(try g.admit(second))
        XCTAssertNoThrow(try g.admit(third))
    }
}

final class XrayDiagnosticsTests: XCTestCase {
    // Synthetic credentials with characters that change under JSON / URL escaping.
    let uuid = "3f2b8c1e-9a4d-4e7f-b6c2-1d0e5a7f9b13"
    let nasty = #"pa"ss\wo/rd:%41&x=y ü\"tail-HALF"#
    let ssKey = "q83vEjRWeJq83vEjRWeJq83vEjRWeJq83vEjRWeJq8M="

    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cch-diag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Every spelling of the password a JSON or URL layer could produce.
    var spellings: [String] {
        let json = String(decoding: try! JSONEncoder().encode(nasty), as: UTF8.self).dropFirst().dropLast()
        return [nasty, String(json), nasty.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!,
                Data(nasty.utf8).base64EncodedString(), "tail-HALF", "wo/rd", uuid, ssKey]
    }

    func xrayOutput() -> String {
        let json = String(decoding: try! JSONEncoder().encode(nasty), as: UTF8.self)
        return """
        Xray 26.11.9 (Xray, Penetrates Everything.) started
        [Info] transport/internet/tcp: listening TCP on 127.0.0.1:10880
        [Error] infra/conf: failed to parse config: {"password": \(json), "id": "\(uuid)"}
        [Warning] proxy/trojan: password \(nasty) is weak
        [Error] proxy/shadowsocks_2022: failed to dial 192.0.2.40:443 with psk \(ssKey): i/o timeout
        [Error] transport/internet/reality: handshake failed for \(nasty.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)
        panic: runtime error near "\(nasty)"
        trailing unterminated \(nasty)
        """
    }

    func testCategoriesAreFixedLabels() {
        XCTAssertEqual(XrayDiagnostics.category(of: "Xray 26.11.9 started"), "已启动")
        XCTAssertNil(XrayDiagnostics.category(of: "[Info] accepted tcp:www.example.com:443 tls"))
        XCTAssertEqual(XrayDiagnostics.category(of: "[Error] failed to parse config: x"), "配置被拒绝")
        XCTAssertEqual(XrayDiagnostics.category(of: "[Error] reality: handshake failed"), "TLS/REALITY 握手失败")
        // Xray 26.11.9, REALITY against a server that is not REALITY (verbatim shape, destination elided).
        XCTAssertEqual(XrayDiagnostics.category(of: "2026/12/02 00:04:37.392829 [Info] [214719718] app/proxyman/outbound: app/proxyman/outbound: failed to process outbound traffic > proxy/vless/outbound: failed to find an available destination > common/retry: [x509: certificate signed by unknown authority]"), "TLS/REALITY 握手失败")
        // Routine Info lines at the child's level stay unclassified.
        XCTAssertNil(XrayDiagnostics.category(of: "2026/12/02 00:04:35.328880 [Info] [214719718] transport/internet/tcp: dialing TCP to tcp:192.0.2.7:443"))
        XCTAssertNil(XrayDiagnostics.category(of: "2026/12/02 00:04:35.328853 [Info] [214719718] app/dispatcher: taking detour [exit] for [tcp:ipwho.is:443]"))
        XCTAssertEqual(XrayDiagnostics.category(of: "[Error] failed to dial 192.0.2.4: i/o timeout"), "连接上游失败")
        XCTAssertEqual(XrayDiagnostics.category(of: "[Warning] something"), "警告")
        XCTAssertEqual(XrayDiagnostics.category(of: "[Error] \(nasty)"), "其他错误")
    }

    func testWarningPackagePathsAndMarkersAreClassifiedAccurately() throws {
        // Real Xray 26.x deprecation warnings carry Go package path `common/errors:` and must stay 警告.
        XCTAssertEqual(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Warning] common/errors: WebSocket transport is deprecated and will be removed in a future release"),
            "警告"
        )
        XCTAssertEqual(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Warning] app/proxyman/outbound: outbound tag is deprecated"),
            "警告"
        )
        XCTAssertEqual(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Warning] app/error: deprecated option"),
            "警告"
        )
        // Routine Info lines mentioning package paths stay unclassified.
        XCTAssertNil(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Info] common/errors: initialized")
        )
        XCTAssertNil(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Info] [99] transport/internet/tcp: dialing TCP to tcp:192.0.2.9:443")
        )
        // Warning lines carrying a known failure cause still map to that failure cause.
        XCTAssertEqual(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Warning] common/errors: dial tcp 192.0.2.1:443: connection refused"),
            "连接上游失败"
        )
        XCTAssertEqual(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Warning] common/errors: tls handshake rejected"),
            "TLS/REALITY 握手失败"
        )
        // Genuine errors, dial failures, panics, and fatals are still classified as failures.
        XCTAssertEqual(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Error] common/errors: unknown thing"),
            "其他错误"
        )
        XCTAssertEqual(
            XrayDiagnostics.category(of: "failed to dial tcp 192.0.2.1:443"),
            "连接上游失败"
        )
        XCTAssertEqual(
            XrayDiagnostics.category(of: "panic: runtime error: invalid memory address"),
            "其他错误"
        )
        XCTAssertEqual(
            XrayDiagnostics.category(of: "fatal error: all goroutines are asleep"),
            "其他错误"
        )
        XCTAssertEqual(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Warning] common/errors: panic: unexpected nil"),
            "其他错误"
        )
        XCTAssertEqual(
            XrayDiagnostics.category(of: "2026/12/14 14:21:05.123456 [Info] common/errors: unexpected error: broken stream"),
            "其他错误"
        )

        // Harmless deprecation warnings must not pollute XrayDiagnosticLog.failures.
        let url = dir.appendingPathComponent("warn-only.log")
        let log = try XrayDiagnosticLog(url: url)
        log.feed(Data("""
        Xray 26.11.9 started
        2026/12/14 14:21:05.123456 [Warning] common/errors: WebSocket transport is deprecated
        2026/12/14 14:21:05.123457 [Info] transport/internet/tcp: dialing TCP to tcp:192.0.2.7:443
        """.utf8))
        log.finish(status: 0)
        XCTAssertEqual(log.failures, [])
        let logged = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(logged.contains("WebSocket"))
        XCTAssertFalse(logged.contains("common/errors"))
        XCTAssertTrue(logged.contains("xray: 警告"))
    }

    /// Raw Xray text never reaches disk: zero bytes of any spelling, and every line is a fixed label.
    func testLogContainsOnlyLabelsEvenWithEscapedSecrets() throws {
        let url = dir.appendingPathComponent("xray.log")
        let log = try XrayDiagnosticLog(url: url)
        let blob = Data(xrayOutput().utf8)
        var i = 0
        while i < blob.count { let n = min(5, blob.count - i); log.feed(blob.subdata(in: i..<i + n)); i += n }
        log.finish(status: 23)
        let text = try String(contentsOf: url, encoding: .utf8)
        for s in spellings { XCTAssertFalse(text.contains(s), "leaked \(s)") }
        XCTAssertFalse(text.contains("192.0.2.40"))
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertGreaterThanOrEqual(lines.count, 5)
        for line in lines {
            let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
            XCTAssertEqual(parts.count, 3, line)
            XCTAssertEqual(parts[1], "xray:", line)
            let label = parts[2].replacingOccurrences(of: " (status 23)", with: "")
            XCTAssertTrue(XrayDiagnostics.allLabels.contains(label), line)
        }
        XCTAssertTrue(lines.last!.hasSuffix("xray: 已退出 (status 23)"))
        var st = stat(); lstat(url.path, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
    }

    func testRunawayLineAndCap() throws {
        let url = dir.appendingPathComponent("cap.log")
        let log = try XrayDiagnosticLog(url: url, limit: 300)
        log.feed(Data(("[Error] " + String(repeating: nasty, count: 2000)).utf8)) // no newline, > 16 KiB
        for i in 0..<200 { log.feed(Data("[Error] failed to dial \(i): timeout\n[Warning] w\n".utf8)) }
        log.finish(status: 1)
        let data = try Data(contentsOf: url)
        XCTAssertLessThan(data.count, 400)
        for s in spellings { XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(s)) }
    }

    func testNoRedactorLeftToBypass() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources").standardizedFileURL
        let e = try XCTUnwrap(FileManager.default.enumerator(at: src, includingPropertiesForKeys: nil))
        for case let f as URL in e where f.pathExtension == "swift" {
            let text = try String(contentsOf: f, encoding: .utf8)
            XCTAssertFalse(text.contains("RedactingLogSink"), f.lastPathComponent)
        }
    }
}

final class SerialFDWriterTests: XCTestCase {
    func pair() -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        var one: Int32 = 1
        for f in fds { setsockopt(f, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
        return (fds[0], fds[1])
    }

    func readAvailable(_ fd: Int32) -> Data {
        let flags = fcntl(fd, F_GETFL); _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var out = Data(), buf = [UInt8](repeating: 0, count: 65536)
        while true { let n = recv(fd, &buf, buf.count, 0); if n <= 0 { break }; out.append(buf, count: n) }
        return out
    }

    func testWritesInOrder() {
        let (a, b) = pair(); defer { close(a); close(b) }
        let w = SerialFDWriter(fd: a, generation: 1)
        for i in 0..<50 { w.write(Data("\(i)\n".utf8)) }
        let want = (0..<50).map { "\($0)\n" }.joined()
        var got = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while got.count < want.utf8.count { let n = recv(b, &buf, buf.count, 0); if n <= 0 { break }; got.append(buf, count: n) }
        XCTAssertEqual(String(decoding: got, as: UTF8.self), want)
        w.cancelAndDrain()
    }

    /// The fd-reuse hazard: after cancelAndDrain + close, a reused fd number must never get old data.
    func testNoWriteAfterCancelEvenIfFdNumberIsReused() {
        let (a, b) = pair()
        let w = SerialFDWriter(fd: a, generation: 1)
        // Peer never reads: fill the buffer so later writes block on the writer queue.
        let big = Data(repeating: 0x41, count: 4 << 20)
        w.write(big)
        for _ in 0..<10 { w.write(Data("CLIPBOARD-OF-ACCOUNT-1\n".utf8)) }
        let t0 = Date()
        w.cancelAndDrain() // must return despite the blocked write (shutdown unblocks it)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5)
        XCTAssertTrue(w.isCancelled)
        close(a); close(b)
        // Another connection now gets the same fd number.
        let (c, d) = pair(); defer { close(c); close(d) }
        w.write(Data("LATE\n".utf8))
        w.cancelAndDrain()
        let got = readAvailable(d)
        XCTAssertFalse(String(decoding: got, as: UTF8.self).contains("CLIPBOARD"))
        XCTAssertFalse(String(decoding: got, as: UTF8.self).contains("LATE"))
    }

    func testFailureCallbackOnlyWhileLive() {
        let (a, b) = pair()
        close(b)
        let w = SerialFDWriter(fd: a, generation: 3)
        let failed = expectation(description: "onFailure")
        w.write(Data("x".utf8)) { failed.fulfill() }
        wait(for: [failed], timeout: 2)
        w.cancelAndDrain()
        w.write(Data("y".utf8)) { XCTFail("callback after cancel") }
        w.cancelAndDrain()
        close(a)
    }

    func testCancelIsIdempotent() {
        let (a, b) = pair(); defer { close(a); close(b) }
        let w = SerialFDWriter(fd: a, generation: 1)
        w.cancelAndDrain(); w.cancelAndDrain()
        XCTAssertEqual(w.generation, 1)
    }

    func testSetsNoSigpipeOnPlainSocket() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]) }
        let w = SerialFDWriter(fd: fds[0], generation: 1)
        var opt: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(getsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &opt, &len), 0)
        XCTAssertNotEqual(opt, 0)
        close(fds[1])
        let failed = expectation(description: "onFailure without SIGPIPE")
        w.write(Data("x".utf8)) { failed.fulfill() }
        wait(for: [failed], timeout: 2)
        w.cancelAndDrain()
    }

    func testConcurrentWritesAndCancelNeverCrash() {
        for i in 0..<50 {
            var fds: [Int32] = [-1, -1]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
            let w = SerialFDWriter(fd: fds[0], generation: i)
            close(fds[1])
            w.write(Data(repeating: 0x41, count: 4096))
            w.cancelAndDrain()
            close(fds[0])
        }
    }
}

final class FolderTOCTOUTests: XCTestCase {
    var base: URL!
    var home: String { base.appendingPathComponent("home").path }

    override func setUpWithError() throws {
        let tmp = URL(fileURLWithPath: FolderPolicy.realPath(NSTemporaryDirectory())!)
        base = tmp.appendingPathComponent("cch-fold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("home/proj"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("other"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }

    var proj: String { base.appendingPathComponent("home/proj").path }

    func testInspectResolvesAndRecordsIdentity() throws {
        let s = try FolderPolicy.inspect(proj + "/./")
        XCTAssertEqual(s.realPath, proj)
        XCTAssertThrowsError(try FolderPolicy.inspect(base.appendingPathComponent("nope").path)) {
            XCTAssertEqual($0 as? FolderCheckError, .missing(self.base.appendingPathComponent("nope").path))
        }
        let file = base.appendingPathComponent("f.txt"); FileManager.default.createFile(atPath: file.path, contents: nil)
        XCTAssertThrowsError(try FolderPolicy.inspect(file.path)) { XCTAssertEqual($0 as? FolderCheckError, .notDirectory(file.path)) }
    }

    func testSymlinkIsResolvedAtInspection() throws {
        let link = base.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: proj)
        XCTAssertEqual(try FolderPolicy.inspect(link).realPath, proj)
    }

    func testInPlaceInspectionRefusesLinksBeforeResolution() throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: false)
        try fm.removeItem(atPath: proj)
        XCTAssertThrowsError(try FolderPolicy.inspectInPlace(rawPath: proj)) {
            XCTAssertEqual($0 as? FolderCheckError, .missing(self.proj))
        }
        for target in [base.appendingPathComponent("other").path, home + "/.ssh", home + "/absent"] {
            try fm.createSymbolicLink(atPath: proj, withDestinationPath: target)
            // Even the dangling link must be rejected as a link, not a missing target.
            XCTAssertThrowsError(try FolderPolicy.inspectInPlace(rawPath: proj)) {
                XCTAssertEqual($0 as? FolderCheckError, .changed(self.proj))
            }
            try fm.removeItem(atPath: proj)
        }
        try fm.createDirectory(atPath: proj, withIntermediateDirectories: false)
        try fm.moveItem(atPath: home, toPath: home + "-moved")
        try fm.createSymbolicLink(atPath: home, withDestinationPath: home + "-moved")
        XCTAssertThrowsError(try FolderPolicy.inspectInPlace(rawPath: proj)) {
            XCTAssertEqual($0 as? FolderCheckError, .changed(self.proj))
        }
    }

    func testInPlaceInspectionRequiresExactStoredBytes() throws {
        XCTAssertEqual(try FolderPolicy.inspectInPlace(rawPath: proj), try FolderPolicy.inspect(proj))
        XCTAssertThrowsError(try FolderPolicy.inspectInPlace(rawPath: home + "/PROJ"))
        let accented = home + "/caf\u{e9}"
        try FileManager.default.createDirectory(atPath: accented, withIntermediateDirectories: false)
        let stored = try FolderPolicy.inspect(accented).realPath
        let alternate = [accented, home + "/cafe\u{301}"].first { !$0.utf8.elementsEqual(stored.utf8) }
        let spelling = try XCTUnwrap(alternate)
        XCTAssertEqual(stored, spelling)
        XCTAssertThrowsError(try FolderPolicy.inspectInPlace(rawPath: spelling))
    }

    func testRevalidateRejectsSwapBeforeConfirm() throws {
        let shown = try FolderPolicy.inspect(proj)
        XCTAssertEqual(try FolderPolicy.revalidate(shown, home: home), shown)
        // Replace the directory with a symlink to somewhere else between dialog and click.
        try FileManager.default.removeItem(atPath: proj)
        try FileManager.default.createSymbolicLink(atPath: proj, withDestinationPath: base.appendingPathComponent("other").path)
        XCTAssertThrowsError(try FolderPolicy.revalidate(shown, home: home)) { XCTAssertEqual($0 as? FolderCheckError, .changed(self.proj)) }
    }

    func testRevalidateRejectsRecreatedDirectory() throws {
        let shown = try FolderPolicy.inspect(proj)
        try FileManager.default.removeItem(atPath: proj)
        try FileManager.default.createDirectory(atPath: proj, withIntermediateDirectories: false)
        XCTAssertThrowsError(try FolderPolicy.revalidate(shown, home: home)) { XCTAssertEqual($0 as? FolderCheckError, .changed(self.proj)) }
    }

    func testVerifyAtBootRejectsSwapAndMissingIdentity() throws {
        let f = FolderPolicy.makeFolder(try FolderPolicy.inspect(proj), existing: [])
        XCTAssertEqual(f.hostDev.map { _ in true }, true)
        XCTAssertEqual(try FolderPolicy.verify(f, home: home), proj)

        // A folder saved before M1b (no identity) must be re-authorized, never trusted.
        var legacy = f; legacy.hostDev = nil; legacy.hostIno = nil
        XCTAssertThrowsError(try FolderPolicy.verify(legacy, home: home)) { XCTAssertEqual($0 as? FolderCheckError, .needsReauth(self.proj)) }

        try FileManager.default.moveItem(atPath: proj, toPath: base.appendingPathComponent("moved").path)
        try FileManager.default.createSymbolicLink(atPath: proj, withDestinationPath: base.appendingPathComponent("other").path)
        XCTAssertThrowsError(try FolderPolicy.verify(f, home: home)) { XCTAssertEqual($0 as? FolderCheckError, .changed(self.proj)) }

        try FileManager.default.removeItem(atPath: proj)
        XCTAssertThrowsError(try FolderPolicy.verify(f, home: home)) { XCTAssertEqual($0 as? FolderCheckError, .missing(self.proj)) }
    }

    func testIntermediateSymlinkSwapIsCaught() throws {
        // Approve home/proj, then turn `home` into a link to a tree with its own proj.
        let f = FolderPolicy.makeFolder(try FolderPolicy.inspect(proj), existing: [])
        let decoy = base.appendingPathComponent("decoy/proj")
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: home, toPath: base.appendingPathComponent("home-orig").path)
        try FileManager.default.createSymbolicLink(atPath: home, withDestinationPath: base.appendingPathComponent("decoy").path)
        XCTAssertThrowsError(try FolderPolicy.verify(f, home: "/nonexistent-home")) { XCTAssertEqual($0 as? FolderCheckError, .changed(self.proj)) }
    }

    func testSensitiveNeedsAck() throws {
        let ssh = URL(fileURLWithPath: home).appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        let snap = try FolderPolicy.inspect(ssh.path)
        XCTAssertThrowsError(try FolderPolicy.revalidate(snap, home: home)) {
            guard case .sensitive? = $0 as? FolderCheckError else { return XCTFail("\($0)") }
        }
        XCTAssertNoThrow(try FolderPolicy.revalidate(snap, allowWarning: true, home: home))
        let unacked = FolderPolicy.makeFolder(snap, existing: [])
        XCTAssertThrowsError(try FolderPolicy.verify(unacked, home: home))
        let acked = FolderPolicy.makeFolder(snap, existing: [], sensitiveAck: true)
        XCTAssertEqual(try FolderPolicy.verify(acked, home: home), ssh.path)
        // The home directory itself is a warning too.
        XCTAssertThrowsError(try FolderPolicy.revalidate(try FolderPolicy.inspect(home), home: home))
    }

    func testRootIsAlwaysBlocked() throws {
        let root = try FolderPolicy.inspect("/")
        XCTAssertThrowsError(try FolderPolicy.revalidate(root, allowWarning: true, home: home)) {
            guard case .blocked? = $0 as? FolderCheckError else { return XCTFail("\($0)") }
        }
    }

    func testSystemAndDataVolumeRejectEvenAnAcknowledgedPin() throws {
        for path in ["/System", "/System/Volumes", "/System/Volumes/Data"] {
            let snapshot = try FolderPolicy.inspect(path)
            let folder = FolderPolicy.makeFolder(snapshot, existing: [], sensitiveAck: true)
            XCTAssertEqual(FolderPolicy.warning(for: snapshot, home: home, dataRoot: "/nonexistent-data"), .systemRoot)
            XCTAssertThrowsError(try FolderPolicy.revalidate(snapshot, allowWarning: true, home: home, dataRoot: "/nonexistent-data")) {
                XCTAssertEqual($0 as? FolderCheckError, .blocked(.systemRoot))
            }
            XCTAssertThrowsError(try FolderPolicy.pin(folder, home: home, dataRoot: "/nonexistent-data")) {
                XCTAssertEqual($0 as? FolderCheckError, .blocked(.systemRoot))
            }
        }
    }

    func testFirmlinkIdentityDetectsDataRootAndCredentialAncestry() throws {
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        let alias = "/System/Volumes/Data" + home
        guard let physical = try? FolderPolicy.inspect(alias), physical.realPath == alias else {
            throw XCTSkip("The test home has no separate Data volume spelling")
        }
        XCTAssertEqual(physical.identity, try FolderPolicy.inspect(home).identity)
        let data = alias + "/future/cchouse"
        XCTAssertTrue(FolderPolicy.overlapsDataRoot(home, dataRoot: data))
        XCTAssertEqual(FolderPolicy.warning(for: home, home: alias, dataRoot: data), .dataDirectory)
        XCTAssertEqual(FolderPolicy.warning(for: home, home: alias, dataRoot: "/nonexistent-data"), .dataDirectory)
        XCTAssertEqual(FolderPolicy.warning(for: home + "/.ssh", home: alias, dataRoot: "/nonexistent-data"), .sensitive("~/.ssh"))
        XCTAssertNil(FolderPolicy.warning(for: proj, home: alias, dataRoot: data))
    }

    func testIdentityPersistsInConfigJSON() throws {
        let f = FolderPolicy.makeFolder(try FolderPolicy.inspect(proj), existing: [], sensitiveAck: true)
        let data = try JSONEncoder().encode(f)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(obj["host_dev"]); XCTAssertNotNil(obj["host_ino"]); XCTAssertEqual(obj["sensitive_ack"] as? Bool, true)
        let back = try JSONDecoder().decode(AccountConfig.SharedFolder.self, from: data)
        XCTAssertEqual(back.identity, f.identity)
        // Pre-M1b JSON (no identity fields) still decodes, as needing re-authorization.
        let old = #"{"id":"1","host_path":"\#(proj)","guest_mount":"/mnt/share/proj","read_only":false}"#
        let legacy = try JSONDecoder().decode(AccountConfig.SharedFolder.self, from: Data(old.utf8))
        XCTAssertNil(legacy.identity)
        XCTAssertFalse(legacy.sensitiveAck)
    }

    // MARK: CCHOUSE_HOME overlap (always blocked, even with sensitive_ack)

    func assertBlockedDataRoot(_ path: String, dataRoot: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(FolderPolicy.warning(for: path, home: home, dataRoot: dataRoot), .dataDirectory, path, file: file, line: line)
        guard let snap = try? FolderPolicy.inspect(path) else { return XCTFail("inspect \(path)", file: file, line: line) }
        XCTAssertThrowsError(try FolderPolicy.revalidate(snap, allowWarning: true, home: home, dataRoot: dataRoot), file: file, line: line) {
            XCTAssertEqual($0 as? FolderCheckError, .blocked(.dataDirectory), file: file, line: line)
        }
        let acked = FolderPolicy.makeFolder(snap, existing: [], sensitiveAck: true)
        XCTAssertThrowsError(try FolderPolicy.pin(acked, home: home, dataRoot: dataRoot), file: file, line: line) {
            XCTAssertEqual($0 as? FolderCheckError, .blocked(.dataDirectory), file: file, line: line)
        }
    }

    func testDataRootExactChildAncestorAndLinkAreBlocked() throws {
        let data = base.appendingPathComponent("data/cchouse")
        try FileManager.default.createDirectory(at: data.appendingPathComponent("secrets"), withIntermediateDirectories: true)
        assertBlockedDataRoot(data.path, dataRoot: data.path)                                        // exact
        assertBlockedDataRoot(data.appendingPathComponent("secrets").path, dataRoot: data.path)      // inside
        assertBlockedDataRoot(base.appendingPathComponent("data").path, dataRoot: data.path)         // ancestor
        assertBlockedDataRoot(base.path, dataRoot: data.path)                                        // further ancestor
        // A link elsewhere that points into the data root resolves to it.
        let link = base.appendingPathComponent("innocent").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: data.appendingPathComponent("secrets").path)
        assertBlockedDataRoot(link, dataRoot: data.path)
        // CCHOUSE_HOME given through a symlink: the real directory is still recognised.
        let homeLink = base.appendingPathComponent("home-link").path
        try FileManager.default.createSymbolicLink(atPath: homeLink, withDestinationPath: data.path)
        assertBlockedDataRoot(data.appendingPathComponent("secrets").path, dataRoot: homeLink)
        // Siblings and look-alike prefixes are fine.
        let sibling = base.appendingPathComponent("data/cchouse-projects")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        XCTAssertNil(FolderPolicy.warning(for: sibling.path, home: home, dataRoot: data.path))
        XCTAssertNil(FolderPolicy.warning(for: proj, home: home, dataRoot: data.path))
    }

    func testDataRootThatDoesNotExistYetIsStillBlocked() throws {
        let future = base.appendingPathComponent("not-yet/cchouse").path
        XCTAssertEqual(FolderPolicy.warning(for: base.path, home: home, dataRoot: future), .dataDirectory)
    }

    func testBothInstanceRootsBlockSelectionRevalidationAndPinning() throws {
        let defaultRoot = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/cchouse")
        let currentRoot = base.appendingPathComponent("custom-instance")
        for (index, root) in [defaultRoot, currentRoot].enumerated() {
            let child = root.appendingPathComponent("secrets")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            let link = base.appendingPathComponent("root-link-\(index)")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: child)
            let snap = try FolderPolicy.inspect(link.path)
            let folder = FolderPolicy.makeFolder(snap, existing: [], sensitiveAck: true)
            XCTAssertEqual(FolderPolicy.warning(for: link.path, home: home, dataRoot: currentRoot.path), .dataDirectory)
            XCTAssertThrowsError(try FolderPolicy.revalidate(snap, allowWarning: true, home: home, dataRoot: currentRoot.path)) {
                XCTAssertEqual($0 as? FolderCheckError, .blocked(.dataDirectory))
            }
            XCTAssertThrowsError(try FolderPolicy.pin(folder, home: home, dataRoot: currentRoot.path)) {
                XCTAssertEqual($0 as? FolderCheckError, .blocked(.dataDirectory))
            }
        }
    }

    func testDefaultDataRootIsTheResolvedHome() {
        XCTAssertEqual(FolderPolicy.defaultDataRoot, CCHPaths.resolve().root.path)
        let defaultRoot = CCHPaths.defaultRoot(home: URL(fileURLWithPath: home))
        let active = base.appendingPathComponent("custom-instance").path
        XCTAssertEqual(FolderPolicy.warning(for: defaultRoot.path, home: home, dataRoot: active), .dataDirectory)
        XCTAssertEqual(FolderPolicy.warning(for: home, home: home, dataRoot: active), .dataDirectory)
    }

    // MARK: fd pinning

    func testPinOpensVerifiedDirectory() throws {
        let f = FolderPolicy.makeFolder(try FolderPolicy.inspect(proj), existing: [])
        let pin = try FolderPolicy.pin(f, home: home, dataRoot: "/nonexistent-data")
        XCTAssertEqual(pin.path, proj)
        XCTAssertEqual(pin.identity, f.identity)
        XCTAssertGreaterThanOrEqual(pin.fd, 0)
        var st = stat()
        XCTAssertEqual(fstat(pin.fd, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFDIR)
        XCTAssertTrue(pin.isStillInPlace)
        let fd = pin.fd
        _ = consume pin
        XCTAssertEqual(fcntl(fd, F_GETFD), -1) // closed on release
    }

    func testPinRefusesFinalSymlinkEvenToSameDirectory() throws {
        let f = FolderPolicy.makeFolder(try FolderPolicy.inspect(proj), existing: [])
        let real = base.appendingPathComponent("real").path
        try FileManager.default.moveItem(atPath: proj, toPath: real)
        try FileManager.default.createSymbolicLink(atPath: proj, withDestinationPath: real) // same inode behind a link
        XCTAssertThrowsError(try FolderPolicy.pin(f, home: home, dataRoot: "/nonexistent-data")) {
            XCTAssertEqual($0 as? FolderCheckError, .changed(self.proj))
        }
    }

    func testPinRefusesFileInPlaceOfDirectory() throws {
        let f = FolderPolicy.makeFolder(try FolderPolicy.inspect(proj), existing: [])
        try FileManager.default.removeItem(atPath: proj)
        FileManager.default.createFile(atPath: proj, contents: Data())
        XCTAssertThrowsError(try FolderPolicy.pin(f, home: home, dataRoot: "/nonexistent-data")) {
            XCTAssertEqual($0 as? FolderCheckError, .changed(self.proj))
        }
    }

    func testPinnedFolderNoticesReplacementAfterPinning() throws {
        let f = FolderPolicy.makeFolder(try FolderPolicy.inspect(proj), existing: [])
        let pin = try FolderPolicy.pin(f, home: home, dataRoot: "/nonexistent-data")
        // Swap right after verification (the window before VZ opens the path).
        try FileManager.default.moveItem(atPath: proj, toPath: base.appendingPathComponent("approved-moved").path)
        try FileManager.default.createDirectory(atPath: proj, withIntermediateDirectories: false)
        XCTAssertFalse(pin.isStillInPlace)
        // The held fd keeps the approved inode alive: the replacement can never reuse its st_ino.
        XCTAssertNotEqual(try FolderPolicy.inspect(proj).identity, pin.identity)
        XCTAssertThrowsError(try FolderPolicy.pin(f, home: home, dataRoot: "/nonexistent-data"))
    }
}


final class ClipboardBridgeTests: XCTestCase {
    let id = AccountID("cc01")!
    let other = AccountID("cc02")!
    let live = ClipboardPolicy.Context(syncEnabled: true, appActive: true, windowKey: true, isSelectedAccount: true, browserVisible: true)

    func push(_ b: inout ClipboardBridge, _ id: AccountID, change: Int, text: String = "host secret") -> ClipboardBridge.HostPush {
        b.hostPush(for: id, context: live, guestConnected: true, changeCount: change, text: { text })
    }

    func testNormalPushSendsClipboardSetOncePerChange() {
        var b = ClipboardBridge()
        XCTAssertEqual(push(&b, id, change: 1), .send(.clipboardSet("host secret")))
        XCTAssertEqual(push(&b, id, change: 1), .none)
        XCTAssertEqual(push(&b, id, change: 2, text: String(repeating: "x", count: GuestProtocol.clipboardMax + 1)), .tooLarge)
    }

    /// A terminal link switching to the browser must not send the host clipboard —
    /// not from the 0.5 s tick, not from the view becoming first responder — until a user gesture.
    func testProgrammaticFocusNeverSendsClipboardSet() {
        var b = ClipboardBridge()
        b.programmaticFocus(id)
        XCTAssertTrue(b.isSuspended(id))
        for change in [5, 5, 6, 7] { XCTAssertEqual(push(&b, id, change: change), .none) }
        // Other accounts are unaffected.
        XCTAssertEqual(push(&b, other, change: 7), .send(.clipboardSet("host secret")))
        // The user clicks / types in the browser: the current pasteboard may go now (not consumed earlier).
        b.userGesture(id)
        XCTAssertEqual(push(&b, id, change: 7), .send(.clipboardSet("host secret")))
        // A later programmatic focus suspends again.
        b.programmaticFocus(id)
        XCTAssertEqual(push(&b, id, change: 8), .none)
    }

    func testPolicyStillAppliesAfterGesture() {
        var b = ClipboardBridge()
        b.userGesture(id)
        var ctx = live; ctx.browserVisible = false
        XCTAssertEqual(b.hostPush(for: id, context: ctx, guestConnected: true, changeCount: 1, text: { "x" }), .none)
        XCTAssertEqual(b.hostPush(for: id, context: live, guestConnected: false, changeCount: 1, text: { "x" }), .none)
        XCTAssertEqual(b.hostPush(for: id, context: live, guestConnected: true, changeCount: 1, text: { "x" }), .send(.clipboardSet("x")))
    }

    func testGuestWriteIsNotEchoed() {
        var b = ClipboardBridge()
        XCTAssertEqual(push(&b, id, change: 8), .send(.clipboardSet("host secret")))
        b.guestWrote(id, changeCount: 9)
        b.hostPushFailed(for: id, changeCount: 8)
        XCTAssertEqual(push(&b, id, change: 9), .none)
    }

    /// Source lint for AppModel's clipboard wiring (ClipboardOAuthCoordinator): terminal links mark a
    /// programmatic focus and switch tabs with byUser: false; only GuestDisplayView input and user tab choices call userGesture.
    func testSourceLintAppModelClipboardWiring() throws {
        let kit = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/CCHouseKit").standardizedFileURL
        let model = try String(contentsOf: kit.appendingPathComponent("ClipboardOAuthCoordinator.swift"), encoding: .utf8)
        let notice = try XCTUnwrap(model.range(of: "case .browserOpened:"))
        let next = try XCTUnwrap(model.range(of: "case .guiReady", range: notice.upperBound..<model.endIndex))
        let action = model[notice.upperBound..<next.lowerBound]
        XCTAssertFalse(action.contains("setTab"))
        XCTAssertFalse(action.contains("pushHostClipboard"))
        XCTAssertFalse(action.contains("refreshClaudeStatus"))
        let link = try XCTUnwrap(model.range(of: "func showGuestBrowser(for rt: AccountRuntime)"))
        let branch = String(model[link.upperBound...].prefix(600))
        XCTAssertTrue(branch.contains("programmaticFocus(rt)"))
        let wrapper = try XCTUnwrap(model.range(of: "func programmaticFocus(_ rt: AccountRuntime) {"))
        XCTAssertTrue(model[wrapper.upperBound...].prefix(200).contains("clipboard.programmaticFocus(rt.id)"))
        XCTAssertTrue(branch.contains("setTab(.browser, byUser: false)"))
        XCTAssertFalse(branch.contains("pushHostClipboard"))
        XCTAssertFalse(model.contains("lastPushedChange"))
        let facade = try String(contentsOf: kit.appendingPathComponent("AppModel.swift"), encoding: .utf8)
        XCTAssertFalse(facade.contains("lastPushedChange"))
        let view = try String(contentsOf: kit.appendingPathComponent("GuestDisplayView.swift"), encoding: .utf8)
        let mouseDown = try XCTUnwrap(view.range(of: "override func mouseDown(with event: NSEvent)"))
        let nextMethod = try XCTUnwrap(view.range(of: "override func rightMouseDown", range: mouseDown.upperBound..<view.endIndex))
        XCTAssertTrue(view[mouseDown.upperBound..<nextMethod.lowerBound].contains("noteGesture()"))
    }
}
