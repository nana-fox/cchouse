import CCHCore
import Darwin
import Foundation
import XCTest
@testable import CCHouseKit

/// #407: legacy ObjC FileHandle methods turn POSIX errors (notably EPIPE when a child exits
/// before reading stdin) into uncatchable `NSFileHandleOperationException`, crashing the host app.
final class FileHandleCrashSafetyTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-fh-safety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var logURL: URL { dir.appendingPathComponent("xray.log") }

    private func makeScript(_ name: String, body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try body.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(url.path, 0o755), 0)
        return url
    }

    private func waitForLog(_ needle: String, timeout: TimeInterval = 4) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: logURL, encoding: .utf8), text.contains(needle) {
                return true
            }
            usleep(10_000)
        }
        return false
    }

    /// Mirrors `AppDelegate.swift` (`signal(SIGPIPE, SIG_IGN)`): writing a >64 KiB config to a
    /// stand-in xray child that exits immediately without reading stdin deterministically hits
    /// `EPIPE`. `XraySupervisor.start` must return `Failure.exited(42)` cleanly instead of raising
    /// an uncatchable `NSFileHandleOperationException`.
    func testXraySupervisorStartReturnsExitedOnEPIPE() throws {
        let previousSigPipe = signal(SIGPIPE, SIG_IGN)
        defer { _ = signal(SIGPIPE, previousSigPipe) }

        let fakeXray = try makeScript("xray", body: """
        #!/bin/sh
        exit 42
        """)
        let fakeNethelper = try makeScript("cch-nethelper", body: """
        #!/bin/sh
        cat >/dev/null
        printf '{"inbounds":[{"listen":"127.0.0.1","port":1080,"protocol":"socks"}],"outbounds":[{"protocol":"blackhole"}],"padding":"'
        head -c 262144 /dev/zero | tr '\\0' 'A'
        printf '"}\\n'
        """)

        let environment = ProcessInfo.processInfo.environment
        defer {
            for key in ["CCH_XRAY", "CCH_NETHELPER"] {
                if let original = environment[key] { setenv(key, original, 1) } else { unsetenv(key) }
            }
        }
        setenv("CCH_XRAY", fakeXray.path, 1)
        setenv("CCH_NETHELPER", fakeNethelper.path, 1)

        let pidfile = dir.appendingPathComponent("xray-epipe.pid")
        let sup = XraySupervisor(logURL: logURL, pidfile: pidfile)
        defer { sup.stop() }
        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080")

        do {
            _ = try sup.start(secret: secret)
            XCTFail("expected XraySupervisor.start to throw Failure.exited(42)")
        } catch let failure as XraySupervisor.Failure {
            guard case .exited(42) = failure else {
                return XCTFail("expected Failure.exited(42), got \(failure)")
            }
        } catch {
            XCTFail("expected XraySupervisor.Failure.exited(42), got \(error)")
        }

        XCTAssertFalse(sup.isRunning)
        XCTAssertTrue(waitForLog("xray: 已退出 (status 42)"))
    }

    /// Even without process-wide `SIGPIPE` ignore, `XraySupervisor.launch` must protect its stdin
    /// pipe with `F_SETNOSIGPIPE` and map an immediate-exit `EPIPE` to `Failure.exited`.
    func testXraySupervisorLaunchReturnsExitedOnEPIPE() throws {
        let sup = XraySupervisor(logURL: logURL)
        defer { sup.stop() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "exit 17"]
        let oversizedConfig = Data(repeating: 0x41, count: 256 * 1024)

        do {
            try sup.launch(p, config: oversizedConfig)
            XCTFail("expected XraySupervisor.launch to throw Failure.exited(17)")
        } catch let failure as XraySupervisor.Failure {
            guard case .exited(17) = failure else {
                return XCTFail("expected Failure.exited(17), got \(failure)")
            }
        } catch {
            XCTFail("expected XraySupervisor.Failure.exited(17), got \(error)")
        }

        XCTAssertFalse(sup.isRunning)
        XCTAssertFalse(XraySupervisor.liveChildren.contains(p.processIdentifier))
        XCTAssertTrue(waitForLog("xray: 已退出 (status 17)"))
    }

    /// If a child closes stdin without exiting, `launch` must fail cleanly and halt the unconfigured
    /// child rather than leaving an orphan running.
    func testXraySupervisorLaunchHaltsChildThatClosesStdinWithoutExiting() throws {
        let sup = XraySupervisor(logURL: logURL)
        defer { sup.stop() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "exec <&-; exec sleep 30"]
        let oversizedConfig = Data(repeating: 0x42, count: 256 * 1024)

        XCTAssertThrowsError(try sup.launch(p, config: oversizedConfig))
        XCTAssertFalse(sup.isRunning)
        let pid = p.processIdentifier
        XCTAssertGreaterThan(pid, 0)
        let deadline = Date().addingTimeInterval(2)
        while kill(pid, 0) == 0 && Date() < deadline { usleep(10_000) }
        XCTAssertNotEqual(kill(pid, 0), 0, "unconfigured child stayed alive after stdin EPIPE")
        XCTAssertFalse(XraySupervisor.liveChildren.contains(pid))
    }

    func testProxyProbeRunHelperHandlesEarlyExitAndPipes() throws {
        let earlyExit = try makeScript("helper-early-exit", body: """
        #!/bin/sh
        exit 9
        """)
        let oversizedStdin = Data(repeating: 0x43, count: 256 * 1024)
        let (status, out, err) = try ProxyProbe.runHelper(earlyExit, args: [], stdin: oversizedStdin, timeout: 5)
        XCTAssertEqual(status, 9)
        XCTAssertEqual(out, Data())
        XCTAssertEqual(err, Data())

        let echoBoth = try makeScript("helper-echo", body: """
        #!/bin/sh
        printf 'stdout-ok'
        printf 'stderr-ok' >&2
        """)
        let (okStatus, okOut, okErr) = try ProxyProbe.runHelper(echoBoth, args: [], stdin: Data(), timeout: 5)
        XCTAssertEqual(okStatus, 0)
        XCTAssertEqual(String(decoding: okOut, as: UTF8.self), "stdout-ok")
        XCTAssertEqual(String(decoding: okErr, as: UTF8.self), "stderr-ok")
    }

    func testDiagnosticsExporterRunHandlesEmptyAndNonEmptyOutput() {
        XCTAssertEqual(DiagnosticsExporter.run("/usr/bin/true", []), "")
        XCTAssertEqual(DiagnosticsExporter.run("/bin/echo", ["diag-ok"]), "diag-ok\n")
    }

    func testSourceLintDetectorCatchesSyntheticViolations() {
        let bad = """
        let out = try FileHandle(forWritingTo: url)
        out.truncateFile(atOffset: 0)
        out.write(data)
        pipe.fileHandleForWriting.write(config)
        let a = pipe.fileHandleForReading.readDataToEndOfFile()
        let b = out.readData(ofLength: 16)
        let c = out.availableData
        """
        let hits = Self.legacyFileHandleViolations(in: bad, path: "Synthetic.swift")
        XCTAssertTrue(hits.contains { $0.contains("truncateFile") }, "\(hits)")
        XCTAssertTrue(hits.contains { $0.contains("out.write(") }, "\(hits)")
        XCTAssertTrue(hits.contains { $0.contains("fileHandleForWriting.write(") }, "\(hits)")
        XCTAssertTrue(hits.contains { $0.contains("readDataToEndOfFile") }, "\(hits)")
        XCTAssertTrue(hits.contains { $0.contains("readData(ofLength:") }, "\(hits)")
        XCTAssertTrue(hits.contains { $0.contains("availableData") }, "\(hits)")

        let good = """
        // Comment mentioning readDataToEndOfFile() and availableData is ignored.
        let out = try FileHandle(forWritingTo: url)
        try out.truncate(atOffset: 0)
        try out.write(contentsOf: data)
        try pipe.fileHandleForWriting.write(contentsOf: config)
        let a = try pipe.fileHandleForReading.readToEnd() ?? Data()
        let b = try out.read(upToCount: 16) ?? Data()
        try Data().write(to: url)
        """
        XCTAssertEqual(Self.legacyFileHandleViolations(in: good, path: "Good.swift"), [])
    }

    /// Source-lint guard: `app/Sources/` and `cli/Sources/` must not call deprecated ObjC
    /// `FileHandle` APIs that raise uncatchable `NSFileHandleOperationException`.
    func testSourceLintForbidsLegacyObjCFileHandleCalls() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // CCHouseKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // repo root
            .standardizedFileURL

        let scanRoots = [
            repoRoot.appendingPathComponent("app/Sources", isDirectory: true),
            repoRoot.appendingPathComponent("cli/Sources", isDirectory: true),
        ]

        let fm = FileManager.default
        var scannedCount = 0
        var violations: [String] = []

        for root in scanRoots {
            XCTAssertTrue(fm.fileExists(atPath: root.path), "missing source root: \(root.path)")
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else {
                XCTFail("failed to enumerate \(root.path)")
                continue
            }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                scannedCount += 1
                let relPath = fileURL.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                violations.append(contentsOf: Self.legacyFileHandleViolations(in: text, path: relPath))
            }
        }

        XCTAssertGreaterThan(scannedCount, 20, "expected to scan app/Sources and cli/Sources Swift files")
        XCTAssertTrue(violations.isEmpty, "Legacy ObjC FileHandle calls found:\n" + violations.joined(separator: "\n"))
    }

    private static let forbiddenMethodPatterns: [(label: String, pattern: String)] = [
        ("truncateFile(", #"\.\s*truncateFile\s*\("#),
        ("readDataToEndOfFile()", #"\.\s*readDataToEndOfFile\s*\("#),
        ("readData(ofLength:", #"\.\s*readData\s*\(\s*ofLength\s*:"#),
        ("seekToEndOfFile()", #"\.\s*seekToEndOfFile\s*\("#),
        ("seek(toFileOffset:", #"\.\s*seek\s*\(\s*toFileOffset\s*:"#),
        ("synchronizeFile()", #"\.\s*synchronizeFile\s*\("#),
        ("closeFile()", #"\.\s*closeFile\s*\("#),
        ("availableData", #"\.\s*availableData\b"#),
        ("fileHandleForWriting.write(", #"fileHandleForWriting\s*\??\.\s*write\s*\((?!\s*contentsOf\s*:)"#),
        ("FileHandle(...).write(", #"FileHandle\s*\([^)]*\)\s*\??\.\s*write\s*\((?!\s*contentsOf\s*:)"#),
    ]

    static func legacyFileHandleViolations(in source: String, path: String) -> [String] {
        let stripped = stripSwiftComments(source)
        let lines = stripped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var findings: [String] = []

        // Collect identifiers declared or initialized as `FileHandle` in this file so legacy
        // `fh.write(data)` (missing `contentsOf:`) is also caught without false positives on
        // `Data.write(to:)` or custom writers.
        let handleIdents = collectFileHandleIdentifiers(in: stripped)
        let identWriteRegexes: [(String, NSRegularExpression)] = handleIdents.compactMap { ident in
            let pattern = #"\b\#(NSRegularExpression.escapedPattern(for: ident))\s*\??\.\s*write\s*\((?!\s*contentsOf\s*:)"#
            guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (ident, rx)
        }
        let methodRegexes: [(String, NSRegularExpression)] = forbiddenMethodPatterns.compactMap { item in
            guard let rx = try? NSRegularExpression(pattern: item.pattern) else { return nil }
            return (item.label, rx)
        }

        for (index, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            for (label, rx) in methodRegexes {
                if rx.firstMatch(in: line, range: range) != nil {
                    findings.append("\(path):\(index + 1): forbidden legacy FileHandle API `\(label)` — \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
            for (ident, rx) in identWriteRegexes {
                if rx.firstMatch(in: line, range: range) != nil {
                    findings.append("\(path):\(index + 1): forbidden legacy `\(ident).write(` without `contentsOf:` — \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        return findings
    }

    private static func collectFileHandleIdentifiers(in source: String) -> [String] {
        let patterns = [
            #"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*FileHandle\b"#,
            #"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?:try[?!]?\s+)?FileHandle\s*\("#,
            #"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*[^\n;]*\.fileHandleForWriting\b"#,
            #"\b([A-Za-z_][A-Za-z0-9_]*)\s*:\s*FileHandle\b"#,
        ]
        var names = Set<String>()
        let fullRange = NSRange(source.startIndex..., in: source)
        for pattern in patterns {
            guard let rx = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in rx.matches(in: source, range: fullRange) {
                guard match.numberOfRanges > 1,
                      let r = Range(match.range(at: 1), in: source) else { continue }
                let name = String(source[r])
                if name != "_" { names.insert(name) }
            }
        }
        return names.sorted()
    }

    /// Removes `//` and nested `/* ... */` comments while preserving line numbers.
    private static func stripSwiftComments(_ source: String) -> String {
        var out = ""
        out.reserveCapacity(source.count)
        let chars = Array(source)
        var i = 0
        var blockDepth = 0
        var inLineComment = false
        var inString = false
        while i < chars.count {
            let c = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            if inLineComment {
                if c == "\n" {
                    inLineComment = false
                    out.append(c)
                }
                i += 1
                continue
            }
            if blockDepth > 0 {
                if c == "/" && next == "*" {
                    blockDepth += 1
                    i += 2
                } else if c == "*" && next == "/" {
                    blockDepth -= 1
                    i += 2
                } else {
                    if c == "\n" { out.append(c) }
                    i += 1
                }
                continue
            }
            if inString {
                out.append(c)
                if c == "\\" && next != nil {
                    out.append(next!)
                    i += 2
                    continue
                }
                if c == "\"" { inString = false }
                i += 1
                continue
            }
            if c == "\"" {
                inString = true
                out.append(c)
                i += 1
            } else if c == "/" && next == "/" {
                inLineComment = true
                i += 2
            } else if c == "/" && next == "*" {
                blockDepth = 1
                i += 2
            } else {
                out.append(c)
                i += 1
            }
        }
        return out
    }
}
