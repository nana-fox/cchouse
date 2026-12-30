import CCHCore
import Darwin
import Foundation

/// Directory-relative access keeps store operations on the directory that was checked.
final class PluginDirectory {
    let fd: Int32

    init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    /// Account storage accepts aliases to the configured data root. Resolve that trusted path
    /// once, then use no-follow directory-relative access for everything inside it.
    static func openTrustedRoot(_ url: URL) throws -> PluginDirectory? {
        guard url.isFileURL, let path = realpath(url.path, nil) else {
            if url.isFileURL, errno == ENOENT { return nil }
            throw PluginStoreError.storeUnavailable
        }
        defer { free(path) }
        guard let canonical = String(validatingUTF8: path) else { throw PluginStoreError.storeUnavailable }
        return try openRoot(URL(fileURLWithPath: canonical, isDirectory: true), prepare: false)
    }

    static func openRoot(_ url: URL, prepare: Bool, verifyOwners: Bool = false) throws -> PluginDirectory? {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw PluginStoreError.storeUnavailable }
        func walk() throws -> PluginDirectory? {
            let fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw PluginStoreError.storeUnavailable }
            var directory = PluginDirectory(fd: fd)
            var components = url.path.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
            // Foundation shortens the system paths /private/var and /private/tmp. Walk the real
            // components on disk, allowing only macOS's fixed, root-owned aliases at /.
            if let first = components.first, first == "var" || first == "tmp" {
                var info = Darwin.stat()
                if fstatat(fd, first, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFLNK {
                    let expected = Array("private/\(first)".utf8)
                    var target = [UInt8](repeating: 0, count: expected.count + 1)
                    let count = target.withUnsafeMutableBytes { raw in
                        raw.withMemoryRebound(to: CChar.self) { chars in
                            readlinkat(fd, first, chars.baseAddress, chars.count)
                        }
                    }
                    guard info.st_uid == 0, count == expected.count,
                          target.prefix(expected.count).elementsEqual(expected)
                    else { throw PluginStoreError.storeUnavailable }
                    components.insert("private", at: 0)
                }
            }
            for component in components {
                guard let next = try directory.openDirectory(component) else { return nil }
                if verifyOwners {
                    let info = try PluginFiles.stat(next.fd)
                    let systemSticky = info.st_uid == 0 && info.st_mode & S_ISVTX != 0
                    guard (info.st_uid == 0 || info.st_uid == geteuid()),
                          systemSticky || info.st_mode & 0o022 == 0 else { throw PluginStoreError.storeUnavailable }
                }
                directory = next
            }
            return directory
        }

