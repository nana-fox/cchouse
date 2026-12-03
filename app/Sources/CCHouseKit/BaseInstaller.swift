import CCHCore
import CryptoKit
import Darwin
import Foundation
import libzstd
import os

/// Installs the shared system base (`base/{debian13-arm64.raw, debian13-arm64.efi, manifest.json}`) from a
/// release archive (`.tar.zst`, or an uncompressed `.tar`) or from an existing base directory.
///
/// An expected archive SHA-256 is checked over the whole file before a single byte is unpacked, and the
/// archive, unpacked stream and what sparse members expand to are capped (`maxExtractedBytes`) so a hostile archive
/// cannot fill the disk. Zero blocks are written as holes (BaseTarReader), so the 12 GiB raw takes ~2 GiB.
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

    struct InstalledMediaFailure: LocalizedError, CustomStringConvertible {
        let detail: String
        var description: String { "\(detail)。请重新下载或导入运行环境" }
        var errorDescription: String? { description }
    }

    /// An account's private staging files and the identity captured with them. The caller owns
    /// `directory` after capture and removes it when publication completes or the operation fails.
    struct InstalledClone: Sendable {
        let directory: URL
        let base: BaseUpgradePolicy.Base
        fileprivate let release: BaseManifest.Release

        var disk: URL { directory.appendingPathComponent("disk.raw") }
        var efi: URL { directory.appendingPathComponent("efi.nvram") }
    }

    static let diskName = "debian13-arm64.raw"
    static let efiName = "debian13-arm64.efi"
    static let manifestName = "manifest.json"
    /// SHA-256 of the archive the installed base was extracted from (absent for folder imports / unchecked archives).
    static let archiveSHAName = ".archive-sha256"
    /// Fingerprint of the manifest whose media passed verification, also for folder imports.
    private static let verifiedManifestSHAName = ".verified-manifest-sha256"
    static let stagingPrefix = "base-staging-"
    static let downloadPrefix = "base-download-"
    /// Sparse raw (~2 GiB allocated, zero blocks stay holes) + EFI + headroom.
    static let requiredFreeBytes: Int64 = 3 << 30
    /// Ceiling on the decompressed tar stream (a 12 GiB raw + EFI + headers fits with room to spare).
    static let defaultMaxExtractedBytes: Int64 = 16 << 30

    /// Byte ceiling applied separately to the archive and to its extracted contents (tests lower it).
    var maxExtractedBytes = BaseInstaller.defaultMaxExtractedBytes

    let store: AccountStore
    private var paths: CCHPaths { store.paths }
    private let lock = NSLock()
    private var cancelledFlag = false

    init(store: AccountStore) { self.store = store }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelledFlag }

    func cancel() {
        lock.lock()
        cancelledFlag = true
        lock.unlock()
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
        // The caller's file can change at any time: hash and unpack a private snapshot of it instead.
        let snapshot = try snapshotArchive(archive, into: staging, progress: progress)
        // Trust first: a wrong or tampered archive is refused before zstd or the tar reader ever sees it. Case and a
        // `sha256:` prefix don't matter; anything that is not a hash simply never matches.
        let expectedSHA256 = expectedSHA256.map { BaseManifest.normalizeSHA256($0) ?? $0 }
        if let want = expectedSHA256 {
            progress(.hashing(0))
            let got = try sha256(snapshot) { f in progress(.hashing(f)) }
            guard got == want else { throw Failure("运行环境 SHA-256 不匹配：期望 \(want)，实际 \(got)") }
        }
        try self.extract(snapshot, into: extract, progress: progress)
        try? FileManager.default.removeItem(at: snapshot)
        let staged = staging.appendingPathComponent("base", isDirectory: true)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        let found = try Self.locate(in: extract)
        for name in [Self.diskName, Self.efiName, Self.manifestName] {
            try FileManager.default.moveItem(at: found.appendingPathComponent(name), to: staged.appendingPathComponent(name))
        }
        let release = try verify(staged, recordManifestSHA: true, progress: progress)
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
        let release = try verify(staged, recordManifestSHA: true, progress: progress)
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

    /// `archive` cloned (APFS, same volume) or copied into `staging` (0700), 0600 and a regular file.
    private func snapshotArchive(_ archive: URL, into staging: URL, progress: @escaping (Step) -> Void) throws -> URL {
        try checkCancel()
        let safeOpen = O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let source = open(archive.path, O_RDONLY | safeOpen)
        guard source >= 0 else { throw Failure("无法读取运行环境文件：\(String(cString: strerror(errno)))") }
        defer { close(source) }
        var sourceInfo = stat()
        guard fstat(source, &sourceInfo) == 0, (sourceInfo.st_mode & S_IFMT) == S_IFREG else {
            throw Failure("这不是运行环境：请选择 .tar.zst 压缩包文件")
        }
        let size = sourceInfo.st_size
        let limit = maxExtractedBytes
        let tooLarge = Failure("运行环境归档文件超过 \(limit) 字节上限")
        guard size >= 0, size <= limit else { throw tooLarge }
        let sizeChanged = Failure("运行环境归档文件大小在复制期间发生变化，请重新选择")

        progress(.copying)
        try checkCancel()
        let snapshot = staging.appendingPathComponent("archive")
        // A clone inherits file flags. Copy just the data when those flags could prevent chmod or unlink.
        let userLocks = UInt32(UF_IMMUTABLE | UF_APPEND)
        let cloneLocks = userLocks | UInt32(SF_IMMUTABLE | SF_APPEND | SF_NOUNLINK | SF_RESTRICTED)
        let cloned = (sourceInfo.st_flags & cloneLocks) == 0
            && fclonefileat(source, AT_FDCWD, snapshot.path, UInt32(CLONE_NOOWNERCOPY)) == 0
        let access = cloned ? O_RDONLY : O_WRONLY | O_CREAT | O_EXCL
        let output = open(snapshot.path, access | safeOpen, 0o600)
        guard output >= 0 else {
            if errno == ENOSPC || errno == EDQUOT { throw Self.snapshotSpaceFailure }
            throw Failure("复制运行环境文件失败：\(String(cString: strerror(errno)))")
        }
        defer { close(output) }
        var snapshotInfo = stat()
        guard fstat(output, &snapshotInfo) == 0, (snapshotInfo.st_mode & S_IFMT) == S_IFREG,
              snapshotInfo.st_nlink == 1,
              snapshotInfo.st_dev != sourceInfo.st_dev || snapshotInfo.st_ino != sourceInfo.st_ino else {
            throw Failure("复制运行环境文件失败：快照不是普通文件")
        }
        // A user could have locked the source between fstat and clone. Clear those flags on the clone only.
        if (snapshotInfo.st_flags & userLocks) != 0, fchflags(output, snapshotInfo.st_flags & ~userLocks) != 0 {
            throw Failure("无法解除运行环境快照的文件锁定")
        }
        guard fchmod(output, 0o600) == 0 else {
            throw Failure("无法限制运行环境快照权限：\(String(cString: strerror(errno)))")
        }
        if cloned {
            guard snapshotInfo.st_size <= limit else { throw tooLarge }
            guard snapshotInfo.st_size == size else { throw sizeChanged }
        } else {
            try checkSnapshotSpace(output, bytes: size)
            let inputHandle = FileHandle(fileDescriptor: source)
            let outputHandle = FileHandle(fileDescriptor: output)
            var copied: Int64 = 0
            while true {
                try checkCancel()
                let count = Int(min(1 << 20, size - copied + 1))
                let chunk = try autoreleasepool { try inputHandle.read(upToCount: count) } ?? Data()
                if chunk.isEmpty { break }
                let bytes = Int64(chunk.count)
                guard bytes <= limit - copied else { throw tooLarge }
                guard bytes <= size - copied else { throw sizeChanged }
                try checkSnapshotSpace(output, bytes: bytes)
                try checkCancel()
                do {
                    try outputHandle.write(contentsOf: chunk)
                } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
                    throw Self.snapshotSpaceFailure
                }
                copied += bytes
            }
            guard copied == size else { throw sizeChanged }
        }
        try checkCancel()
        return snapshot
    }

    private static let snapshotSpaceFailure = Failure("磁盘空间不足：复制归档后需保留 3 GB 可用空间以安装运行环境")

    private func checkSnapshotSpace(_ output: Int32, bytes: Int64) throws {
        var volume = statfs()
        guard fstatfs(output, &volume) == 0 else {
            throw Failure("无法检查运行环境快照所在磁盘的可用空间：\(String(cString: strerror(errno)))")
        }
        // Use blocks available to this process on the destination volume, excluding purgeable space.
        let available = Int64(volume.f_bavail) * Int64(volume.f_bsize)
        guard bytes <= available - Self.requiredFreeBytes else { throw Self.snapshotSpaceFailure }
    }

    private func checkFreeSpace() throws {
        let v = try? paths.runDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = v?.volumeAvailableCapacityForImportantUsage, free > 0, free < Self.requiredFreeBytes {
            throw Failure("磁盘空间不足：安装运行环境至少需要 3 GB 可用空间")
        }
    }

    /// archive (the private snapshot) → (zstd) → BaseTarReader (only the three base files, holes stay holes) into
    /// `dir`; a decompressed stream or logical (sparse) size beyond `maxExtractedBytes` aborts.
    private func extract(_ archive: URL, into dir: URL, progress: @escaping (Step) -> Void) throws {
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: archive) } catch { throw Failure("无法读取运行环境文件：\(error.localizedDescription)") }
        defer { try? input.close() }
        let total = max((try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)??.int64Value ?? 0, 1)

        let limit = maxExtractedBytes
        let reader = BaseTarReader(into: dir, names: [Self.diskName, Self.efiName, Self.manifestName], maxLogicalBytes: limit)
        var decoder: ZstdStream?
        var sniffed = false
        var read: Int64 = 0
        var lastReported = -1.0
        var written: Int64 = 0
        var overLimit = false
        var readerError: Error?
        /// Hands one block to the tar reader; false stops the stream (bad tar, or the size cap was hit).
        func forward(_ out: Data) -> Bool {
            if readerError != nil || overLimit { return false }
            written += Int64(out.count)
            if written > limit { overLimit = true; return false }
            do { try reader.feed(out) } catch { readerError = error; return false }
            return true
        }
        while true {
            try checkCancel()
            let chunk: Data
            do { chunk = try input.read(upToCount: 1 << 20) ?? Data() } catch { throw Failure("读取运行环境文件失败：\(error.localizedDescription)") }
            if chunk.isEmpty { break }
            read += Int64(chunk.count)
            if !sniffed {
                sniffed = true
                if chunk.starts(with: [0x28, 0xB5, 0x2F, 0xFD]) {
                    decoder = try ZstdStream()
                } else if !Self.isPlainTar(chunk) {
                    // Only zstd is decoded here, under the size cap: gz / xz / bz2 are refused.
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
            if let readerError { throw readerError }
            let f = Double(read) / Double(total)
            if f - lastReported >= 0.005 { lastReported = f; progress(.extracting(min(f, 1))) }
        }
        try checkCancel()
        if let decoder, !decoder.atFrameEnd { throw Failure("运行环境压缩包不完整（下载是否中断？），请重新获取") }
        try reader.finish()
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
    func verify(_ staged: URL, recordManifestSHA: Bool = false,
                progress: @escaping (Step) -> Void) throws -> BaseManifest.Release {
        let manifest = try Self.readManifest(staged.appendingPathComponent(Self.manifestName))
        let release = try BaseManifest.release(manifest)
        try verifyMedia(disk: staged.appendingPathComponent(Self.diskName),
                        efi: staged.appendingPathComponent(Self.efiName), against: release, progress: progress)
        if recordManifestSHA {
            try FileOps.writeAtomically(Self.manifestFingerprint(manifest),
                                        to: staged.appendingPathComponent(Self.verifiedManifestSHAName), mode: 0o600)
        }
        return release
    }

    /// Hold `baseLock` only while capturing the installed manifest and taking the APFS clones.
    /// Call without holding the store's base lock. The installer cannot swap the source mid-capture.
    func snapshotInstalledClone() throws -> InstalledClone {
        try store.ensureLayout()
        let directory = try makeStaging()
        do {
            return try store.baseLock.withLock {
                try store.ensureLayout()
                let manifest = try installedManifest()
                let clone = InstalledClone(directory: directory, base: .init(manifest: manifest),
                                           release: try BaseManifest.release(manifest))
                try FileOps.clone(paths.baseDisk, to: clone.disk)
                try FileOps.clone(paths.baseEFI, to: clone.efi)
                return clone
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            if let refusal = error as? DataLayout.Refusal { throw refusal }
            throw InstalledMediaFailure(detail: String(describing: error))
        }
    }

    /// Validate on a background queue after capture and before changing live account files.
    /// Publish only these validated files (or clones of them), using `clone.base` for the target identity.
    func verifyInstalledClone(_ clone: InstalledClone) async throws -> BaseManifest.Release {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                continuation.resume(with: Result { try verifyCloneContents(clone) })
            }
        }
    }

    /// Synchronous account callers keep their error contract. App callers should await verification.
    func verifyInstalledCloneBlocking(_ clone: InstalledClone) throws {
        guard Thread.isMainThread else { _ = try verifyCloneContents(clone); return }
        let failure = OSAllocatedUnfairLock<Error?>(initialState: nil)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { finished.signal() }
            do { _ = try verifyCloneContents(clone) }
            catch { failure.withLock { $0 = error } }
        }
        finished.wait()
        if let error = failure.withLock({ $0 }) { throw error }
    }

    private func verifyCloneContents(_ clone: InstalledClone) throws -> BaseManifest.Release {
        do {
            try verifyMedia(disk: clone.disk, efi: clone.efi, against: clone.release, progress: { _ in })
            return clone.release
        } catch {
            throw InstalledMediaFailure(detail: String(describing: error))
        }
    }

    private func installedManifest() throws -> Data {
        let manifest = try Self.readManifest(paths.baseManifest)
        let fingerprint = paths.baseDir.appendingPathComponent(Self.verifiedManifestSHAName)
        var info = stat()
        let result = lstat(fingerprint.path, &info)
        // Earlier installations carry their checkable media facts only in the manifest.
        if result == 0 || errno != ENOENT {
            guard result == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  (try? Self.readManifest(fingerprint)) == Self.manifestFingerprint(manifest) else {
                throw Failure("运行环境 manifest.json 校验失败（与安装时不符）")
            }
        }
        return manifest
    }

    private static func manifestFingerprint(_ manifest: Data) -> Data {
        let digest = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
        return Data((digest + "\n").utf8)
    }

    private func verifyMedia(disk: URL, efi: URL, against release: BaseManifest.Release,
                             progress: @escaping (Step) -> Void) throws {
        guard Self.isRegularFile(disk), Self.isRegularFile(efi) else {
            throw Failure("运行环境磁盘或 EFI 不是普通文件，无法校验")
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: disk.path)[.size] as? NSNumber)??.uint64Value ?? 0
        guard size == release.diskSize else { throw Failure("运行环境磁盘大小与 manifest 不符（\(size) ≠ \(release.diskSize)）") }
        progress(.verifying(0))
        let diskHash = try sha256(disk) { f in progress(.verifying(f)) }
        guard diskHash == release.diskSHA256 else { throw Failure("运行环境磁盘校验失败（SHA-256 与 manifest 不符），文件可能已损坏") }
        guard try sha256(efi, progress: nil) == release.efiSHA256 else { throw Failure("运行环境 EFI 校验失败（SHA-256 与 manifest 不符）") }
        progress(.verifying(1))
    }

    func sha256(_ url: URL, progress: ((Double) -> Void)? = nil) throws -> String {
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
    /// The cancel flag is checked and the swap done under `lock`, which `cancel()` takes too: a cancel that wins
    /// the lock keeps the old base, one that comes after the swap finds it done (the install then succeeds).
    /// Lock order: baseLock, then lock; `cancel()` takes only lock.
    private func commit(_ staged: URL) throws {
        try store.baseLock.withLock {
            try store.ensureLayout() // may call onLayoutRefusal: not under lock
            lock.lock()
            defer { lock.unlock() }
            if cancelledFlag { throw Failure.cancelled }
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
