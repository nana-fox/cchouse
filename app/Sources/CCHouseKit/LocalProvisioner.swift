import CCHCore
import CryptoKit
import Darwin
import Foundation
import Virtualization

struct LocalProvisioner: LocalProvisionerProtocol {
    static let targetDiskSize: UInt64 = 12 << 30
    let paths: CCHPaths
    let manifest: RuntimeManifest
    let guestFilesDir: URL
    let beforeVMStart: (@Sendable () async throws -> Void)?

    init(paths: CCHPaths, manifest: RuntimeManifest, guestFilesDir: URL,
         beforeVMStart: (@Sendable () async throws -> Void)? = nil) {
        self.paths = paths
        self.manifest = manifest
        self.guestFilesDir = guestFilesDir
        self.beforeVMStart = beforeVMStart
    }

    /// The signed app will place guest-files alongside the manifest and package index.
    init(paths: CCHPaths, manifest: RuntimeManifest, bundle: Bundle = .main,
         beforeVMStart: (@Sendable () async throws -> Void)? = nil) throws {
        guard let files = bundle.resourceURL?.appendingPathComponent("guest-files", isDirectory: true) else {
            throw ProvisioningError.invalidComponents
        }
        self.init(paths: paths, manifest: manifest, guestFilesDir: files, beforeVMStart: beforeVMStart)
    }