        let existing = try walk()
        guard prepare else { return existing }
        try DataLayout.prepare(url)
        guard let root = try walk(), existing.map(root.matches) ?? true else {
            throw PluginStoreError.storeUnavailable
        }
        let info = try PluginFiles.stat(root.fd)
        guard info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw PluginStoreError.storeUnavailable
        }
        return root
    }

    func openDirectory(_ name: String, mode: mode_t? = nil) throws -> PluginDirectory? {
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else {
            if errno == ENOENT { return nil }
            throw PluginStoreError.storeUnavailable
        }
        let directory = PluginDirectory(fd: child)
        if let mode {
            let info = try PluginFiles.stat(child)
            guard info.st_uid == geteuid(), info.st_mode & 0o7777 == mode else {
                throw PluginStoreError.storeUnavailable
            }
        }
        return directory
    }

    func ensureDirectory(_ name: String, mode: mode_t) throws -> PluginDirectory {
        if let existing = try openDirectory(name, mode: mode) { return existing }
        if mkdirat(fd, name, mode) != 0 {
            guard errno == EEXIST, let winner = try openDirectory(name, mode: mode) else {
                throw PluginStoreError.storeUnavailable
            }
            return winner
        }
        guard let child = try openDirectory(name), fchmod(child.fd, mode) == 0 else {
            throw PluginStoreError.storeUnavailable
        }
        return child
    }

    func createDirectory(_ name: String) throws -> PluginDirectory {
        guard mkdirat(fd, name, 0o700) == 0, let child = try openDirectory(name),
              fchmod(child.fd, 0o700) == 0 else { throw PluginStoreError.storeUnavailable }
        return child
    }

    func names(limit: Int) throws -> [Data] {
        let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard copy >= 0 else { throw PluginStoreError.storeUnavailable }
        guard let listing = fdopendir(copy) else {
            close(copy)
            throw PluginStoreError.storeUnavailable
        }
        defer { closedir(listing) }
        var result: [Data] = []
        while true {
            errno = 0
            guard let item = readdir(listing) else {
                guard errno == 0 else { throw PluginStoreError.storeUnavailable }
                return result
            }
            let length = Int(item.pointee.d_namlen)
            let bytes = withUnsafeBytes(of: &item.pointee.d_name) { Data($0.prefix(length)) }
            if bytes == Data([46]) || bytes == Data([46, 46]) { continue }
            guard result.count < limit else { throw PluginStoreError.pluginInvalid }
            result.append(bytes)
        }
    }

    func matches(_ other: PluginDirectory) -> Bool {
        guard let a = try? PluginFiles.stat(fd), let b = try? PluginFiles.stat(other.fd) else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    func kernelURL() throws -> URL {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0, let string = String(validatingUTF8: path) else {
            throw PluginStoreError.storeUnavailable
        }
        return URL(fileURLWithPath: string, isDirectory: true)
    }

    func openRegular(_ name: String, flags: Int32 = O_RDONLY, mode: mode_t? = nil) throws -> FileHandle? {
        let fileFD = openat(fd, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileFD >= 0 else {
            if errno == ENOENT { return nil }
            throw PluginStoreError.storeUnavailable
        }
        let file = FileHandle(fileDescriptor: fileFD, closeOnDealloc: true)
        _ = try PluginFiles.verifyRegular(file, mode: mode)
        return file
    }

    func createFile(_ name: String) throws -> FileHandle {
        let fileFD = openat(fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fileFD >= 0 else { throw PluginStoreError.storeUnavailable }
        let file = FileHandle(fileDescriptor: fileFD, closeOnDealloc: true)
        guard fchmod(fileFD, 0o600) == 0 else { throw PluginStoreError.storeUnavailable }
        return file
    }

    /// `inspect` sees the verified descriptor, so metadata it reads belongs to the returned bytes.
    /// If it throws, no bytes are returned.
    func readPrivate(_ name: String, limit: Int, inspect: (Int32) throws -> Void = { _ in }) throws -> Data? {
        guard let file = try openRegular(name, mode: 0o600) else { return nil }
        let info = try PluginFiles.stat(file.fileDescriptor)
        guard info.st_size <= limit else { throw PluginStoreError.storeUnavailable }
        try inspect(file.fileDescriptor)
        let bytes = try file.read(upToCount: limit + 1) ?? Data()
        guard bytes.count == info.st_size else { throw PluginStoreError.storeUnavailable }
        return bytes
    }

    /// `prepare` can attach metadata that becomes visible together with the new contents. If it throws,
    /// the existing file stays and the temporary one is removed.
    func writePrivate(_ data: Data, to name: String, beforeRename: () throws -> Void = {},
                      prepare: (Int32) throws -> Void = { _ in }) throws {
        let temporary = ".\(UUID().uuidString).tmp"
        defer { unlinkat(fd, temporary, 0) }
        let file = try createFile(temporary)
        try file.write(contentsOf: data)
        try prepare(file.fileDescriptor)
        try file.synchronize()
        try file.close()
        try beforeRename()
        guard renameat(fd, temporary, fd, name) == 0, fsync(fd) == 0 else {
            throw PluginStoreError.storeUnavailable
        }
    }
}

enum PluginFiles {
    static func stat(_ fd: Int32) throws -> Darwin.stat {
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0 else { throw PluginStoreError.storeUnavailable }
        return info
    }

    static func verifyRegular(_ file: FileHandle, mode: mode_t? = nil) throws -> Darwin.stat {
        let info = try stat(file.fileDescriptor)
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              mode.map({ info.st_mode & 0o7777 == $0 }) ?? true else { throw PluginStoreError.storeUnavailable }
        return info
    }

    static func requirePlainMetadata(_ fd: Int32) throws {
        // macOS may add its own provenance attribute on creation. The archive has no way to set it.
        let provenance = Array("com.apple.provenance\0".utf8)
        var attributes = [UInt8](repeating: 0, count: provenance.count)
        // Not `&attributes`: Swift 6.2.1 passes a [UInt8] variable's own address to a `char *` (#672).
        let count = attributes.withUnsafeMutableBytes { raw in
            raw.withMemoryRebound(to: CChar.self) { chars in
                flistxattr(fd, chars.baseAddress, chars.count, XATTR_SHOWCOMPRESSION)
            }
        }
        if count < 0, errno != ERANGE { throw PluginStoreError.storeUnavailable }
        guard count == 0 || (count == provenance.count && attributes == provenance)
        else { throw PluginStoreError.pluginInvalid }
        if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            guard acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == -1 else {
                throw PluginStoreError.pluginInvalid
            }
            guard errno == EINVAL else { throw PluginStoreError.storeUnavailable }
        } else if errno != ENOENT {
            throw PluginStoreError.storeUnavailable
        }
    }

    static func readExactly(_ file: FileHandle, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var bytes = Data()
        while bytes.count < count {
            guard let piece = try file.read(upToCount: count - bytes.count), !piece.isEmpty else {
                throw PluginStoreError.pluginInvalid
            }
            bytes.append(piece)
        }
        return bytes
    }
}
