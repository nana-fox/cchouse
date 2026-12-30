import CCHCore
import CryptoKit
import Darwin
import Foundation
import os

struct PluginArtifactStore: Sendable {
    let paths: CCHPaths
    private let keys: [Curve25519.Signing.PublicKey]
    private let https: PluginHTTPS
    private let now: @Sendable () -> Date
    private let downloadRetryDelays: [Duration]
    private static let layoutLock = NSLock()

    init(paths: CCHPaths, keys: [Curve25519.Signing.PublicKey] = PluginIndex.officialKeys,
         https: PluginHTTPS = PluginHTTPS(), now: @escaping @Sendable () -> Date = { Date() },
         downloadRetryDelays: [Duration] = TransientNetworkRetry.defaultDelays) {
        self.paths = paths
        self.keys = keys
        self.https = https
        self.now = now
        self.downloadRetryDelays = downloadRetryDelays
    }

    struct ShareRoot {
        let url: URL
        private let directory: PluginDirectory

        fileprivate init(_ directory: PluginDirectory) throws {
            self.directory = directory
            url = try directory.kernelURL()
        }

        func isStillInPlace(in paths: CCHPaths) -> Bool {
            guard let found = try? PluginArtifactStore.openShare(in: paths),
                  let canonical = try? PluginDirectory.openRoot(url, prepare: false) else { return false }
            return directory.matches(found) && directory.matches(canonical)
        }
    }

