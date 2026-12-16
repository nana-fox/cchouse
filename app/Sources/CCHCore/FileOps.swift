import Darwin
import Foundation

public enum FileOps {
    public struct POSIXError: Error, CustomStringConvertible {
        public let op: String, code: Int32
        public var description: String { "\(op): \(String(cString: strerror(code)))" }
    }

    /// APFS copy-on-write clone (fails if `dst` exists or the volume is not APFS).
    public static func clone(_ src: URL, to dst: URL) throws {
        if clonefile(src.path, dst.path, 0) != 0 { throw POSIXError(op: "clonefile", code: errno) }
    }

    public enum PrivateDirectoryError: Error, Equatable, Sendable {
        case invalidComponent
        case invalidDirectory
        case invalidFile
        case oversized
    }

    /// Flushes directory metadata (e.g. after `rename` or `unlink`) to disk.
    public static func syncDirectory(_ dir: URL) throws {
        let fd = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(op: "open", code: errno) }
        defer { close(fd) }
        if fsync(fd) != 0 { throw POSIXError(op: "fsync", code: errno) }
    }

    /// Atomic replace with the given POSIX mode. The temp file is created with `mode` (never wider, even
    /// briefly), fsync'd, renamed over `url`, and the parent directory is fsync'd.
    public static func writeAtomically(_ data: Data, to url: URL, mode: mode_t = 0o644) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tmp = parent.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UInt32.random(in: 0...UInt32.max)).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw POSIXError(op: "open", code: errno) }
        var failure: POSIXError?
        if fchmod(fd, mode) != 0 { // umask may have narrowed it; never widen beyond `mode`
            failure = POSIXError(op: "fchmod", code: errno)
        }
        if failure == nil {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < raw.count {
                    let n = write(fd, raw.baseAddress! + off, raw.count - off)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { failure = POSIXError(op: "write", code: errno); return }
                    off += n
                }
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = POSIXError(op: "fsync", code: errno) }
        close(fd)
        if failure == nil, rename(tmp.path, url.path) != 0 { failure = POSIXError(op: "rename", code: errno) }
        if let failure {
            unlink(tmp.path)
            throw failure
        }
        try syncDirectory(parent)
    }

    /// Descriptor-pinned directory handle for private stores. Resolves the trusted data root once,
    /// then performs every child directory/file operation relative to verified directory descriptors
    /// with `O_NOFOLLOW`, owner (`geteuid()`), exact mode, link-count, and size checks.
    public final class PrivateDirectory {
        public let fd: Int32

        private init(fd: Int32) { self.fd = fd }
        deinit { close(fd) }

        private static func validateComponent(_ name: String) throws {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
                throw PrivateDirectoryError.invalidComponent
            }
        }

        /// Opens the configured data root (accepting aliases/symlinks to the root itself) and returns
        /// a pinned directory descriptor. Returns `nil` when `create == false` and the root does not exist.
        public static func openTrustedRoot(_ url: URL, create: Bool) throws -> PrivateDirectory? {
            guard url.isFileURL else { throw PrivateDirectoryError.invalidDirectory }
            if create {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            guard let resolved = realpath(url.path, nil) else {
                if !create && errno == ENOENT { return nil }
                throw POSIXError(op: "realpath", code: errno)
            }
            defer { free(resolved) }
            let fd = Darwin.open(resolved, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ELOOP || errno == ENOTDIR { throw PrivateDirectoryError.invalidDirectory }
                throw POSIXError(op: "open", code: errno)
            }
            let dir = PrivateDirectory(fd: fd)
            var st = stat()
            guard fstat(fd, &st) == 0 else { throw POSIXError(op: "fstat", code: errno) }
            guard (st.st_mode & S_IFMT) == S_IFDIR else { throw PrivateDirectoryError.invalidDirectory }
            return dir
        }

        /// Opens an existing direct child directory without following symlinks and validates owner + exact mode.
        public func openDirectory(_ name: String, mode: mode_t = 0o700) throws -> PrivateDirectory? {
            try Self.validateComponent(name)
            let childFD = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if childFD < 0 {
                if errno == ENOENT { return nil }
                if errno == ELOOP || errno == ENOTDIR { throw PrivateDirectoryError.invalidDirectory }
                throw POSIXError(op: "openat", code: errno)
            }
            let child = PrivateDirectory(fd: childFD)
            var st = stat()
            guard fstat(childFD, &st) == 0 else { throw POSIXError(op: "fstat", code: errno) }
            guard (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == geteuid(),
                  (st.st_mode & 0o7777) == mode else {
                throw PrivateDirectoryError.invalidDirectory
            }
            return child
        }

        /// Opens or creates a direct child directory with strict `O_NOFOLLOW`, owner, and mode enforcement.
        public func ensureDirectory(_ name: String, mode: mode_t = 0o700) throws -> PrivateDirectory {
            try Self.validateComponent(name)
            if let existing = try openDirectory(name, mode: mode) { return existing }
            if mkdirat(fd, name, mode) != 0 {
                if errno == EEXIST, let winner = try openDirectory(name, mode: mode) { return winner }
                throw POSIXError(op: "mkdirat", code: errno)
            }
            let childFD = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFD >= 0 else {
                if errno == ELOOP || errno == ENOTDIR { throw PrivateDirectoryError.invalidDirectory }
                throw POSIXError(op: "openat", code: errno)
            }
            let child = PrivateDirectory(fd: childFD)
            var st = stat()
            guard fstat(childFD, &st) == 0 else { throw POSIXError(op: "fstat", code: errno) }
            guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == geteuid() else {
                throw PrivateDirectoryError.invalidDirectory
            }
            guard fchmod(childFD, mode) == 0 else { throw POSIXError(op: "fchmod", code: errno) }
            guard fsync(fd) == 0 else { throw POSIXError(op: "fsync", code: errno) }
            return child
        }

        /// Best-effort Time Machine exclusion on the kernel-verified path of this directory descriptor.
        public func excludeFromBackup() {
            var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &pathBuf) == 0,
                  let path = String(validatingUTF8: pathBuf) else { return }
            var url = URL(fileURLWithPath: path, isDirectory: true)
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? url.setResourceValues(rv)
        }

        /// Opens and reads a regular file directly from its pinned descriptor (no symlink, owner, exact mode,
        /// `st_nlink == 1`, and bounded byte limit). Returns `nil` if the entry does not exist.
        public func readPrivate(_ name: String, limit: Int, mode: mode_t = 0o600) throws -> Data? {
            try Self.validateComponent(name)
            let fileFD = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fileFD < 0 {
                if errno == ENOENT { return nil }
                if errno == ELOOP { throw PrivateDirectoryError.invalidFile }
                throw POSIXError(op: "openat", code: errno)
            }
            defer { close(fileFD) }
            var st = stat()
            guard fstat(fileFD, &st) == 0 else { throw POSIXError(op: "fstat", code: errno) }
            guard (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == geteuid(),
                  st.st_nlink == 1,
                  (st.st_mode & 0o7777) == mode else {
                throw PrivateDirectoryError.invalidFile
            }
            guard st.st_size >= 0, st.st_size <= limit else {
                throw PrivateDirectoryError.oversized
            }
            var data = Data()
            data.reserveCapacity(Int(st.st_size))
            var buf = [UInt8](repeating: 0, count: min(max(Int(st.st_size), 256), 65_536))
            while true {
                let n = buf.withUnsafeMutableBytes { raw in
                    Darwin.read(fileFD, raw.baseAddress!, raw.count)
                }
                if n < 0 && errno == EINTR { continue }
                if n < 0 { throw POSIXError(op: "read", code: errno) }
                if n == 0 { break }
                if data.count + n > limit { throw PrivateDirectoryError.oversized }
                data.append(buf, count: n)
            }
            return data
        }

        /// Atomically writes `data` into a private file relative to this directory descriptor and fsyncs both file and directory.
        public func writePrivate(_ data: Data, to name: String, mode: mode_t = 0o600) throws {
            try Self.validateComponent(name)
            let tmpName = ".\(name).\(getpid()).\(UInt32.random(in: 0...UInt32.max)).tmp"
            let fileFD = openat(fd, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
            guard fileFD >= 0 else { throw POSIXError(op: "openat", code: errno) }
            var failure: POSIXError?
            if fchmod(fileFD, mode) != 0 {
                failure = POSIXError(op: "fchmod", code: errno)
            }
            if failure == nil {
                data.withUnsafeBytes { raw in
                    var off = 0
                    while off < raw.count {
                        let n = Darwin.write(fileFD, raw.baseAddress! + off, raw.count - off)
                        if n < 0 && errno == EINTR { continue }
                        if n <= 0 { failure = POSIXError(op: "write", code: errno); return }
                        off += n
                    }
                }
            }
            if failure == nil, fsync(fileFD) != 0 { failure = POSIXError(op: "fsync", code: errno) }
            close(fileFD)
            if failure == nil, renameat(fd, tmpName, fd, name) != 0 {
                failure = POSIXError(op: "renameat", code: errno)
            }
            if let failure {
                unlinkat(fd, tmpName, 0)
                throw failure
            }
            if fsync(fd) != 0 { throw POSIXError(op: "fsync", code: errno) }
        }

        public func renameEntry(from oldName: String, to newName: String) throws {
            try Self.validateComponent(oldName)
            try Self.validateComponent(newName)
            guard renameat(fd, oldName, fd, newName) == 0 else {
                throw POSIXError(op: "renameat", code: errno)
            }
            guard fsync(fd) == 0 else { throw POSIXError(op: "fsync", code: errno) }
        }

        /// Atomically renames `oldName` to `newName` without overwriting any existing entry
        /// (including case-insensitive aliases on APFS). Throws `POSIXError(code: EEXIST)` if taken.
        public func renameEntryExclusive(from oldName: String, to newName: String) throws {
            try Self.validateComponent(oldName)
            try Self.validateComponent(newName)
            if renameatx_np(fd, oldName, fd, newName, UInt32(RENAME_EXCL)) != 0 {
                let err = errno
                if err == ENOTSUP {
                    var st = stat()
                    if fstatat(fd, newName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                        throw POSIXError(op: "renameatx_np", code: EEXIST)
                    }
                    guard errno == ENOENT else {
                        throw POSIXError(op: "fstatat", code: errno)
                    }
                    guard renameat(fd, oldName, fd, newName) == 0 else {
                        throw POSIXError(op: "renameat", code: errno)
                    }
                } else {
                    throw POSIXError(op: "renameatx_np", code: err)
                }
            }
            guard fsync(fd) == 0 else { throw POSIXError(op: "fsync", code: errno) }
        }

        public func unlinkEntry(_ name: String) throws {
            try Self.validateComponent(name)
            if unlinkat(fd, name, 0) != 0 {
                if errno == ENOENT { return }
                throw POSIXError(op: "unlinkat", code: errno)
            }
            guard fsync(fd) == 0 else { throw POSIXError(op: "fsync", code: errno) }
        }

        public func entries() throws -> [String] {
            let copyFD = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard copyFD >= 0 else { throw POSIXError(op: "openat", code: errno) }
            guard let listing = fdopendir(copyFD) else {
                let err = errno
                close(copyFD)
                throw POSIXError(op: "fdopendir", code: err)
            }
            defer { closedir(listing) }
            var result: [String] = []
            while true {
                errno = 0
                guard let item = readdir(listing) else {
                    guard errno == 0 else { throw POSIXError(op: "readdir", code: errno) }
                    return result
                }
                let length = Int(item.pointee.d_namlen)
                let bytes = withUnsafeBytes(of: &item.pointee.d_name) { Data($0.prefix(length)) }
                if let name = String(data: bytes, encoding: .utf8), name != ".", name != ".." {
                    result.append(name)
                }
            }
        }
    }
}

/// Formatting helpers for the UI.
public enum Fmt {
    /// `rate_*_reset` from guestd: Unix seconds (rendered relative / dated) or free text (shown as is).
    public static func resetLabel(_ raw: String?, now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let secs = Double(raw), secs > 1_000_000_000 else { return raw }
        let at = Date(timeIntervalSince1970: secs)
        let left = Int(at.timeIntervalSince(now))
        if left <= 0 { return "已重置" }
        if left < 3600 { return "\(max(left / 60, 1)) 分钟后重置" }
        if left < 24 * 3600 {
            let hours = left / 3600, minutes = left % 3600 / 60
            return minutes == 0 ? "\(hours) 小时后重置" : "\(hours) 小时 \(minutes) 分后重置"
        }
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: at)
        return String(format: "%d月%d日 %02d:%02d 重置", c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    public static func relative(_ date: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(date)
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        let cal = Calendar.current
        let hm = DateFormatter(); hm.dateFormat = "HH:mm"
        if cal.isDate(date, inSameDayAs: now) { return hm.string(from: date) }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: y) { return "昨天 " + hm.string(from: date) }
        let md = DateFormatter(); md.dateFormat = "M月d日 HH:mm"
        return md.string(from: date)
    }

    /// Bar style matching the design: ≥100 full, ≥80 warn.
    public enum Bar: Equatable { case normal, warn, full }
    public static func bar(_ pct: Double) -> Bar { pct >= 100 ? .full : (pct >= 80 ? .warn : .normal) }
}
