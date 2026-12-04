import CCHCore
import CryptoKit
import Darwin
import Foundation

/// A content-addressed, App-owned store. Existing versions may be mounted by running VMs.
struct GuestBinStore: GuestBinProviding {
    enum Failure: Error, CustomStringConvertible, Equatable {
        case invalidManifest
        case invalidDirectory
        case invalidFile(String)
        case checksumMismatch(String)

        var description: String {
            switch self {
            case .invalidManifest: return "应用内置的访客程序缺少有效的校验清单"
            case .invalidDirectory: return "访客程序目录缺失、权限不符或包含额外文件"
            case .invalidFile(let name): return "访客程序文件无效：\(name)"
            case .checksumMismatch(let name): return "访客程序校验失败：\(name)"
            }
        }
    }

    let paths: CCHPaths
    let resources: URL
    let checksums: [String: String]
    private static let layoutLock = NSLock()

    static func bundled(in paths: CCHPaths, bundle: Bundle = .main) throws -> Self? {
        let manifest = bundle.object(forInfoDictionaryKey: "CCHGuestBinChecksums")
        guard let resources = bundle.resourceURL?.appendingPathComponent("guest", isDirectory: true) else {
            if manifest == nil { return nil }
            throw Failure.invalidDirectory
        }
        if manifest == nil, !exists(resources) { return nil } // SwiftPM development and tests.
        guard let checksums = manifest as? [String: String] else { throw Failure.invalidManifest }
        return Self(paths: paths, resources: resources, checksums: checksums)
    }

    func prepareGuestBin() throws -> URL {
        guard !checksums.isEmpty, checksums.allSatisfy({ name, checksum in
            name.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._-]{0,254}/#) != nil &&
                checksum.wholeMatch(of: #/[a-fA-F0-9]{64}/#) != nil
        }) else { throw Failure.invalidManifest }
        // APFS may be case-insensitive. Two manifest keys must never refer to the same file.
        guard Set(checksums.keys.map { $0.lowercased() }).count == checksums.count else { throw Failure.invalidManifest }
        let entries = checksums.sorted { $0.key < $1.key }.map { ($0.key, $0.value.lowercased()) }
        let manifest = entries.map { "\($0.0) \($0.1)\n" }.joined()
        let version = Self.digest(Data(manifest.utf8))
        let (source, _) = try Self.openDirectory(resources)
        defer { close(source) }
        let files = try entries.map { name, checksum in
            (name: name, checksum: checksum, bytes: try Self.readVerified(name, in: source, checksum: checksum))
        }

        try Self.layoutLock.withLock { try DataLayout.prepare(paths.root) }
        let root = paths.guestBinDir
        if mkdir(root.path, 0o700) != 0, errno != EEXIST { throw Failure.invalidDirectory }
        let (rootFD, _) = try Self.openDirectory(root, allowedModes: [0o700])
        defer { close(rootFD) }
        let destination = root.appendingPathComponent(version, isDirectory: true)
        if !Self.exists(destination) {
            let staging = root.appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
            guard mkdir(staging.path, 0o755) == 0 else { throw Failure.invalidDirectory }
            defer { try? FileManager.default.removeItem(at: staging) }
            // Guest users (`claude`) traverse the read-only virtiofs mount under `/mnt/cchbin`.
            guard chmod(staging.path, 0o755) == 0 else { throw Failure.invalidDirectory }
            for file in files {
                try FileOps.writeAtomically(file.bytes, to: staging.appendingPathComponent(file.name), mode: 0o755)
            }
            // Another caller may have published the same version. Both verify the winner below.
            if renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) != 0, errno != EEXIST {
                throw Failure.invalidDirectory
            }
        }

        let (target, targetMode) = try Self.openDirectory(destination, allowedModes: [0o755, 0o700])
        defer { close(target) }
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        guard Set(names) == Set(checksums.keys) else { throw Failure.invalidDirectory }
        for file in files {
            _ = try Self.readVerified(file.name, in: target, checksum: file.checksum, cachedSize: file.bytes.count)
        }
        // Only expose a legacy private cache directory after every filename and SHA-256 passes.
        if targetMode == 0o700 {
            var info = stat()
            guard fchmod(target, 0o755) == 0, fstat(target, &info) == 0,
                  info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o755 else {
                throw Failure.invalidDirectory
            }
        }
        return destination
    }

    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || errno != ENOENT
    }

    private static func openDirectory(_ url: URL, allowedModes: Set<mode_t>? = nil) throws -> (fd: Int32, mode: mode_t) {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidDirectory }
        var info = stat()
        if let allowedModes {
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
                  allowedModes.contains(info.st_mode & 0o7777) else {
                close(fd)
                throw Failure.invalidDirectory
            }
        }
        return (fd, info.st_mode & 0o7777)
    }

    private static func readVerified(_ name: String, in directory: Int32, checksum: String,
                                     cachedSize: Int? = nil) throws -> Data {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidFile(name) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Failure.invalidFile(name)
        }
        let data: Data
        if let cachedSize {
            guard info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o755 else { throw Failure.invalidFile(name) }
            guard info.st_size == cachedSize else { throw Failure.checksumMismatch(name) }
            data = try file.read(upToCount: cachedSize + 1) ?? Data()
        } else {
            data = try file.readToEnd() ?? Data()
        }
        guard digest(data) == checksum else { throw Failure.checksumMismatch(name) }
        return data
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