    static func prepareShare(in paths: CCHPaths) throws -> ShareRoot {
        let plugins = try preparePlugins(in: paths)
        let directory = try plugins.ensureDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755)
        try PluginFiles.requirePlainMetadata(directory.fd)
        let share = try ShareRoot(directory)
        guard share.isStillInPlace(in: paths) else { throw PluginStoreError.storeUnavailable }
        return share
    }

    private static func openShare(in paths: CCHPaths) throws -> PluginDirectory? {
        guard let root = try PluginDirectory.openRoot(paths.root, prepare: false),
              let plugins = try root.openDirectory(paths.pluginsDir.lastPathComponent, mode: 0o700),
              let share = try plugins.openDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755)
        else { return nil }
        try PluginFiles.requirePlainMetadata(share.fd)
        return share
    }

    private static func preparePlugins(in paths: CCHPaths) throws -> PluginDirectory {
        try layoutLock.withLock {
            guard let root = try PluginDirectory.openRoot(paths.root, prepare: true)
            else { throw PluginStoreError.storeUnavailable }
            let plugins = try root.ensureDirectory(paths.pluginsDir.lastPathComponent, mode: 0o700)
            try PluginFiles.requirePlainMetadata(plugins.fd)
            return plugins
        }
    }

    var hasTestProtocol: Bool { https.testProtocol != nil }

    func isExpired(_ index: PluginIndex) -> Bool {
        now() > index.expiresAt
    }

    func fetchOfficialIndex() async throws -> PluginIndex {
        do {
            let v2 = try await https.index(url: PluginIndex.officialV2URL)
            return try await acceptSignedIndex(v2)
        } catch let error as PluginStoreError where error == .indexRollback || error == .indexStateCorrupt || error == .indexExpired {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let v2Error {
            let v1 = try await https.index(url: PluginIndex.officialURL)
            do {
                return try await acceptSignedIndex(v1)
            } catch PluginStoreError.indexRollback {
                if let candidate = try? PluginIndex.verify(v1, keys: keys, now: now()),
                   candidate.version == 1,
                   let previous = try? await withLibraryLock({ try indexState(in: $0) }),
                   previous.effectiveIndexVersion == 2,
                   candidate.serial == previous.serial {
                    throw v2Error
                }
                throw PluginStoreError.indexRollback
            }
        }
    }

    func acceptedIndex() throws -> PluginIndex {
        guard let root = try PluginDirectory.openRoot(paths.root, prepare: false),
              let plugins = try root.openDirectory(paths.pluginsDir.lastPathComponent, mode: 0o700),
              let state = try indexState(in: plugins),
              let data = try plugins.readPrivate(paths.pluginIndexFile.lastPathComponent, limit: PluginIndex.maxBytes)
        else { throw PluginStoreError.storeUnavailable }
        let index = try PluginIndex.verify(data, keys: keys, now: now())
        guard state.matches(index) else { throw PluginStoreError.indexStateCorrupt }
        return index
    }

    func acceptSignedIndex(_ data: Data) async throws -> PluginIndex {
        let index = try PluginIndex.verify(data, keys: keys, now: now())
        return try await withLibraryLock { directory in
            let previous = try indexState(in: directory)
            if let previous, !previous.canAccept(index) {
                throw PluginStoreError.indexRollback
            }
            let commitTime = now()
            guard commitTime >= index.issued.addingTimeInterval(-300) else { throw PluginStoreError.pluginInvalid }
            guard commitTime <= index.expiresAt else { throw PluginStoreError.indexExpired }
            if previous?.matches(index) != true {
                try directory.writePrivate(JSONEncoder().encode(PluginIndexState(index)),
                                           to: paths.pluginIndexStateFile.lastPathComponent)
                try directory.writePrivate(data, to: paths.pluginIndexFile.lastPathComponent)
            } else if (try? directory.openRegular(paths.pluginIndexFile.lastPathComponent, mode: 0o600)) == nil {
                try directory.writePrivate(data, to: paths.pluginIndexFile.lastPathComponent)
            }
            return index
        }
    }

    func prefetchIcons(for index: PluginIndex, iconStore: PluginIcon = .shared) async {
        for entry in index.plugins {
            guard !Task.isCancelled else { return }
            guard let icon = entry.icon else { continue }
            _ = await iconStore.prefetch(icon, category: .plugin, in: paths, https: https)
        }
    }

    func installOfficial(id: String, from index: PluginIndex, appVersion: String) async throws -> PluginLibrary.Entry {
        try await withLibraryLock { directory in
            let entry = try authorizedEntry(id, from: index, appVersion: appVersion, in: directory)
            var library = try readLibrary(in: directory)
            try requireNewID(entry.id, in: library)
            let item = try await publishOfficial(entry, from: index, in: directory)
            library.plugins.append(item)
            try writeLibrary(library, in: directory)
            return item
        }
    }

    func stageOfficialUpdate(replacing installed: PluginLibrary.Entry, from index: PluginIndex, appVersion: String,
                             lease: LibraryLease, confirmed: LocalReplacement? = nil) async throws -> PluginLibrary.Entry {
        if let confirmed, confirmed.installed != installed { throw PluginStoreError.indexUpdated }
        let entry = try authorizedEntry(installed.id, from: index, appVersion: appVersion, in: lease.directory)
        if let confirmed {
            guard LocalReplacement(installed, entry, appVersion: appVersion) == confirmed else {
                throw PluginStoreError.indexUpdated
            }
        } else if !entry.canUpdate(installed, appVersion: appVersion) {
            throw PluginStoreError.alreadyInstalled
        }
        defer { withExtendedLifetime(lease) {} }
        return try await publishOfficial(entry, from: index, in: lease.directory)
    }

    private func authorizedEntry(_ id: String, from index: PluginIndex, appVersion: String,
                                 in directory: PluginDirectory) throws -> PluginIndex.Entry {
        guard try indexState(in: directory)?.matches(index) == true else { throw PluginStoreError.indexUpdated }
        try checkExpiry(index)
        guard let entry = index.plugins.first(where: { $0.id == id }) else { throw PluginStoreError.pluginNotFound }
        guard entry.isInstallable(appVersion: appVersion) else { throw PluginStoreError.appUpdateRequired }
        return entry
    }

    private func publishOfficial(_ entry: PluginIndex.Entry, from index: PluginIndex,
                                 in directory: PluginDirectory) async throws -> PluginLibrary.Entry {
        let part = try directory.ensureDirectory(paths.pluginPartDir.lastPathComponent, mode: 0o700)
        let partial = "\(entry.sha256).part"
        let verified = "\(entry.sha256).verify-\(UUID().uuidString)"
        try await download(entry, directory: part, name: partial)
        try Task.checkCancellation()
        guard renameatx_np(part.fd, partial, part.fd, verified, UInt32(RENAME_EXCL)) == 0
        else { throw PluginStoreError.storeUnavailable }
        defer { unlinkat(part.fd, verified, 0) }

        do {
            guard let archive = try part.openRegular(verified, mode: 0o600) else {
                throw PluginStoreError.storeUnavailable
            }
            let candidate = try stage(archive, in: part, expected: entry)
            defer { try? PluginArtifactTree.discardStaging(candidate.name, in: part) }
            return try publish(candidate, part: part, directory: directory, source: .official,
                               authorization: { try checkExpiry(index) })
        } catch PluginStoreError.indexExpired {
            // A successfully downloaded archive is still reusable by a fresh index.
            guard renameatx_np(part.fd, verified, part.fd, partial, UInt32(RENAME_EXCL)) == 0
            else { throw PluginStoreError.storeUnavailable }
            throw PluginStoreError.indexExpired
        }
    }

    func addLocal(_ url: URL) async throws -> PluginLibrary.Entry {
        try await withLibraryLock { directory in try addLocal(url, in: directory) }
    }

    func addLocal(_ url: URL, lease: LibraryLease) async throws -> PluginLibrary.Entry {
        defer { withExtendedLifetime(lease) {} }
        return try addLocal(url, in: lease.directory)
    }

    private func addLocal(_ url: URL, in directory: PluginDirectory) throws -> PluginLibrary.Entry {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw PluginStoreError.pluginInvalid }
        var library = try readLibrary(in: directory)
        let part = try directory.ensureDirectory(paths.pluginPartDir.lastPathComponent, mode: 0o700)
        let verified = "local.verify-\(UUID().uuidString)"
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PluginStoreError.pluginInvalid }
        let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let info = try PluginFiles.verifyRegular(source)
        guard (1...Int64(PluginIndex.maxArchiveBytes)).contains(info.st_size) else {
            throw PluginStoreError.pluginInvalid
        }

        let copy = try part.createFile(verified)
        defer { unlinkat(part.fd, verified, 0) }
        try Self.copyLocalArchive(source, into: copy, size: Int(info.st_size))
        try copy.close()
        guard let archive = try part.openRegular(verified, mode: 0o600) else {
            throw PluginStoreError.storeUnavailable
        }
        let candidate = try stage(archive, in: part, expected: nil)
        defer { try? PluginArtifactTree.discardStaging(candidate.name, in: part) }
        try requireNewID(candidate.tree.manifest.id, in: library)
        let item = try publish(candidate, part: part, directory: directory, source: .local, authorization: {})
        library.plugins.append(item)
        try writeLibrary(library, in: directory)
        return item
    }

    func library() async throws -> PluginLibrary {
        try await withLibraryLock { try readLibrary(in: $0) }
    }

    func readLibrary(in directory: PluginDirectory) throws -> PluginLibrary {
        do {
            guard let data = try directory.readPrivate(paths.pluginLibraryFile.lastPathComponent,
                                                       limit: PluginLibrary.maxBytes)
            else { return PluginLibrary() }
            return try PluginJSON.decode(PluginLibrary.self, from: data, limit: PluginLibrary.maxBytes)
        } catch { throw PluginStoreError.settingsUnreadable }
    }

    #if DEBUG
    var writeLibraryForTesting: (@Sendable (PluginLibrary, PluginDirectory) throws -> Void)?
    #endif

    func writeLibrary(_ library: PluginLibrary, in directory: PluginDirectory) throws {
        #if DEBUG
        if let writeLibraryForTesting { return try writeLibraryForTesting(library, directory) }
        #endif
        let data = try JSONEncoder().encode(library)
        guard data.count <= PluginLibrary.maxBytes else { throw PluginStoreError.storeUnavailable }
        try directory.writePrivate(data, to: paths.pluginLibraryFile.lastPathComponent)
    }

    private func indexState(in directory: PluginDirectory) throws -> PluginIndexState? {
        do {
            guard let data = try directory.readPrivate(paths.pluginIndexStateFile.lastPathComponent, limit: 1024)
            else { return nil }
            return try PluginJSON.decode(PluginIndexState.self, from: data, limit: 1024)
        } catch { throw PluginStoreError.indexStateCorrupt }
    }

    private func checkExpiry(_ index: PluginIndex) throws {
        guard now() <= index.expiresAt else { throw PluginStoreError.indexExpired }
    }

    private func requireNewID(_ id: String, in library: PluginLibrary) throws {
        if let item = library.plugins.first(where: { $0.id == id }) {
            throw item.state == .removing ? PluginStoreError.pluginBusy : PluginStoreError.alreadyInstalled
        }
    }

    final class LibraryLease {
        let directory: PluginDirectory
        private let lock: FileHandle

        init(directory: PluginDirectory, lock: FileHandle) {
            self.directory = directory
            self.lock = lock
        }

        deinit { flock(lock.fileDescriptor, LOCK_UN) }
    }

    func tryLibraryLock() throws -> LibraryLease {
        let directory = try Self.preparePlugins(in: paths)
        let name = paths.pluginLibraryLock.lastPathComponent
        let fd = openat(directory.fd, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PluginStoreError.storeUnavailable }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let info = try PluginFiles.verifyRegular(lock, mode: 0o600)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { throw PluginStoreError.storeUnavailable }
            throw PluginStoreError.pluginBusy
        }
        var current = stat()
        guard fstatat(directory.fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == info.st_dev, current.st_ino == info.st_ino
        else { throw PluginStoreError.storeUnavailable }
        return LibraryLease(directory: directory, lock: lock)
    }

    func rollbackEntry(for id: String) async throws -> PluginRollbackStore.Record? {
        let lease = try await libraryLease()
        defer { withExtendedLifetime(lease) {} }
        guard let current = try readLibrary(in: lease.directory).plugins.first(where: { $0.id == id }) else { return nil }
        var rollback = try PluginRollbackStore.read(lease)
        return try rollback.validated(current, paths: paths, lease: lease)
    }

    private func withLibraryLock<T>(_ body: (PluginDirectory) async throws -> T) async throws -> T {
        let lease = try await libraryLease()
        defer { withExtendedLifetime(lease) {} }
        return try await body(lease.directory)
    }

    private func libraryLease() async throws -> LibraryLease {
        while true {
            try Task.checkCancellation()
            do { return try tryLibraryLock() }
            catch PluginStoreError.pluginBusy {
                try await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
        }
    }

    static func manifest(for entry: PluginLibrary.Entry, in paths: CCHPaths) throws -> PluginManifest {
        guard let share = try openShare(in: paths), let artifact = try share.openDirectory(entry.sha256, mode: 0o555),
              let file = try artifact.openRegular("plugin.json", mode: 0o444) else {
            throw PluginStoreError.pluginInvalid
        }
        let info = try PluginFiles.stat(file.fileDescriptor)
        guard (1...Int64(PluginManifest.maxBytes)).contains(info.st_size) else { throw PluginStoreError.pluginInvalid }
        let manifest = try PluginManifest.decode(PluginFiles.readExactly(file, count: Int(info.st_size)))
        guard manifest.id == entry.id, manifest.version == entry.version, manifest.entry.utf8.elementsEqual(entry.entry.utf8)
        else { throw PluginStoreError.pluginInvalid }
        return manifest
    }

    /// Rebuild the canonical tree digest without requiring the original archive.
    static func verifyRollback(_ entry: PluginLibrary.Entry, in paths: CCHPaths) throws {
        func metadata(_ name: String, in directory: PluginDirectory) throws -> stat {
            var info = stat()
            guard fstatat(directory.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw errno == ENOENT ? PluginStoreError.pluginInvalid : PluginStoreError.storeUnavailable
            }
            guard info.st_uid == geteuid() else { throw PluginStoreError.pluginInvalid }
            return info
        }
        guard let share = try openShare(in: paths),
              try metadata(entry.sha256, in: share).st_mode == (S_IFDIR | 0o555),
              let root = try share.openDirectory(entry.sha256, mode: 0o555) else {
            throw PluginStoreError.pluginInvalid
        }
        var nodes: [PluginTreeDigest.Node] = []
        var remaining = PluginTar.maxExpandedBytes
        func visit(_ directory: PluginDirectory, prefix: String) throws {
            try PluginFiles.requirePlainMetadata(directory.fd)
            for bytes in try directory.names(limit: PluginTar.maxEntries - nodes.count) {
                guard nodes.count < PluginTar.maxEntries, let name = String(data: bytes, encoding: .utf8),
                      PluginRules.pathComponents(prefix + name) != nil else { throw PluginStoreError.pluginInvalid }
                let path = prefix + name
                let info = try metadata(name, in: directory)
                if info.st_mode & S_IFMT == S_IFDIR {
                    guard info.st_mode & 0o7777 == 0o555 else { throw PluginStoreError.pluginInvalid }
                    guard let sub = try directory.openDirectory(name, mode: 0o555) else { throw PluginStoreError.pluginInvalid }
                    nodes.append(.init(path, contents: .directory))
                    try visit(sub, prefix: path + "/")
                } else {
                    let executable = path.utf8.elementsEqual(entry.entry.utf8)
                    let mode: mode_t = executable ? 0o555 : 0o444
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_mode & 0o7777 == mode,
                          let file = try directory.openRegular(name, mode: mode),
                          let size = Int(exactly: try PluginFiles.stat(file.fileDescriptor).st_size),
                          (0...remaining).contains(size) else { throw PluginStoreError.pluginInvalid }
                    remaining -= size
                    try PluginFiles.requirePlainMetadata(file.fileDescriptor)
                    let digest = try PluginArtifactTree.hashFile(file, bytes: size)
                    nodes.append(.init(path, contents: .file(length: size, sha256: digest, executable: executable)))
                }
            }
        }
        try visit(root, prefix: "")
        guard PluginTreeDigest.digest(nodes) == entry.treeSHA256 else { throw PluginStoreError.pluginInvalid }
        do { _ = try manifest(for: entry, in: paths) }
        catch is PluginJSON.Invalid { throw PluginStoreError.pluginInvalid }
        catch is DecodingError { throw PluginStoreError.pluginInvalid }
    }

    func discardArtifact(_ entry: PluginLibrary.Entry, in directory: PluginDirectory) throws {
        guard let share = try directory.openDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755)
        else { return }
        try PluginArtifactTree.discardStaging(entry.sha256, in: share)
        guard fsync(share.fd) == 0 else { throw PluginStoreError.storeUnavailable }
    }

    func discardOrphanArtifacts(referencedBy library: PluginLibrary, protectedSHA256: Set<String>, lease: LibraryLease) throws {
        guard let share = try lease.directory.openDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755)
        else { return }
        let referenced = protectedSHA256.union(library.plugins.map(\.sha256))
        var failure: Error?
        for bytes in try share.names(limit: Int.max) {
            guard let name = String(data: bytes, encoding: .utf8), PluginRules.validDigest(name),
                  !referenced.contains(name) else { continue }
            var info = stat()
            guard fstatat(share.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { failure = PluginStoreError.storeUnavailable }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            do { try PluginArtifactTree.discardStaging(name, in: share) }
            catch { failure = error }
        }
        guard fsync(share.fd) == 0 else { throw PluginStoreError.storeUnavailable }
        if let failure { throw failure }
    }

    private func download(_ entry: PluginIndex.Entry, directory: PluginDirectory, name: String) async throws {
        let file = try VerifiedDownload.openPartial(name, in: directory)
        var replacedByFallback = false
        let dirFD = directory.fd
        try await TransientNetworkRetry.run(delays: downloadRetryDelays) {
            let info = try PluginFiles.stat(file.fileDescriptor)
            if info.st_size > entry.size {
                try file.truncate(atOffset: 0)
            }
            guard info.st_size != entry.size else { return }
            let offset = VerifiedDownload.resumeOffset(staged: info.st_size, size: UInt64(entry.size))
            if offset == 0 {
                try await https.archive(entry, file: file, offset: 0)
                return
            }
            // When resuming with Range, write a 200 OK full-body fallback into a private sibling file
            // so a mid-stream disconnect never truncates or loses the existing valid partial bytes.
            let restartName = ".\(entry.sha256).restart-\(UUID().uuidString)"
            let restartHandle = OSAllocatedUnfairLock<FileHandle?>(initialState: nil)
            defer {
                if let handle = restartHandle.withLock({ h in defer { h = nil }; return h }) {
                    try? handle.close()
                }
                _ = unlinkat(dirFD, restartName, 0)
            }
            let usedFallback = try await https.archive(entry, file: file, offset: offset, fallbackFile: {
                let fd = openat(dirFD, restartName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw PluginStoreError.storeUnavailable }
                let created = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                guard fchmod(fd, 0o600) == 0 else { throw PluginStoreError.storeUnavailable }
                restartHandle.withLock { $0 = created }
                return created
            })
            if usedFallback {
                if let handle = restartHandle.withLock({ h in defer { h = nil }; return h }) {
                    try handle.synchronize()
                    try handle.close()
                }
                guard renameat(dirFD, restartName, dirFD, name) == 0,
                      fsync(dirFD) == 0 else {
                    throw PluginStoreError.storeUnavailable
                }
                replacedByFallback = true
            }
        }
        if !replacedByFallback {
            try file.synchronize()
        }
    }

    private static func copyLocalArchive(_ input: FileHandle, into output: FileHandle, size: Int) throws {
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            let piece = try PluginFiles.readExactly(input, count: min(remaining, PluginTar.chunkSize))
            remaining -= piece.count
            try output.write(contentsOf: piece)
        }
        guard try input.read(upToCount: 1)?.isEmpty ?? true else { throw PluginStoreError.pluginInvalid }
    }

    private struct Staged {
        let name: String
        let sha256: String
        let treeSHA256: String
        let tree: PluginArtifactTree
    }

    private func stage(_ archive: FileHandle, in part: PluginDirectory, expected: PluginIndex.Entry?) throws -> Staged {
        let info = try PluginFiles.verifyRegular(archive, mode: 0o600)
        guard (1...Int64(PluginIndex.maxArchiveBytes)).contains(info.st_size),
              expected.map({ $0.size == info.st_size }) ?? true else { throw PluginStoreError.pluginInvalid }
        let size = UInt64(info.st_size)
        guard let hash = try VerifiedDownload.hash(archive, limit: size), hash.bytes == size,
              expected.map({ $0.sha256 == hash.sha256 }) ?? true else { throw PluginStoreError.pluginInvalid }
        let sha256 = hash.sha256
        try archive.seek(toOffset: 0)

        let temp = ".\(UUID().uuidString).tar"
        let tar = try part.createFile(temp)
        guard unlinkat(part.fd, temp, 0) == 0 else { throw PluginStoreError.storeUnavailable }
        try PluginTar.inflateArchive(archive, size: Int(info.st_size), to: tar)
        let checked = try PluginFiles.stat(archive.fileDescriptor)
        guard checked.st_size == info.st_size,
              checked.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              checked.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              checked.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              checked.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw PluginStoreError.pluginInvalid }
        let tree = try PluginArtifactTree(tar: tar)
        if let expected, tree.manifest.id != expected.id || tree.manifest.version != expected.version {
            throw PluginStoreError.pluginInvalid
        }

        let name = "\(UUID().uuidString).staging"
        let directory = try part.createDirectory(name)
        do {
            let treeSHA256 = try tree.materialize(from: tar, into: directory)
            return Staged(name: name, sha256: sha256, treeSHA256: treeSHA256, tree: tree)
        } catch {
            try? PluginArtifactTree.discardStaging(name, in: part)
            throw error
        }
    }

    private func publish(_ candidate: Staged, part: PluginDirectory, directory: PluginDirectory,
                         source: PluginLibrary.Entry.Source, authorization: () throws -> Void) throws -> PluginLibrary.Entry {
        let shared = try directory.ensureDirectory(paths.pluginSHA256Dir.lastPathComponent, mode: 0o755)
        try PluginFiles.requirePlainMetadata(shared.fd)
        let artifact = candidate.sha256
        guard let stagedRoot = try part.openDirectory(candidate.name, mode: 0o700) else {
            throw PluginStoreError.storeUnavailable
        }
        try Task.checkCancellation()
        // The authorized name becomes visible in one exclusive rename. Its children are already sealed.
        // macOS 14/15 require a writable source directory for rename, so seal the pinned root afterwards.
        try authorization()
        let root: PluginDirectory
        let needsSeal: Bool
        var movedFromStaging = false
        var published = false
        defer {
            if movedFromStaging, !published {
                try? PluginArtifactTree.discardStaging(artifact, in: shared)
                _ = fsync(shared.fd)
            }
        }
        if renameatx_np(part.fd, candidate.name, shared.fd, artifact, UInt32(RENAME_EXCL)) == 0 {
            movedFromStaging = true
            root = stagedRoot
            needsSeal = true
        } else {
            guard errno == EEXIST, let installed = try shared.openDirectory(artifact) else {
                throw PluginStoreError.storeUnavailable
            }
            let mode = try PluginFiles.stat(installed.fd).st_mode & 0o7777
            guard mode == 0o700 || mode == 0o555 else { throw PluginStoreError.pluginInvalid }
            // A crash between rename and seal leaves a private, unregistered root. Its contents
            // must pass the same verification as a sealed artifact before it can enter the library.
            try candidate.tree.verifyPublished(installed, expectedDigest: candidate.treeSHA256, rootMode: mode)
            try authorization()
            root = installed
            needsSeal = mode == 0o700
        }

        if needsSeal {
            guard let moved = try shared.openDirectory(artifact, mode: 0o700), root.matches(moved),
                  fchmod(root.fd, 0o555) == 0, fsync(root.fd) == 0
            else { throw PluginStoreError.storeUnavailable }
        }
        guard let sealed = try shared.openDirectory(artifact, mode: 0o555), root.matches(sealed),
              fsync(shared.fd) == 0, fsync(part.fd) == 0
        else { throw PluginStoreError.storeUnavailable }

        published = true
        return PluginLibrary.Entry(manifest: candidate.tree.manifest, sha256: artifact,
                                   treeSHA256: candidate.treeSHA256, source: source, now: now())
    }
}

/// Captured before the alert appears. Only its affirmative action passes this to update.
struct LocalReplacement: Equatable {
    let installed: PluginLibrary.Entry
    let version: String
    let sha256: String

    init?(_ installed: PluginLibrary.Entry, _ target: PluginIndex.Entry, appVersion: String) {
        guard installed.source == .local, target.isNewerCompatibleVersion(of: installed, appVersion: appVersion) else { return nil }
        self.installed = installed
        version = target.version
        sha256 = target.sha256
    }
}

extension PluginIndex.Entry {
    func canUpdate(_ installed: PluginLibrary.Entry, appVersion: String) -> Bool {
        installed.source == .official && isNewerCompatibleVersion(of: installed, appVersion: appVersion)
    }

    func isNewerCompatibleVersion(of installed: PluginLibrary.Entry, appVersion: String) -> Bool {
        guard id == installed.id, installed.state == .installed,
              sha256 != installed.sha256, isInstallable(appVersion: appVersion) else { return false }
        // Same numeric component ordering as isInstallable, including components larger than UInt64.
        return installed.version.split(separator: ".").lexicographicallyPrecedes(version.split(separator: ".")) {
            $0.count == $1.count ? $0 < $1 : $0.count < $1.count
        }
    }
}
