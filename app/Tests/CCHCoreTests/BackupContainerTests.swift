import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import CCHCore

final class BackupContainerTests: XCTestCase {
    private var tmpRoot: URL!

    override func setUpWithError() throws {
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cch-backup-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tmpRoot {
            try? FileManager.default.removeItem(at: tmpRoot)
        }
    }

    private func sampleManifest(
        network: NetworkMode = .fixedNode,
        fixedLocked: Bool = true
    ) -> BackupManifest {
        BackupManifest(
            source: .init(appVersion: "0.1.9", chromiumVersion: "131.0.6778.204", chromiumMajor: 131),
            account: .init(
                suggestedID: AccountID("work-01")!,
                displayName: "Work Account",
                cpus: 4,
                memoryMiB: 4096,
                network: network,
                fixedNodeLocked: fixedLocked,
                clipboardSync: true,
                sharedFolderNames: ["demo-repo"]
            ),
            contents: .init(hasProxySecret: false, hasClaudeState: false, hasBrowserState: false)
        )
    }

    private func makeFile(_ name: String, data: Data) throws -> URL {
        let url = tmpRoot.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func posixMode(_ url: URL) throws -> mode_t {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st.st_mode & 0o7777
    }

    func testRoundTripWithSecretAndArchives() throws {
        let claudeBytes = Data((0..<90_000).map { UInt8($0 & 0xFF) })
        let browserBytes = Data((0..<110_000).map { UInt8(($0 * 7) & 0xFF) })
        let claudeURL = try makeFile("claude-in.tgz", data: claudeBytes)
        let browserURL = try makeFile("browser-in.tgz", data: browserBytes)
        // Use RFC 5737 documentation IP and placeholder label so privacy-audit passes cleanly.
        let secret = ProxySecret(exit: "socks5://192.0.2.10:1080#placeholder-exit")
        let backupURL = tmpRoot.appendingPathComponent("account.cchbackup")
        let stagingDir = tmpRoot.appendingPathComponent("staging", isDirectory: true)

        var sealUpdates: [(UInt64, UInt64)] = []
        try BackupContainer.seal(
            manifest: sampleManifest(),
            secret: secret,
            claudeArchiveURL: claudeURL,
            browserArchiveURL: browserURL,
            passphrase: "correct-horse-battery",
            to: backupURL,
            chunkSize: BackupContainer.minChunkSize,
            onProgress: { done, total in sealUpdates.append((done, total)) }
        )

        XCTAssertEqual(try posixMode(backupURL), 0o600)
        XCTAssertFalse(sealUpdates.isEmpty)
        XCTAssertEqual(sealUpdates.last?.0, sealUpdates.last?.1)

        var openUpdates: [(UInt64, UInt64)] = []
        let opened = try BackupContainer.open(
            at: backupURL,
            passphrase: "correct-horse-battery",
            stagingDirectory: stagingDir,
            onProgress: { done, total in openUpdates.append((done, total)) }
        )

        XCTAssertEqual(try posixMode(stagingDir), 0o700)
        let resourceValues = try stagingDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(resourceValues.isExcludedFromBackup, true)

        let file = try Data(contentsOf: backupURL)
        let headerSize = file[8..<12].reduce(0) { ($0 << 8) | Int($1) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let header = try decoder.decode(BackupContainer.Header.self, from: file[12..<(12 + headerSize)])
        XCTAssertEqual(opened.createdAt, header.createdAt)
        XCTAssertEqual(opened.secret, secret)
        XCTAssertEqual(opened.manifest.account.suggestedID, AccountID("work-01")!)
        XCTAssertEqual(opened.manifest.account.sharedFolderNames, ["demo-repo"])
        XCTAssertTrue(opened.manifest.contents.hasProxySecret)
        XCTAssertTrue(opened.manifest.contents.hasClaudeState)
        XCTAssertTrue(opened.manifest.contents.hasBrowserState)

        let outClaude = try XCTUnwrap(opened.claudeArchiveURL)
        let outBrowser = try XCTUnwrap(opened.browserArchiveURL)
        XCTAssertEqual(try posixMode(outClaude), 0o600)
        XCTAssertEqual(try posixMode(outBrowser), 0o600)
        XCTAssertEqual(try Data(contentsOf: outClaude), claudeBytes)
        XCTAssertEqual(try Data(contentsOf: outBrowser), browserBytes)

        // Ensure manifest.json and secret.json are never materialized in stagingDir.
        let stagingFiles = try FileManager.default.contentsOfDirectory(atPath: stagingDir.path)
        XCTAssertEqual(Set(stagingFiles), ["claude-home.tgz", "chromium-profile.tgz"])
        XCTAssertFalse(openUpdates.isEmpty)
        XCTAssertEqual(openUpdates.last?.0, openUpdates.last?.1)
    }

    func testPassphraseNormalizationAndValidation() throws {
        let backupURL = tmpRoot.appendingPathComponent("nfc.cchbackup")
        let stagingDir = tmpRoot.appendingPathComponent("staging-nfc", isDirectory: true)
        let nfdPass = "cafe\u{0301}-pass-123"
        let nfcPass = "caf\u{00E9}-pass-123"

        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: nil,
            browserArchiveURL: nil,
            passphrase: nfdPass,
            to: backupURL,
            chunkSize: BackupContainer.minChunkSize
        )

        let opened = try BackupContainer.open(
            at: backupURL,
            passphrase: nfcPass,
            stagingDirectory: stagingDir
        )
        XCTAssertNil(opened.secret)
        XCTAssertEqual(opened.manifest.account.network, .offline)

        XCTAssertThrowsError(try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: nil,
            browserArchiveURL: nil,
            passphrase: "short",
            to: tmpRoot.appendingPathComponent("short.cchbackup")
        )) { err in
            XCTAssertEqual(err as? BackupContainer.Error, .passphraseTooShort(minimum: 8))
        }

        let g1 = try BackupContainer.generateRecoveryPassphrase()
        let g2 = try BackupContainer.generateRecoveryPassphrase()
        XCTAssertNotEqual(g1, g2)
        XCTAssertEqual(g1.split(separator: "-").count, 6)
        XCTAssertEqual(g1.count, 29)
    }