    func provision(
        _ components: PreparedSystemComponents,
        stagingDir: URL,
        guestBinDir: URL,
        progress: @escaping @Sendable (ProvisioningProgress) -> Void
    ) async throws -> ProvisioningResult {
        try Task.checkCancellation()
        try manifest.validate()
        guard paths.isBaseStagingDirectory(stagingDir) else { throw ProvisioningError.invalidStaging }
        if let refusal = DataLayout.check(paths.root) { throw refusal }
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])

        let scratch = stagingDir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let fm = FileManager.default
        progress(.init(stage: .extractingImage, fractionCompleted: 0))
        let archive = scratch.appendingPathComponent("debian.tar.xz")
        try Self.stage(components.debianImage, at: archive, size: manifest.debianImage.sizeBytes,
                       sha256: manifest.debianImage.sha256)
        let disk = try await Self.extractImage(archive, in: scratch)
        try fm.removeItem(at: archive)
        progress(.init(stage: .extractingImage, fractionCompleted: 0.3))

        progress(.init(stage: .creatingSeed, fractionCompleted: 0.3))
        let repo = scratch.appendingPathComponent("cchdeb", isDirectory: true)
        // The staging parent is 0700 on the host. APT's _apt user can read the exposed subset.
        try fm.createDirectory(at: repo, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        guard components.debPackages.count == manifest.debPackages.count else { throw ProvisioningError.invalidComponents }
        try Self.stage(components.packagesIndex, at: repo.appendingPathComponent("Packages.gz"),
                       sha256: manifest.packagesIndex.sha256, mode: 0o644)
        for package in manifest.debPackages {
            guard let source = components.debPackages[package.filename] else { throw ProvisioningError.invalidComponents }
            try Self.stage(source, at: repo.appendingPathComponent(package.filename), size: package.sizeBytes,
                           sha256: package.sha256, mode: 0o644)
        }
        let bootFiles = try LinuxBootFiles.extract(from: disk, to: scratch)
        let efi = scratch.appendingPathComponent("efi.nvram")
        _ = try VZEFIVariableStore(creatingVariableStoreAt: efi)
        let seed = try await createSeed(in: scratch, guestBinDir: guestBinDir)
        try Task.checkCancellation()
        if let beforeVMStart { try await beforeVMStart() }

        progress(.init(stage: .installingPackages, fractionCompleted: 0.45))
        // An unconfirmed stop keeps the whole staging directory claimed; see `MediaOccupancy`.
        try BaseSetup.requireProvisioningMediaFree(paths)
        let vm = await ProvisioningVM()
        let result = try await vm.run(disk: disk, seed: seed, repository: repo, bootFiles: bootFiles,
                                      media: [stagingDir]) { step in
            switch step {
            case "packages": progress(.init(stage: .installingPackages, fractionCompleted: 0.5))
            case "apt-install-start": progress(.init(stage: .installingPackages, fractionCompleted: 0.6))
            case "apt-install-end": progress(.init(stage: .installingPackages, fractionCompleted: 0.8))
            case "fstrim-end": progress(.init(stage: .shuttingDown, fractionCompleted: 0.9))
            default: break
            }
        }
        guard result.succeeded else { return result }
        try Task.checkCancellation()
        progress(.init(stage: .verifying, fractionCompleted: 0.92))

        let diskHash = try ProvisioningMedia.sha256(disk)
        let efiHash = try ProvisioningMedia.sha256(efi)
        try Task.checkCancellation()
        let data = try BaseManifest(version: manifest.manifestVersion, diskID: manifest.diskID,
                                    diskSHA256: diskHash, diskSize: Self.targetDiskSize, efiSHA256: efiHash).encoded()
        try fm.moveItem(at: disk, to: stagingDir.appendingPathComponent(BaseManifest.diskName))
        try fm.moveItem(at: efi, to: stagingDir.appendingPathComponent(BaseManifest.efiName))
        try fm.removeItem(at: scratch)
        try FileOps.writeAtomically(data, to: stagingDir.appendingPathComponent(BaseManifest.manifestName))
        try Task.checkCancellation()
        progress(.init(stage: .shuttingDown, fractionCompleted: 1))
        return result
    }

    static func extractImage(_ archive: URL, in directory: URL) async throws -> URL {
        let listing = directory.appendingPathComponent("tar-listing")
        try await run("/usr/bin/tar", ["-tvf", archive.path, "--numeric-owner"], output: listing)
        let metadata = try ProvisioningMedia.fingerprint(listing)
        guard metadata.size <= 1024 else { throw ProvisioningError.invalidArchive }
        let contents = try String(contentsOf: listing, encoding: .utf8)
        let size = try validateArchiveListing(contents)
        try FileManager.default.removeItem(at: listing)
        let disk = directory.appendingPathComponent("disk.raw")
        var existing = stat()
        guard lstat(disk.path, &existing) != 0, errno == ENOENT else { throw ProvisioningError.invalidArchive }
        try await run("/usr/bin/tar", ["-xf", archive.path, "-C", directory.path,
                                       "--no-same-owner", "--no-same-permissions"])
        let fd = open(disk.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ProvisioningError.invalidArchive }
        defer { close(fd) }
        let extracted = try ProvisioningMedia.fingerprint(fd)
        guard extracted.size == size else { throw ProvisioningError.invalidArchive }
        guard fchmod(fd, 0o600) == 0, ftruncate(fd, off_t(targetDiskSize)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return disk
    }

    static func validateArchiveListing(_ contents: String) throws -> UInt64 {
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 2, lines[1].isEmpty else { throw ProvisioningError.invalidArchive }
        // bsdtar -tv with LC_ALL=C and --numeric-owner emits eight columns before the member name.
        let columns = lines[0].split(maxSplits: 8, whereSeparator: \.isWhitespace)
        guard columns.count == 9, columns[0].first == "-", columns[8] == "disk.raw",
              let size = UInt64(columns[4]), size > 0, size <= targetDiskSize else {
            throw ProvisioningError.invalidArchive
        }
        return size
    }

    private func createSeed(in scratch: URL, guestBinDir: URL) async throws -> URL {
        let fm = FileManager.default
        let seed = scratch.appendingPathComponent("seed", isDirectory: true)
        let files = seed.appendingPathComponent("files", isDirectory: true)
        let bin = seed.appendingPathComponent("bin", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: bin, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let required = [
            "autologin.conf", "bash_profile", "cch-chromium", "cch-guestd.service", "cch-netmode",
            "cch-desktop-client", "cch-desktop-memory.conf", "cch-desktop-mimeapps.list",
            "cch-desktop-package", "cch-desktop-portals.conf", "cch-desktop-session-probe", "cch-desktop-shutdown",
            "cch-desktop-shutdown.service", "cch-desktop.desktop", "cch-ime-bridge", "cch-logind.conf",
            "cch-normal-boot", "cch-normal-boot.conf", "cch-policy-rc-placeholder", "cch-session-slice.conf",
            "cch-portal-gtk.conf", "cch-x-session",
            "cch-netmode.service", "cch-packages", "cch-provision.sh", "cch-resize-watch", "cch-set-display-scale",
            "cch-ssh-hostkeys.service", "cch-statusline", "claude", "claude-settings.json", "grub-99-cch.cfg",
            "modules-cch.conf", "netplan-90-cch.yaml", "openbox-autostart", "openbox-rc.xml", "profile-cch.sh",
            "sshd-cch.conf", "sysctl-90-cch.conf",
        ]
        for name in required {
            try Self.copy(guestFilesDir.appendingPathComponent(name), to: files.appendingPathComponent(name))
        }
        try Self.copy(guestFilesDir.appendingPathComponent("cch-guestd-launch"),
                      to: files.appendingPathComponent("cch-guestd-launch"), optional: true)
        for name in ["cch-guestd", "cch-open-url"] {
            try Self.copy(guestBinDir.appendingPathComponent(name), to: bin.appendingPathComponent(name), optional: true)
        }
        try Data((manifest.claudeCode.version + "\n").utf8).write(to: files.appendingPathComponent("claude-code-version"))
        try Data("0\n".utf8).write(to: files.appendingPathComponent("bake-claude"))
        try Data().write(to: files.appendingPathComponent("offline-provision"))
        try Data("instance-id: cch-\(UUID().uuidString)\nlocal-hostname: cch\n".utf8)
            .write(to: seed.appendingPathComponent("meta-data"))
        try Data(Self.userData.utf8).write(to: seed.appendingPathComponent("user-data"))
        let iso = scratch.appendingPathComponent("seed.iso")
        try await Self.run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-o", iso.path, "-iso", "-joliet",
                                               "-default-volume-name", "cidata", seed.path])
        return iso
    }

    private static let userData = #"""
    #cloud-config
    users:
      - name: claude
        gecos: Claude
        groups: [sudo, video, input, audio]
        shell: /bin/bash
        sudo: "ALL=(ALL) NOPASSWD:ALL"
        lock_passwd: true
    ssh_pwauth: false
    disable_root: true
    package_update: false
    package_upgrade: false
    runcmd:
      - |
        set +e
        seed=$(blkid -t TYPE=iso9660 -o device | head -n1)
        mkdir -p /mnt/s0 && mount -o ro "$seed" /mnt/s0 && bash /mnt/s0/files/cch-provision.sh
        rc=$?
        umount /mnt/s0 2>/dev/null || true
        printf '\nCCH-SCRIPT-EXIT %s\n' "$rc" > /dev/hvc0
        exit "$rc"
    power_state: {mode: poweroff, delay: now, condition: true}
    """# + "\n"

    private static func run(_ executable: String, _ arguments: [String], output: URL? = nil) async throws {
        try Task.checkCancellation()
        let null = open("/dev/null", O_RDWR | O_CLOEXEC)
        guard null >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(null) }
        let stdoutFD: Int32
        if let output {
            stdoutFD = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard stdoutFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            stdoutFD = null
        }
        defer { if stdoutFD != null { close(stdoutFD) } }
        func check(_ result: Int32) throws {
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_adddup2(&actions, null, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, null, STDERR_FILENO))
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        func cStrings(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] {
            strings.map { value in value.withCString { strdup($0) } } + [nil]
        }
        var argv = cStrings([executable] + arguments)
        var envp = cStrings(["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C", "TZ=UTC"])
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        guard argv.dropLast().allSatisfy({ $0 != nil }), envp.dropLast().allSatisfy({ $0 != nil }) else {
            throw POSIXError(.ENOMEM)
        }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp))
        var status: Int32 = 0
        do {
            while true {
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid { break }
                if waited < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECHILD)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            // Kill the entire command group and reap its leader before handing back staging.
            if error is CancellationError {
                kill(-pid, SIGKILL)
                while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            }
            throw error
        }
        try Task.checkCancellation()
        guard status == 0 else {
            let signal = status & 0x7f
            throw ProvisioningError.commandFailed(URL(fileURLWithPath: executable).lastPathComponent,
                                                  signal == 0 ? status >> 8 : -signal)
        }
    }

    static func stage(_ source: URL, at destination: URL, size: UInt64? = nil,
                              sha256: String, mode: mode_t = 0o600) throws {
        try copy(source, to: destination, mode: mode)
        guard try size == nil || ProvisioningMedia.fingerprint(destination).size == size,
              try ProvisioningMedia.sha256(destination) == sha256 else { throw ProvisioningError.invalidComponents }
    }

    private static func copy(_ source: URL, to destination: URL, optional: Bool = false, mode: mode_t = 0o600) throws {
        try Task.checkCancellation()
        let sourceFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if sourceFD < 0, errno == ENOENT, optional { return }
        guard sourceFD >= 0 else { throw ProvisioningError.invalidComponents }
        let input = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: true)
        defer { try? input.close() }
        _ = try ProvisioningMedia.fingerprint(sourceFD)
        if fclonefileat(sourceFD, AT_FDCWD, destination.path, UInt32(CLONE_NOOWNERCOPY)) == 0 {
            let fd = open(destination.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw ProvisioningError.invalidComponents }
            defer { close(fd) }
            guard fchmod(fd, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        while let chunk = try autoreleasepool(invoking: { try input.read(upToCount: 1 << 20) }), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
        }
    }
}

extension CCHPaths {
    /// Lexical checks only, plus `realpath` on what exists: Foundation's `standardizedFileURL` and
    /// `resolvingSymlinksInPath()` rewrite `/private/tmp` to `/tmp` only once a path exists, so their answer
    /// flipped after the staging directory was created (#131). The parent must be spelled as `runDir` or as
    /// its real path (`contentsOfDirectory` returns `/private/tmp/…` even for a `/tmp/…` root).
    func isBaseStagingDirectory(_ directory: URL) -> Bool {
        let parent = directory.deletingLastPathComponent()
        let name = directory.lastPathComponent
        guard !directory.pathComponents.contains(where: { $0 == "." || $0 == ".." }),
              name.hasPrefix(BaseManifest.stagingPrefix),
              UUID(uuidString: String(name.dropFirst(BaseManifest.stagingPrefix.count))) != nil,
              let realRoot = Self.realPath(root) else { return false }
        let realRun = realRoot + "/run"
        var status = stat()
        let missing = lstat(directory.path, &status) != 0
        guard missing ? errno == ENOENT : status.st_mode & S_IFMT == S_IFDIR else { return false }
        return (parent.path == runDir.path || parent.path == realRun)
            && Self.realPath(directory) == realRun + "/" + name
    }

    /// `realpath` of the deepest existing ancestor with the missing tail appended, or nil when a component
    /// can't be walked: each skipped one must be absent (`ENOENT`), not a dangling symlink, a file in the
    /// way (`ENOTDIR`) or unsearchable (`EACCES`). Callers reject `.`/`..`.
    private static func realPath(_ url: URL) -> String? {
        var tail: [String] = []
        var current = url.path
        while true {
            if let resolved = realpath(current, nil) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + tail.reversed()).joined(separator: "/")
                    .replacingOccurrences(of: "//", with: "/")
            }
            var status = stat()
            guard lstat(current, &status) != 0, errno == ENOENT else { return nil }
            let next = (current as NSString).deletingLastPathComponent
            guard next != current else { return nil }
            tail.append((current as NSString).lastPathComponent)
            current = next
        }
    }
}

/// A SHA-256 verified file is tied to its device, inode, size and nanosecond mtime/ctime.
/// The fingerprint allows the caller to recheck the same bytes without hashing under a lock.
enum ProvisioningMedia {
    struct Fingerprint: Equatable {
        let device: dev_t
        let inode: ino_t
        let links: nlink_t
        let size: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    private static func fingerprint(_ status: stat) throws -> Fingerprint {
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0 else {
            throw ProvisioningError.invalidComponents
        }
        return .init(device: status.st_dev, inode: status.st_ino, links: status.st_nlink, size: UInt64(status.st_size),
                     modifiedSeconds: status.st_mtimespec.tv_sec, modifiedNanoseconds: status.st_mtimespec.tv_nsec,
                     changedSeconds: status.st_ctimespec.tv_sec, changedNanoseconds: status.st_ctimespec.tv_nsec)
    }

    static func fingerprint(_ url: URL) throws -> Fingerprint {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { throw ProvisioningError.invalidComponents }
        return try fingerprint(status)
    }

    static func fingerprint(_ fd: Int32) throws -> Fingerprint {
        var status = stat()
        guard fstat(fd, &status) == 0 else { throw ProvisioningError.invalidComponents }
        return try fingerprint(status)
    }

    static func sha256(_ url: URL, isCancelled: () -> Bool = { Task.isCancelled }) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ProvisioningError.invalidComponents }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let before = try fingerprint(fd)
        var hasher = SHA256()
        while true {
            if isCancelled() { throw CancellationError() }
            guard let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 8 << 20) }),
                  !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        guard try before == fingerprint(fd), try before == fingerprint(url) else {
            throw ProvisioningError.invalidComponents
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
