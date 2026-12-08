import CryptoKit
import Darwin
import Foundation

public struct ClaudeCacheReceipt: Codable, Equatable, Sendable {
    public let checksum: String
    public let size: Int64

    public init(checksum: String, size: Int64) {
        self.checksum = checksum
        self.size = size
    }

    public var isValid: Bool {
        size > 0 && checksum.utf8.count == 64 && checksum.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0)
        }
    }
}

/// Read-only access through pinned, non-symlink cache directory descriptors. The marker and
/// receipt are deliberately small, while the binary is verified in bounded chunks.
public enum ClaudeCacheVerification {
    public static func verifiedCurrent(in paths: CCHPaths) -> String? {
        withDirectories(in: paths) { cache, versions in
            let markerName = paths.claudeCurrentFile.lastPathComponent
            guard let marker = readSmallFile(markerName, at: cache, max: 256),
                  let text = String(data: marker, encoding: .utf8) else { return nil }
            let version = text.hasSuffix("\n") ? String(text.dropLast()) : text
            return withVersion(version, at: versions) { fd in
                guard let receipt = readReceipt(at: fd), matches(receipt, at: fd), readReceipt(at: fd) == receipt,
                      readSmallFile(markerName, at: cache, max: 256) == marker else { return nil }
                return version
            }
        }
    }

    public static func receipt(for version: String, in paths: CCHPaths) -> ClaudeCacheReceipt? {
        withDirectories(in: paths) { _, versions in
            withVersion(version, at: versions, readReceipt(at:))
        }
    }

    public static func matches(_ receipt: ClaudeCacheReceipt, version: String, in paths: CCHPaths) -> Bool {
        withDirectories(in: paths) { _, versions in
            withVersion(version, at: versions) { matches(receipt, at: $0) }
        } == true
    }

    private static func withDirectories<T>(in paths: CCHPaths, _ work: (Int32, Int32) -> T?) -> T? {
        withItem(paths.root.path, at: AT_FDCWD, type: S_IFDIR) { root, _ in
            withItem(paths.claudeCacheDir.lastPathComponent, at: root, type: S_IFDIR) { cache, _ in
                withItem(paths.claudeVersionsDir.lastPathComponent, at: cache, type: S_IFDIR) { versions, _ in
                    work(cache, versions)
                }
            }
        }
    }

    private static func withVersion<T>(_ version: String, at versions: Int32, _ work: (Int32) -> T?) -> T? {
        guard ClaudeCodePinned.isValidVersion(version) else { return nil }
        return withItem(version, at: versions, type: S_IFDIR) { dir, _ in work(dir) }
    }

    private static func withItem<T>(_ name: String, at parent: Int32, type: mode_t,
                                    _ work: (Int32, stat) -> T?) -> T? {
        var before = stat(), opened = stat(), after = stat()
        guard fstatat(parent, name, &before, AT_SYMLINK_NOFOLLOW) == 0, before.st_mode & S_IFMT == type else { return nil }
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (type == S_IFDIR ? O_DIRECTORY : 0)
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard fstat(fd, &opened) == 0, sameItem(before, opened),
              let result = work(fd, opened),
              fstatat(parent, name, &after, AT_SYMLINK_NOFOLLOW) == 0, sameItem(opened, after) else { return nil }
        if type == S_IFREG {
            guard opened.st_size == after.st_size,
                  opened.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  opened.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  opened.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                  opened.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { return nil }
        }
        return result
    }

    private static func sameItem(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_mode & S_IFMT == rhs.st_mode & S_IFMT && lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
    }

    private static func readSmallFile(_ name: String, at parent: Int32, max: Int) -> Data? {
        withItem(name, at: parent, type: S_IFREG) { fd, st in
            guard (1...Int64(max)).contains(st.st_size) else { return nil }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            guard let data = try? input.read(upToCount: max + 1), data.count == st.st_size else { return nil }
            return data
        }
    }

    private static func readReceipt(at version: Int32) -> ClaudeCacheReceipt? {
        guard let data = readSmallFile("manifest.json", at: version, max: 1024),
              let receipt = try? JSONDecoder().decode(ClaudeCacheReceipt.self, from: data),
              receipt.isValid else { return nil }
        return receipt
    }

    private static func matches(_ receipt: ClaudeCacheReceipt, at version: Int32) -> Bool {
        guard receipt.isValid else { return false }
        let verified: Bool? = withItem("claude", at: version, type: S_IFREG) { fd, st in
            guard st.st_size == receipt.size else { return nil }
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var remaining = receipt.size
            var hasher = SHA256()
            do {
                while let data = try input.read(upToCount: 1 << 20), !data.isEmpty {
                    remaining -= Int64(data.count)
                    guard remaining >= 0 else { return nil }
                    hasher.update(data: data)
                }
            } catch { return nil }
            return remaining == 0 && hasher.finalize().map { String(format: "%02x", $0) }.joined() == receipt.checksum.lowercased()
        }
        return verified == true
    }
}
