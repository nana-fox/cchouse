import CCHCore
import CryptoKit
import Darwin
import Foundation
import libzstd

/// Installs the shared system base (`base/{debian13-arm64.raw, debian13-arm64.efi, manifest.json}`) from a
/// release archive (`.tar.zst`, or an uncompressed `.tar`) or from an existing base directory.
///
/// An expected archive SHA-256 is checked over the whole file before a single byte is unpacked, and the
/// unpacked stream is capped (`maxExtractedBytes`) so a hostile archive cannot fill the disk.
/// Everything happens in `run/base-staging-<uuid>/`. `base/` is replaced by one atomic swap, and only
/// after the manifest (hashes, required capabilities) and the SHA-256 of the staged files check out.
/// Cancel, a bad archive or any error leaves `base/` exactly as it was and removes the staging dir.
/// Blocking: call off the main thread. Accounts never notice: their disks are independent clones.
final class BaseInstaller: @unchecked Sendable {
    enum Step: Equatable {
        case hashing(Double)
        case extracting(Double)
        case copying
        case verifying(Double)
        case installing
    }

    struct Failure: Error, Equatable, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
        static let cancelled = Failure("已取消")
    }

    static let diskName = "debian13-arm64.raw"
    static let efiName = "debian13-arm64.efi"
    static let manifestName = "manifest.json"
    /// SHA-256 of the archive the installed base was extracted from (absent for folder imports / unchecked archives).
    static let archiveSHAName = ".archive-sha256"
    static let stagingPrefix = "base-staging-"
    static let downloadPrefix = "base-download-"
    /// Sparse raw (~2.3 GiB allocated) + EFI + headroom.
    static let requiredFreeBytes: Int64 = 3 << 30
    /// Ceiling on the decompressed tar stream (a 12 GiB raw + EFI + headers fits with room to spare).
    static let defaultMaxExtractedBytes: Int64 = 16 << 30

    /// Decompressed-bytes limit for `installArchive` (tests lower it).
    var maxExtractedBytes = BaseInstaller.defaultMaxExtractedBytes

    let store: AccountStore
    private var paths: CCHPaths { store.paths }
    private let lock = NSLock()
    private var cancelledFlag = false
    private var tar: Process?

    init(store: AccountStore) { self.store = store }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelledFlag }

    func cancel() {
        lock.lock()
        cancelledFlag = true
        let t = tar
        lock.unlock()
        if let t, t.isRunning { t.terminate() }
    }

    private func checkCancel() throws { if isCancelled { throw Failure.cancelled } }

    /// Removes staging dirs / partial downloads a crashed or killed install left behind (single-instance only).
    static func cleanLeftovers(runDir: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: runDir.path)) ?? []
        where name.hasPrefix(stagingPrefix) || name.hasPrefix(downloadPrefix) {
            try? fm.removeItem(at: runDir.appendingPathComponent(name))
        }
    }

    // MARK: entry points

    func installArchive(_ archive: URL, expectedSHA256: String?, progress: @escaping (Step) -> Void) throws -> BaseManifest.Release {
        try store.ensureLayout()
        let staging = try makeStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        try checkFreeSpace()
        let extract = staging.appendingPathComponent("extract", isDirectory: true)
        try FileManager.default.createDirectory(at: extract, withIntermediateDirectories: false)
        // Trust first: a wrong or tampered archive is refused before tar or zstd ever sees it. Case and a
        // `sha256:` prefix don't matter; anything that is not a hash simply never matches.
        let expectedSHA256 = expectedSHA256.map { BaseManifest.normalizeSHA256($0) ?? $0 }
        if let want = expectedSHA256 {
            progress(.hashing(0))
            let got = try sha256(archive) { f in progress(.hashing(f)) }
            guard got == want else { throw Failure("运行环境 SHA-256 不匹配：期望 \(want)，实际 \(got)") }
        }
        try self.extract(archive, into: extract, expectedSHA256: expectedSHA256, progress: progress)
        let staged = staging.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        let found = try Self.locate(in: extract)
        for name in [Self.diskName, Self.efiName, Self.manifestName] {
            try FileManager.default.moveItem(at: found.appendingPathComponent(name), to: staged.appendingPathComponent(name))
        }
        let release = try verify(staged, progress: progress)
        // Which published archive this base came from (verified above): the app compares it with its
        // built-in CCHBaseSHA256 to offer 「有新版运行环境」.
        if let want = expectedSHA256 {
            try FileOps.writeAtomically(Data((want + "\n").utf8), to: staged.appendingPathComponent(Self.archiveSHAName), mode: 0o644)
        }
        try checkCancel()
        progress(.installing)
        try commit(staged)
        return release
    }

    func installDirectory(_ dir: URL, progress: @escaping (Step) -> Void) throws -> BaseManifest.Release {
        try store.ensureLayout()
        let src = try Self.locate(in: dir)
        // Read the manifest before copying anything: a too-old or hash-less base is refused right away.
        _ = try BaseManifest.release(try Self.readManifest(src.appendingPathComponent(Self.manifestName)))
        let staging = try makeStaging()
        defer { try? FileManager.default.removeItem(at: staging) }
        try checkFreeSpace()
        let staged = staging.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        progress(.copying)
        for name in [Self.diskName, Self.efiName, Self.manifestName] {
            try checkCancel()
            // APFS clone when on the same volume; otherwise a sparse-preserving copy.
            let flags = copyfile_flags_t(COPYFILE_CLONE) | copyfile_flags_t(COPYFILE_DATA_SPARSE)
            let rc = copyfile(src.appendingPathComponent(name).path, staged.appendingPathComponent(name).path, nil, flags)
            guard rc == 0 else { throw Failure("复制 \(name) 失败：\(String(cString: strerror(errno)))") }
        }
        // Hash what will be installed, not the source (it could change underneath us).
        let release = try verify(staged, progress: progress)
        try checkCancel()
        progress(.installing)
        try commit(staged)
        return release
    }

    // MARK: steps

    private func makeStaging() throws -> URL {
        let url = paths.runDir.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func checkFreeSpace() throws {
        let v = try? paths.runDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = v?.volumeAvailableCapacityForImportantUsage, free > 0, free < Self.requiredFreeBytes {
            throw Failure("磁盘空间不足：安装运行环境至少需要 3 GB 可用空间")
        }
    }

    /// archive → (zstd) → /usr/bin/tar -xS (holes stay holes) into `dir`. The bytes are hashed again on the way
    /// so a file swapped after the up-front check is still caught; output beyond `maxExtractedBytes` aborts.
    private func extract(_ archive: URL, into dir: URL, expectedSHA256: String?, progress: @escaping (Step) -> Void) throws {
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: archive) } catch { throw Failure("无法读取运行环境文件：\(error.localizedDescription)") }
        defer { try? input.close() }
        let total = max((try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)??.int64Value ?? 0, 1)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        // Default bsdtar safety stays on: no absolute paths, no `..`, no writing through symlinks.
        p.arguments = ["-x", "-S", "-f", "-", "-C", dir.path]
        let stdin = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = FileHandle.nullDevice
        p.standardError = stderr
        let errText = LockedText()
        stderr.fileHandleForReading.readabilityHandler = { h in errText.append(h.availableData) }
        lock.lock()
        if cancelledFlag { lock.unlock(); throw Failure.cancelled }
        do { try p.run() } catch { lock.unlock(); throw Failure("无法启动解压：\(error.localizedDescription)") }
        tar = p
        lock.unlock()
        let wfd = stdin.fileHandleForWriting.fileDescriptor
        _ = fcntl(wfd, F_SETNOSIGPIPE, 1)
        var tarFinished = false
        defer {
            if !tarFinished { if p.isRunning { p.terminate() }; try? stdin.fileHandleForWriting.close(); p.waitUntilExit() }
            stderr.fileHandleForReading.readabilityHandler = nil
            lock.lock(); tar = nil; lock.unlock()
        }

        var hasher = SHA256()
        var decoder: ZstdStream?
        var sniffed = false
        var read: Int64 = 0
        var lastReported = -1.0
        var pipeBroken = false
        var written: Int64 = 0
        var overLimit = false
        let limit = maxExtractedBytes
        /// Forwards one block to tar; false stops the stream (tar gave up, or the size cap was hit).
        func forward(_ out: Data) -> Bool {
            if pipeBroken || overLimit { return false }
            written += Int64(out.count)
            if written > limit { overLimit = true; return false }
            pipeBroken = !Self.writeAll(wfd, out)
            return !pipeBroken
        }
        while true {
            try checkCancel()
            let chunk: Data
            do { chunk = try input.read(upToCount: 1 << 20) ?? Data() } catch { throw Failure("读取运行环境文件失败：\(error.localizedDescription)") }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            read += Int64(chunk.count)
            if !sniffed {
                sniffed = true
                if chunk.starts(with: [0x28, 0xB5, 0x2F, 0xFD]) {
                    decoder = try ZstdStream()
                } else if !Self.isPlainTar(chunk) {
                    // gz / xz / bz2 would be decoded inside tar, out of reach of the size cap: refuse them.
                    throw Failure("不支持的运行环境格式：请使用 .tar.zst 压缩包（或未压缩的 .tar）")
                }
            }
            if let decoder {
                try decoder.feed(chunk, sink: forward)
            } else {
                _ = forward(chunk)
            }
            if overLimit {
                throw Failure("运行环境解压后超过 \(limit >> 30) GB 上限，已中止（压缩包异常或不是 cchouse 运行环境）")
            }
            if pipeBroken { break } // tar gave up: its own error says why
            let f = Double(read) / Double(total)
            if f - lastReported >= 0.005 { lastReported = f; progress(.extracting(min(f, 1))) }
        }
        try? stdin.fileHandleForWriting.close()
        p.waitUntilExit()
        tarFinished = true
        try checkCancel()
        if !pipeBroken {
            if let want = expectedSHA256 {
                let got = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                guard got == want else { throw Failure("运行环境文件在校验后被改动（SHA-256 不再匹配），请重新获取") }
            }
            if let decoder, !decoder.atFrameEnd { throw Failure("运行环境压缩包不完整（下载是否中断？），请重新获取") }
        }
        guard p.terminationStatus == 0, !pipeBroken else {
            let msg = errText.firstLine
            throw Failure("解压运行环境失败" + (msg.isEmpty ? "（tar 退出码 \(p.terminationStatus)）" : "：\(msg)"))
        }
    }

    /// ustar / GNU tar: "ustar" at offset 257 of the first header.
    static func isPlainTar(_ head: Data) -> Bool {
        guard head.count >= 262 else { return false }
        return head[head.startIndex + 257 ..< head.startIndex + 262].elementsEqual("ustar".utf8)
    }

    /// The directory holding the three base files: `dir` itself, or its single top-level folder.
    static func locate(in dir: URL) throws -> URL {
        var candidates = [dir]
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        for n in names {
            let u = dir.appendingPathComponent(n, isDirectory: true)
            var st = stat()
            if lstat(u.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR { candidates.append(u) }
        }
        for c in candidates where [diskName, efiName, manifestName].allSatisfy({ isRegularFile(c.appendingPathComponent($0)) }) {
            return c
        }
        throw Failure("这不是运行环境：根目录需要包含 \(diskName)、\(efiName) 与 \(manifestName)")
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func readManifest(_ url: URL) throws -> Data {
        guard let h = try? FileHandle(forReadingFrom: url) else { throw BaseManifest.ManifestError.unreadable }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: 1 << 20)) ?? nil
        guard let data, data.count < 1 << 20 else { throw BaseManifest.ManifestError.unreadable }
        return data
    }

    /// Manifest checks, then the SHA-256 and size of the staged disk / EFI against it.
    func verify(_ staged: URL, progress: @escaping (Step) -> Void) throws -> BaseManifest.Release {
        let release = try BaseManifest.release(try Self.readManifest(staged.appendingPathComponent(Self.manifestName)))
        let disk = staged.appendingPathComponent(Self.diskName), efi = staged.appendingPathComponent(Self.efiName)
        let size = (try? FileManager.default.attributesOfItem(atPath: disk.path)[.size] as? NSNumber)??.uint64Value ?? 0
        guard size == release.diskSize else { throw Failure("运行环境磁盘大小与 manifest 不符（\(size) ≠ \(release.diskSize)）") }
        progress(.verifying(0))
        let diskHash = try sha256(disk) { f in progress(.verifying(f)) }
        guard diskHash == release.diskSHA256 else { throw Failure("运行环境磁盘校验失败（SHA-256 与 manifest 不符），文件可能已损坏") }
        guard try sha256(efi, progress: nil) == release.efiSHA256 else { throw Failure("运行环境 EFI 校验失败（SHA-256 与 manifest 不符）") }
        progress(.verifying(1))
        return release
    }

    private func sha256(_ url: URL, progress: ((Double) -> Void)?) throws -> String {
        guard let h = try? FileHandle(forReadingFrom: url) else { throw Failure("无法读取 \(url.lastPathComponent)") }
        defer { try? h.close() }
        let total = max(Double((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.int64Value ?? 1), 1)
        var hasher = SHA256()
        var done = 0.0, last = 0.0
        while true {
            try checkCancel()
            let chunk = try autoreleasepool { try h.read(upToCount: 8 << 20) } ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            done += Double(chunk.count)
            if let progress, done / total - last >= 0.005 { last = done / total; progress(min(last, 1)) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// One atomic swap of `staged` with `base/` (the old base ends up in staging and is deleted with it).
    private func commit(_ staged: URL) throws {
        try store.ensureLayout()
        let fm = FileManager.default
        for name in [Self.diskName, Self.efiName, Self.manifestName] {
            try? fm.setAttributes([.posixPermissions: name == Self.manifestName ? 0o644 : 0o600],
                                  ofItemAtPath: staged.appendingPathComponent(name).path)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staged.path)
        let base = paths.baseDir.path
        if fm.fileExists(atPath: base) {
            guard renamex_np(staged.path, base, UInt32(RENAME_SWAP)) == 0 else {
                throw Failure("替换运行环境失败：\(String(cString: strerror(errno)))")
            }
        } else {
            guard rename(staged.path, base) == 0 else { throw Failure("安装运行环境失败：\(String(cString: strerror(errno)))") }
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard var p = raw.baseAddress else { return true }
            var left = raw.count
            while left > 0 {
                let n = Darwin.write(fd, p, left)
                if n < 0 { if errno == EINTR { continue }; return false }
                p += n; left -= n
            }
            return true
        }
    }
}

/// Streaming zstd decoder (multi-frame; long windows up to 2 GiB as `zstd --long=31` writes).
final class ZstdStream {
    private let ctx: OpaquePointer
    private var out: [UInt8]
    /// The last decode call ended exactly at a frame boundary (a truncated archive never does).
    private(set) var atFrameEnd = true

    init() throws {
        guard let c = ZSTD_createDCtx() else { throw BaseInstaller.Failure("无法初始化 zstd 解压") }
        ctx = c
        _ = ZSTD_DCtx_setParameter(ctx, ZSTD_d_windowLogMax, 31)
        out = [UInt8](repeating: 0, count: ZSTD_DStreamOutSize())
    }

    deinit { ZSTD_freeDCtx(ctx) }

    /// Decodes `data`, handing each output block to `sink`; stops early (returns false) once `sink` returns false.
    @discardableResult
    func feed(_ data: Data, sink: (Data) -> Bool) throws -> Bool {
        try data.withUnsafeBytes { raw -> Bool in
            var input = ZSTD_inBuffer(src: raw.baseAddress, size: raw.count, pos: 0)
            var full = false
            repeat {
                let (r, produced) = out.withUnsafeMutableBytes { o -> (Int, Int) in
                    var output = ZSTD_outBuffer(dst: o.baseAddress, size: o.count, pos: 0)
                    let r = ZSTD_decompressStream(ctx, &output, &input)
                    return (r, output.pos)
                }
                if ZSTD_isError(r) != 0 {
                    throw BaseInstaller.Failure("运行环境压缩数据损坏（\(String(cString: ZSTD_getErrorName(r)))）")
                }
                atFrameEnd = r == 0
                if produced > 0, !sink(Data(out[0..<produced])) { return false }
                full = produced == out.count
            } while input.pos < input.size || full
            return true
        }
    }
}

/// tar's stderr, collected off its pipe (bounded).
private final class LockedText: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) { lock.lock(); if data.count < 8192 { data.append(d) }; lock.unlock() }
    var firstLine: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }
}