    func testExactChunkMultipleUsesEmptyFinalChunkAndRoundTrips() throws {
        // Construct an archive whose TLV payload ends on an exact chunkSize boundary.
        let chunkSize = BackupContainer.minChunkSize // 65536
        let claudeProbeURL = try makeFile("probe.tgz", data: Data(repeating: 0xAA, count: 1))
        let probeBackup = tmpRoot.appendingPathComponent("probe.cchbackup")
        let probeStage = tmpRoot.appendingPathComponent("probe-stage", isDirectory: true)

        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: claudeProbeURL,
            browserArchiveURL: nil,
            passphrase: "exact-boundary-pass",
            to: probeBackup,
            chunkSize: chunkSize
        )
        let probeOpen = try BackupContainer.open(at: probeBackup, passphrase: "exact-boundary-pass", stagingDirectory: probeStage)
        let manifestBytes = try JSONEncoder().encode(probeOpen.manifest)
        // TLV overhead = (5 + manifestBytes.count) + (5 + archiveLen) -> pick archiveLen so sum == 2 * chunkSize
        // Wait: encoded manifest has fixed sha256 string length (64 hex chars), so length is identical for any data!
        let overhead = 5 + manifestBytes.count + 5
        let exactArchiveLen = (2 * chunkSize) - overhead
        XCTAssertGreaterThan(exactArchiveLen, 0)

