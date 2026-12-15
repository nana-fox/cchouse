import AppKit
import CCHCore
import Darwin
import Foundation
import libzstd
import Virtualization
import XCTest
@testable import CCHouseKit

final class ArchContractsAndCoverageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-arch-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - M-44: Offline upgrade managed-path contract parity (Swift <-> guest-image/cchbin/cch-upgrade)

    func testOfflineUpgradeManagedPathsMatchGuestCchUpgradeInExactOrder() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../..")
            .standardizedFileURL
        let upgradeScript = repoRoot.appendingPathComponent("guest-image/cchbin/cch-upgrade")
        let filesDir = repoRoot.appendingPathComponent("guest-image/files")
        XCTAssertTrue(FileManager.default.fileExists(atPath: upgradeScript.path))

        let pythonSnippet = """
        import importlib.machinery, importlib.util, json, sys, types
        from pathlib import Path
        script_path = Path(sys.argv[1])
        files_dir = Path(sys.argv[2])
        loader = importlib.machinery.SourceFileLoader("cch_upgrade_mod", str(script_path))
        spec = importlib.util.spec_from_loader("cch_upgrade_mod", loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        mod.ROOT = files_dir.parent
        user = types.SimpleNamespace(pw_uid=1000, pw_gid=1000)
        files = mod.managed_files(user)
        ordered = [str(p) for p in (*files, *mod.DIRECTORIES, *mod.LINKS)]
        print(json.dumps(ordered))
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-I", "-c", pythonSnippet, upgradeScript.path, filesDir.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = try outPipe.fileHandleForReading.readToEnd() ?? Data()
        let errData = try errPipe.fileHandleForReading.readToEnd() ?? Data()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "python3 failed: \(String(decoding: errData, as: UTF8.self))")

        let guestPaths = try JSONDecoder().decode([String].self, from: outData)
        XCTAssertFalse(guestPaths.isEmpty)
        XCTAssertEqual(
            AccountUpgrade.managedUpgradePaths,
            guestPaths,
            "AccountUpgrade.managedUpgradePaths drifted from guest-image/cchbin/cch-upgrade"
        )
        XCTAssertEqual(AccountRuntime.managedUpgradePaths, AccountUpgrade.managedUpgradePaths)

        // Dynamic path index validation matches managedUpgradePaths.count exactly.
        let count = AccountUpgrade.managedUpgradePaths.count
        XCTAssertEqual(AccountUpgrade.Log.parseManagedPathIndex("path-1"), 1)
        XCTAssertEqual(AccountUpgrade.Log.parseManagedPathIndex("path-\(count)"), count)
        XCTAssertNil(AccountUpgrade.Log.parseManagedPathIndex("path-0"))
        XCTAssertNil(AccountUpgrade.Log.parseManagedPathIndex("path-01"))
        XCTAssertNil(AccountUpgrade.Log.parseManagedPathIndex("path-\(count + 1)"))
        XCTAssertNil(AccountUpgrade.Log.parseManagedPathIndex("path-abc"))

        XCTAssertEqual(
            AccountUpgrade.modifiedUpgradePaths(from: ["path-1", "path-1", "path-\(count)"]),
            [guestPaths[0], guestPaths[count - 1]]
        )
        XCTAssertEqual(
            AccountUpgrade.modifiedUpgradePaths(from: ["chromium"]),
            ["系统软件包（chromium）"]
        )
    }

    // MARK: - M-44: Critical try? replacement on VMFactory serial console log

    func testVMFactoryConsoleSerialPortLogsWarningInsteadOfSilentFailure() throws {
        // Unwritable / nonexistent parent directory must log an explicit warning and return nil.
        let missingDirLog = root
            .appendingPathComponent("nonexistent-parent", isDirectory: true)
            .appendingPathComponent("console.log")
        var warnings: [String] = []
        let missingPort = VMFactory.makeConsoleSerialPort(logURL: missingDirLog) { warnings.append($0) }
        XCTAssertNil(missingPort)
        XCTAssertEqual(warnings.count, 1, "serial log failure must emit an explicit warning")
        XCTAssertTrue(warnings[0].contains("console serial log"))

        // Valid path creates 0600 file, truncates stale content, logs 0 warnings, and returns port.
        let validLog = root.appendingPathComponent("console.log")
        try Data("stale-boot-output".utf8).write(to: validLog)
        warnings.removeAll()
        let port = VMFactory.makeConsoleSerialPort(logURL: validLog) { warnings.append($0) }
        XCTAssertNotNil(port)
        XCTAssertTrue(warnings.isEmpty)
        let afterData = try Data(contentsOf: validLog)
        XCTAssertTrue(afterData.isEmpty, "console.log must be truncated to 0 bytes on boot")
        var st = stat()
        XCTAssertEqual(lstat(validLog.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let vmFactorySource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent("../../Sources/CCHouseKit/VMFactory.swift")
                .standardizedFileURL,
            encoding: .utf8
        )
        XCTAssertFalse(vmFactorySource.contains("try? FileHandle(forWritingTo:"),
                       "VMFactory must not silently swallow console.log open failures with try?")
    }

    // MARK: - M-71: ClipboardImageReader isolated pasteboard tests

    @MainActor
    func testClipboardImageReaderHandlesEmptyTextPNGTIFFCorruptAndPriority() throws {
        _ = NSApplication.shared
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // 1. Empty pasteboard
        pb.clearContents()
        XCTAssertFalse(ClipboardImageReader.hasImageOnPasteboard(pb))
        XCTAssertNil(ClipboardImageReader.readPNG(from: pb))

        // 2. Plain text only
        pb.clearContents()
        pb.setString("hello world", forType: .string)
        XCTAssertFalse(ClipboardImageReader.hasImageOnPasteboard(pb))
        XCTAssertNil(ClipboardImageReader.readPNG(from: pb))

        // Build real 1x1 PNG & TIFF representations via NSBitmapImageRep.
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.setColor(.red, atX: 0, y: 0)
        let validPNG = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let validTIFF = try XCTUnwrap(rep.tiffRepresentation)

        // 3. Valid PNG passthrough
        pb.clearContents()
        pb.setData(validPNG, forType: .png)
        XCTAssertTrue(ClipboardImageReader.hasImageOnPasteboard(pb))
        XCTAssertEqual(ClipboardImageReader.readPNG(from: pb), validPNG)

        // 4. TIFF transcoding to PNG
        pb.clearContents()
        pb.setData(validTIFF, forType: .tiff)
        XCTAssertTrue(ClipboardImageReader.hasImageOnPasteboard(pb))
        let transcoded = try XCTUnwrap(ClipboardImageReader.readPNG(from: pb))
        XCTAssertTrue(transcoded.starts(with: GuestProtocol.pngSignature))

        // 5. Corrupt image data signals unreadable image with empty Data()
        pb.clearContents()
        pb.setData(Data("not-a-valid-png".utf8), forType: .png)
        XCTAssertTrue(ClipboardImageReader.hasImageOnPasteboard(pb))
        XCTAssertEqual(ClipboardImageReader.readPNG(from: pb), Data())

        // 6. Priority: PNG preferred over TIFF when both are present
        pb.clearContents()
        pb.declareTypes([.tiff, .png], owner: nil)
        pb.setData(validTIFF, forType: .tiff)
        pb.setData(validPNG, forType: .png)
        XCTAssertEqual(ClipboardImageReader.readPNG(from: pb), validPNG)
    }

    // MARK: - M-71: ZstdStream single-frame, multi-frame, truncated, corrupt, and early-stop tests

    private func zstdCompress(_ data: Data) throws -> Data {
        let bound = ZSTD_compressBound(data.count)
        var out = Data(count: bound)
        let written = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                ZSTD_compress(dst.baseAddress, bound, src.baseAddress, data.count, 3)
            }
        }
        XCTAssertEqual(ZSTD_isError(written), 0, "ZSTD_compress failed")
        out.count = written
        return out
    }

    func testZstdStreamDecodesSingleAndMultiFrameChunkedAndDetectsTruncatedCorruptAndEarlyStop() throws {
        let partA = Data((0..<4096).map { UInt8($0 & 0xFF) })
        let partB = Data("second-zstd-frame-payload-1234567890".utf8)
        let frameA = try zstdCompress(partA)
        let frameB = try zstdCompress(partB)

        // 1. Multi-frame streaming in tiny 7-byte chunks -> exact round-trip & atFrameEnd == true
        let multi = frameA + frameB
        let stream = try ZstdStream()
        var decoded = Data()
        var offset = 0
        while offset < multi.count {
            let end = min(offset + 7, multi.count)
            let cont = try stream.feed(multi.subdata(in: offset..<end)) { chunk in
                decoded.append(chunk)
                return true
            }
            XCTAssertTrue(cont)
            offset = end
        }
        XCTAssertTrue(stream.atFrameEnd)
        XCTAssertEqual(decoded, partA + partB)

        // 2. Truncated frame leaves atFrameEnd == false
        let truncatedStream = try ZstdStream()
        let truncated = frameA.prefix(max(1, frameA.count - 5))
        _ = try truncatedStream.feed(Data(truncated)) { _ in true }
        XCTAssertFalse(truncatedStream.atFrameEnd, "truncated zstd frame must not report atFrameEnd == true")

        // 3. Corrupt / non-zstd bytes throw ZstdStream.Failure
        let corruptStream = try ZstdStream()
        XCTAssertThrowsError(try corruptStream.feed(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x11, 0x22, 0x33])) { _ in true }) { error in
            XCTAssertTrue(error is ZstdStream.Failure, "expected ZstdStream.Failure, got \(error)")
        }

        // 4. Early stop when sink returns false
        let stopStream = try ZstdStream()
        var sinkCalls = 0
        let keepGoing = try stopStream.feed(frameA) { _ in
            sinkCalls += 1
            return false
        }
        XCTAssertFalse(keepGoing)
        XCTAssertEqual(sinkCalls, 1)
    }
}