        let exactPayload = Data((0..<exactArchiveLen).map { UInt8($0 & 0xFF) })
        let exactURL = try makeFile("exact.tgz", data: exactPayload)
        let exactBackup = tmpRoot.appendingPathComponent("exact.cchbackup")
        let exactStage = tmpRoot.appendingPathComponent("exact-stage", isDirectory: true)

        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: exactURL,
            browserArchiveURL: nil,
            passphrase: "exact-boundary-pass",
            to: exactBackup,
            chunkSize: chunkSize
        )
        let exactOpened = try BackupContainer.open(
            at: exactBackup,
            passphrase: "exact-boundary-pass",
            stagingDirectory: exactStage
        )
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(exactOpened.claudeArchiveURL)), exactPayload)
    }

    func testAdversarialTamperingTruncationReorderingAndLimits() throws {
        let claudeBytes = Data((0..<150_000).map { UInt8($0 & 0xFF) }) // spans >= 3 chunks at 65536
        let claudeURL = try makeFile("multi.tgz", data: claudeBytes)
        let backupURL = tmpRoot.appendingPathComponent("valid.cchbackup")
        let pass = "adversarial-pass-99"

        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: claudeURL,
            browserArchiveURL: nil,
            passphrase: pass,
            to: backupURL,
            chunkSize: BackupContainer.minChunkSize
        )
        let validData = try Data(contentsOf: backupURL)

        // Parse header length to locate chunks cleanly.
        let headerLen = validData.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        let streamStart = 12 + Int(headerLen)

        // 1. Wrong passphrase
        let s1 = tmpRoot.appendingPathComponent("s1", isDirectory: true)
        XCTAssertThrowsError(try BackupContainer.open(at: backupURL, passphrase: "wrong-passphrase", stagingDirectory: s1)) {
            XCTAssertEqual($0 as? BackupContainer.Error, .corruptOrWrongPassphrase)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: s1.path), [])

        // 2. Tampered header byte (inside JSON) -> AAD mismatch
        var tamperedHeader = validData
        tamperedHeader[14] ^= 0x01
        let badHeaderURL = try makeFile("bad-header.cchbackup", data: tamperedHeader)
        XCTAssertThrowsError(try BackupContainer.open(at: badHeaderURL, passphrase: pass, stagingDirectory: tmpRoot.appendingPathComponent("s2")))

        // 3. Tampered ciphertext byte
        var tamperedCipher = validData
        tamperedCipher[streamStart + 10] ^= 0xFF
        let badCipherURL = try makeFile("bad-cipher.cchbackup", data: tamperedCipher)
        XCTAssertThrowsError(try BackupContainer.open(at: badCipherURL, passphrase: pass, stagingDirectory: tmpRoot.appendingPathComponent("s3"))) {
            XCTAssertEqual($0 as? BackupContainer.Error, .corruptOrWrongPassphrase)
        }

        // 4. Swapped chunk 0 and chunk 1
        let chunkFrameSize = 4 + BackupContainer.minChunkSize + 16
        XCTAssertGreaterThan(validData.count, streamStart + 2 * chunkFrameSize)
        var swapped = validData
        let c0 = validData.subdata(in: streamStart..<(streamStart + chunkFrameSize))
        let c1 = validData.subdata(in: (streamStart + chunkFrameSize)..<(streamStart + 2 * chunkFrameSize))
        swapped.replaceSubrange(streamStart..<(streamStart + chunkFrameSize), with: c1)
        swapped.replaceSubrange((streamStart + chunkFrameSize)..<(streamStart + 2 * chunkFrameSize), with: c0)
        let swappedURL = try makeFile("swapped.cchbackup", data: swapped)
        XCTAssertThrowsError(try BackupContainer.open(at: swappedURL, passphrase: pass, stagingDirectory: tmpRoot.appendingPathComponent("s4"))) {
            XCTAssertEqual($0 as? BackupContainer.Error, .corruptOrWrongPassphrase)
        }

        // 5. Truncated before final chunk (missing isFinal=1)
        let truncated = validData.prefix(streamStart + chunkFrameSize)
        let truncatedURL = try makeFile("truncated.cchbackup", data: truncated)
        XCTAssertThrowsError(try BackupContainer.open(at: truncatedURL, passphrase: pass, stagingDirectory: tmpRoot.appendingPathComponent("s5"))) {
            XCTAssertEqual($0 as? BackupContainer.Error, .truncated)
        }

        // 5b. Cut anywhere, the message says what to do next.
        for (index, length) in [0, 6, 20, streamStart, streamStart + 2, validData.count / 2, validData.count - 1].enumerated() {
            let cutURL = try makeFile("cut-\(index).cchbackup", data: validData.prefix(length))
            XCTAssertThrowsError(try BackupContainer.open(at: cutURL, passphrase: pass,
                                                          stagingDirectory: tmpRoot.appendingPathComponent("cut-\(index)"))) {
                XCTAssertEqual($0 as? BackupContainer.Error, .truncated, "\(length)")
                let message = UserErrorFormatter.message($0)
                XCTAssertTrue(message.contains("不完整") && message.contains("重新导出"), message)
            }
        }
        XCTAssertThrowsError(try BackupContainer.open(at: tmpRoot.appendingPathComponent("moved-away.cchbackup"), passphrase: pass,
                                                      stagingDirectory: tmpRoot.appendingPathComponent("moved"))) {
            XCTAssertEqual($0 as? BackupContainer.Error, .unreadable)
        }

        // 5c. Unpacking on this Mac fails: the message must not blame the backup file.
        let blocked = tmpRoot.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("claude-home.tgz"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try BackupContainer.open(at: backupURL, passphrase: pass, stagingDirectory: blocked)) {
            XCTAssertEqual($0 as? BackupContainer.Error, .stagingFailed)
            let message = UserErrorFormatter.message($0)
            XCTAssertTrue(message.contains("存放环境的磁盘") && !message.contains("备份文件") && !message.contains("exists"), message)
        }

        // 6. Trailing garbage byte after final chunk
        var trailing = validData
        trailing.append(0x00)
        let trailingURL = try makeFile("trailing.cchbackup", data: trailing)
        XCTAssertThrowsError(try BackupContainer.open(at: trailingURL, passphrase: pass, stagingDirectory: tmpRoot.appendingPathComponent("s6")))

        // 7. Plaintext size limit exceeded (anti-bomb check)
        let s7 = tmpRoot.appendingPathComponent("s7", isDirectory: true)
        XCTAssertThrowsError(try BackupContainer.open(
            at: backupURL,
            passphrase: pass,
            stagingDirectory: s7,
            limits: .init(maxPlaintextBytes: 100_000, maxEntryBytes: 100_000)
        )) {
            XCTAssertEqual($0 as? BackupContainer.Error, .sizeLimitExceeded)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: s7.path), [])

        // 8. Forged weak KDF iterations (< 600,000)
        var forgedHeaderObj = try JSONSerialization.jsonObject(with: validData.subdata(in: 12..<streamStart)) as! [String: Any]
        var kdfObj = forgedHeaderObj["kdf"] as! [String: Any]
        kdfObj["iterations"] = 100_000
        forgedHeaderObj["kdf"] = kdfObj
        let forgedHeaderData = try JSONSerialization.data(withJSONObject: forgedHeaderObj, options: [.sortedKeys])
        var forged = Data(BackupContainer.magic)
        var lenBE = UInt32(forgedHeaderData.count).bigEndian
        withUnsafeBytes(of: &lenBE) { forged.append(contentsOf: $0) }
        forged.append(forgedHeaderData)
        forged.append(validData.suffix(from: streamStart))
        let forgedURL = try makeFile("weak-kdf.cchbackup", data: forged)
        XCTAssertThrowsError(try BackupContainer.open(at: forgedURL, passphrase: pass, stagingDirectory: tmpRoot.appendingPathComponent("s8")))
    }

    /// A later chunk only opens after the first one did, so the password cannot be the reason.
    func testDamageAfterTheFirstChunkIsNotBlamedOnThePassword() throws {
        let url = tmpRoot.appendingPathComponent("later.cchbackup")
        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false), secret: nil,
            claudeArchiveURL: makeFile("later.tgz", data: Data(count: 150_000)), browserArchiveURL: nil,
            passphrase: "later-passphrase-1", to: url, chunkSize: BackupContainer.minChunkSize)
        var data = try Data(contentsOf: url)
        data[data.count - 1] ^= 1
        try data.write(to: url)
        let stage = tmpRoot.appendingPathComponent("later-stage", isDirectory: true)
        XCTAssertThrowsError(try BackupContainer.open(at: url, passphrase: "later-passphrase-1", stagingDirectory: stage)) {
            XCTAssertEqual($0 as? BackupContainer.Error, .damaged)
        }
        XCTAssertThrowsError(try BackupContainer.open(at: url, passphrase: "other-passphrase-1", stagingDirectory: stage)) {
            XCTAssertEqual($0 as? BackupContainer.Error, .corruptOrWrongPassphrase)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stage.path), [])
    }

    func testSizeLimitsAcceptTheExactByteAndRejectOneMore() throws {
        let limit = 100_000
        let plenty = BackupContainer.Limits()
        for extra in [0, 1] {
            let archive = try makeFile("limit-\(extra).tgz", data: Data(count: limit + extra))
            let whole = tmpRoot.appendingPathComponent("limit-\(extra).cchbackup")
            var total: UInt64 = 0
            func seal(_ limits: BackupContainer.Limits, to url: URL) throws {
                try BackupContainer.seal(
                    manifest: sampleManifest(network: .offline, fixedLocked: false), secret: nil,
                    claudeArchiveURL: archive, browserArchiveURL: nil, passphrase: "limit-passphrase-1",
                    to: url, chunkSize: BackupContainer.minChunkSize, limits: limits, onProgress: { total = $1 })
            }
            try seal(plenty, to: whole)
            XCTAssertGreaterThan(total, UInt64(limit + extra))
            for (index, limits) in [BackupContainer.Limits(maxEntryBytes: UInt64(limit)),
                                    BackupContainer.Limits(maxPlaintextBytes: total - UInt64(extra))].enumerated() {
                let copy = tmpRoot.appendingPathComponent("limited-\(extra)-\(index).cchbackup")
                let stage = tmpRoot.appendingPathComponent("limit-stage-\(extra)-\(index)", isDirectory: true)
                if extra == 0 {
                    try seal(limits, to: copy)
                    let opened = try BackupContainer.open(at: copy, passphrase: "limit-passphrase-1",
                                                          stagingDirectory: stage, limits: limits)
                    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(opened.claudeArchiveURL)).count, limit)
                } else {
                    XCTAssertThrowsError(try seal(limits, to: copy)) {
                        XCTAssertEqual($0 as? BackupContainer.Error, .sizeLimitExceeded)
                    }
                    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
                    XCTAssertThrowsError(try BackupContainer.open(at: whole, passphrase: "limit-passphrase-1",
                                                                  stagingDirectory: stage, limits: limits)) {
                        XCTAssertEqual($0 as? BackupContainer.Error, .sizeLimitExceeded)
                    }
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stage.path), [])
                }
            }
        }
    }

    /// Volumes without a full sync still save. A full sync that really failed must not pass as saved.
    func testFullSyncFallsBackOnlyWhenTheVolumeLacksIt() throws {
        let fd = Darwin.open(try makeFile("sync", data: Data("x".utf8)).path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(BackupContainer.syncToDisk(fd), 0)
        for (code, expected) in [(ENOTSUP, 0), (EINVAL, 0), (ENOTTY, 0), (EIO, -1), (ENOSPC, -1), (EDQUOT, -1)] as [(Int32, Int32)] {
            XCTAssertEqual(BackupContainer.syncToDisk(fd) { _ in errno = code; return -1 }, expected, "\(code)")
        }
        try BackupContainer.syncFolder(of: tmpRoot.appendingPathComponent("sync"))
        try BackupContainer.syncFolder(of: tmpRoot.appendingPathComponent("missing/file"))
        try BackupContainer.syncFolder(of: tmpRoot.appendingPathComponent("sync")) { _ in errno = ENOTSUP; return -1 }
        XCTAssertThrowsError(try BackupContainer.syncFolder(of: tmpRoot.appendingPathComponent("sync")) { _ in errno = EIO; return -1 }) {
            XCTAssertEqual($0 as? BackupContainer.Error, .unconfirmedSave)
        }
    }

    func testManifestInvariants() throws {
        // fixedNodeLocked without .fixedNode must fail
        XCTAssertThrowsError(try sampleManifest(network: .hostDirect, fixedLocked: true).validate(
            hasSecretEntry: false, hasClaudeEntry: false, hasBrowserEntry: false
        ))
        // secret present without .fixedNode must fail
        XCTAssertThrowsError(try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: ProxySecret(exit: "socks5://192.0.2.10:1080#placeholder"),
            claudeArchiveURL: nil,
            browserArchiveURL: nil,
            passphrase: "valid-passphrase-1",
            to: tmpRoot.appendingPathComponent("bad-manifest.cchbackup")
        ))
    }

    func testConfigurationAndCombinedLimitsRejectBeforeWriting() throws {
        let destination = try makeFile("keep.cchbackup", data: Data("original".utf8))
        var manifest = sampleManifest(network: .offline, fixedLocked: false)
        let archive = try makeFile("state.tgz", data: Data(count: 1024))
        func seal(total: UInt64) throws {
            try BackupContainer.seal(
                manifest: manifest, secret: nil, claudeArchiveURL: archive, browserArchiveURL: archive,
                passphrase: UUID().uuidString, to: destination, limits: .init(maxPlaintextBytes: total))
        }
        // Both entries fit separately. The manifest and TLV overhead must still count.
        XCTAssertThrowsError(try seal(total: 2048)) {
            XCTAssertEqual($0 as? BackupContainer.Error, .sizeLimitExceeded)
        }
        manifest.account.sharedFolderNames = [String(repeating: "x", count: BackupContainer.maxJSONMemberBytes)]
        XCTAssertThrowsError(try seal(total: BackupContainer.defaultMaxPlaintextBytes)) {
            XCTAssertEqual($0 as? BackupContainer.Error, .configurationTooLarge)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
    }

    func testSealEnforcesPerEntrySizeLimit() throws {
        let oversized = try makeFile("oversized.tgz", data: Data(repeating: 0x5A, count: 12_000))
        let outURL = tmpRoot.appendingPathComponent("rejected.cchbackup")
        XCTAssertThrowsError(try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: oversized,
            browserArchiveURL: nil,
            passphrase: "valid-passphrase-1",
            to: outURL,
            limits: .init(maxPlaintextBytes: 1_000_000, maxEntryBytes: 10_000)
        )) {
            XCTAssertEqual($0 as? BackupContainer.Error, .sizeLimitExceeded)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outURL.path))
    }

    func testSealRejectsChangesToUnreadBytesDuringStreaming() throws {
        let chunk = BackupContainer.minChunkSize
        let bytes = Data(repeating: 0x3C, count: 3 * chunk)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let expected = try XCTUnwrap(BackupContainer.ArchiveIntegrity(size: UInt64(bytes.count), sha256: digest))
        let output = try makeFile("existing.cchbackup", data: Data("original".utf8))
        for offset in [bytes.count - 1, bytes.count] {
            let input = try makeFile("input.tgz", data: bytes)
            let writer = try FileHandle(forWritingTo: input)
            defer { try? writer.close() }
            var changed = false
            XCTAssertThrowsError(try BackupContainer.seal(
                manifest: sampleManifest(), secret: nil, claudeArchiveURL: input, browserArchiveURL: nil,
                passphrase: UUID().uuidString, to: output, expectedClaude: expected, chunkSize: chunk,
                onProgress: { _, _ in
                    guard !changed else { return }
                    do {
                        try writer.seek(toOffset: UInt64(offset))
                        try writer.write(contentsOf: Data([0]))
                        changed = true
                    } catch { XCTFail("\(error)") }
                }
            )) { XCTAssertEqual($0 as? BackupContainer.Error, .digestMismatch("Claude")) }
            XCTAssertTrue(changed)
            XCTAssertEqual(try Data(contentsOf: output), Data("original".utf8))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmpRoot.path).count, 2)
        }
    }

    func testSealAndOpenCancelCleanlyWithoutLeavingFiles() throws {
        let claude = try makeFile("claude.tgz", data: Data(repeating: 0x3C, count: 200_000))
        let outDir = tmpRoot.appendingPathComponent("cancel-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let outURL = outDir.appendingPathComponent("cancelled.cchbackup")
        var chunks = 0
        XCTAssertThrowsError(try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: claude,
            browserArchiveURL: nil,
            passphrase: "valid-passphrase-1",
            to: outURL,
            chunkSize: BackupContainer.minChunkSize,
            isCancelled: {
                chunks += 1
                return chunks >= 2
            }
        )) { error in
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outDir.path), [])

        let fullURL = outDir.appendingPathComponent("full.cchbackup")
        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: claude,
            browserArchiveURL: nil,
            passphrase: "valid-passphrase-1",
            to: fullURL,
            chunkSize: BackupContainer.minChunkSize
        )
        let stageDir = tmpRoot.appendingPathComponent("cancel-stage", isDirectory: true)
        var readChunks = 0
        XCTAssertThrowsError(try BackupContainer.open(
            at: fullURL,
            passphrase: "valid-passphrase-1",
            stagingDirectory: stageDir,
            isCancelled: {
                readChunks += 1
                return readChunks >= 2
            }
        )) { error in
            XCTAssertTrue(error is CancellationError, "expected CancellationError, got \(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stageDir.path), [])
    }

    func testVerifyPassphraseMultiChunkSingleChunkExactMultipleAndErrors() throws {
        // 1. Multi-chunk backup (> 1 MiB, default 1 MiB chunkSize)
        let largePayload = Data((0..<(1_200_000)).map { UInt8(($0 * 13) & 0xFF) })
        let largeArchive = try makeFile("large-claude.tgz", data: largePayload)
        let multiURL = tmpRoot.appendingPathComponent("multi.cchbackup")
        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: largeArchive,
            browserArchiveURL: nil,
            passphrase: "correct-passphrase-1",
            to: multiURL
        )
        let multiData = try Data(contentsOf: multiURL)
        XCTAssertGreaterThan(multiData.count, BackupContainer.defaultProbeByteCount)
        let multiPrefix = Data(multiData.prefix(BackupContainer.defaultProbeByteCount))
        let multiHeader = try BackupContainer.verifyPassphrase(
            prefixData: multiPrefix,
            totalFileSize: UInt64(multiData.count),
            passphrase: "correct-passphrase-1"
        )
        XCTAssertEqual(multiHeader.chunkSize, BackupContainer.defaultChunkSize)

        XCTAssertThrowsError(try BackupContainer.verifyPassphrase(
            prefixData: multiPrefix,
            totalFileSize: UInt64(multiData.count),
            passphrase: "wrong-passphrase-1"
        )) { error in
            XCTAssertEqual(error as? BackupContainer.Error, .corruptOrWrongPassphrase)
        }

        // Forged totalFileSize that flips isFinal must fail.
        let multiInfo = try BackupContainer.inspectPrefixHeader(multiPrefix, totalFileSize: UInt64(multiData.count))
        XCTAssertFalse(multiInfo.isFinal)
        XCTAssertThrowsError(try BackupContainer.verifyPassphrase(
            prefixData: multiPrefix,
            totalFileSize: multiInfo.chunk0EndBytes,
            passphrase: "correct-passphrase-1"
        ))

        // 2. Single-chunk small backup (< 1 MiB, isFinal == true)
        let smallURL = tmpRoot.appendingPathComponent("small.cchbackup")
        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: nil,
            browserArchiveURL: nil,
            passphrase: "small-passphrase-1",
            to: smallURL
        )
        let smallData = try Data(contentsOf: smallURL)
        XCTAssertLessThan(smallData.count, BackupContainer.defaultProbeByteCount)
        let smallInfo = try BackupContainer.inspectPrefixHeader(smallData, totalFileSize: UInt64(smallData.count))
        XCTAssertTrue(smallInfo.isFinal)
        _ = try BackupContainer.verifyPassphrase(
            prefixData: smallData,
            totalFileSize: UInt64(smallData.count),
            passphrase: "small-passphrase-1"
        )
        XCTAssertThrowsError(try BackupContainer.verifyPassphrase(
            prefixData: smallData,
            totalFileSize: UInt64(smallData.count),
            passphrase: "small-wrong-pass-1"
        )) { error in
            XCTAssertEqual(error as? BackupContainer.Error, .corruptOrWrongPassphrase)
        }

        // 3. Exact chunk multiple + empty final chunk (chunk0 is full, total has 20-byte empty final frame)
        let probeSmall = tmpRoot.appendingPathComponent("probe-exact.cchbackup")
        let dummyArchive = try makeFile("dummy.tgz", data: Data(repeating: 0xAA, count: 16))
        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: dummyArchive,
            browserArchiveURL: nil,
            passphrase: "exact-passphrase-1",
            to: probeSmall,
            chunkSize: BackupContainer.minChunkSize
        )
        let probeOpened = try BackupContainer.open(
            at: probeSmall,
            passphrase: "exact-passphrase-1",
            stagingDirectory: tmpRoot.appendingPathComponent("exact-stage", isDirectory: true)
        )
        let manifestBytes = try JSONEncoder().encode(probeOpened.manifest).count
        // Compute exact claude archive length so total TLV plaintext == minChunkSize (65536).
        // TLV overhead: (1+4+manifestBytes) + (1+4+archiveLen) == 65536
        let rawArchiveLen = BackupContainer.minChunkSize - (5 + manifestBytes + 5)
        // Re-verify manifest size with real SHA256 (JSON length is identical since SHA256 hex is always 64 chars).
        let exactArchive = try makeFile("exact.tgz", data: Data(repeating: 0x5A, count: rawArchiveLen))
        let exactURL = tmpRoot.appendingPathComponent("exact.cchbackup")
        try BackupContainer.seal(
            manifest: sampleManifest(network: .offline, fixedLocked: false),
            secret: nil,
            claudeArchiveURL: exactArchive,
            browserArchiveURL: nil,
            passphrase: "exact-passphrase-1",
            to: exactURL,
            chunkSize: BackupContainer.minChunkSize
        )
        let exactData = try Data(contentsOf: exactURL)
        let exactInfo = try BackupContainer.inspectPrefixHeader(exactData, totalFileSize: UInt64(exactData.count))
        XCTAssertFalse(exactInfo.isFinal, "exact multiple chunk must have a trailing empty final frame")
        XCTAssertEqual(exactInfo.chunk0EndBytes + 20, UInt64(exactData.count))
        _ = try BackupContainer.verifyPassphrase(
            prefixData: exactData,
            totalFileSize: UInt64(exactData.count),
            passphrase: "exact-passphrase-1"
        )

        // 4. Truncated header / bad magic / truncated chunk0
        XCTAssertThrowsError(try BackupContainer.verifyPassphrase(
            prefixData: Data("BADMAGIC12345678".utf8),
            totalFileSize: 100,
            passphrase: "correct-passphrase-1"
        ))
        XCTAssertThrowsError(try BackupContainer.verifyPassphrase(
            prefixData: Data(multiData.prefix(20)),
            totalFileSize: UInt64(multiData.count),
            passphrase: "correct-passphrase-1"
        ))
    }
}
