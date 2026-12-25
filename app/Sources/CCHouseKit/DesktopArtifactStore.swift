import CCHCore
import CryptoKit
import Darwin
import Foundation
import os

enum DesktopSpaceFailure: Error, Equatable, Hashable, Sendable {
    enum HostTarget: Equatable, Hashable, Sendable {
        case cache
        case accountDisk
    }

    enum AccountShortfall: Equatable, Hashable, Sendable {
        case bytes
        case inodes
        case bytesAndInodes
    }

    enum CheckTarget: Equatable, Hashable, Sendable {
        case host(HostTarget, requiredBytes: UInt64)
        case account(requiredBytes: UInt64, requiredInodes: UInt64)
    }

    case macSpace(requiredBytes: UInt64, target: HostTarget)
    case accountSpace(requiredBytes: UInt64, requiredInodes: UInt64, shortfall: AccountShortfall)
    case checkFailed(target: CheckTarget)
}

/// All preference and index mutations use the desktop lock. Downloads use a per-bundle
/// lock in part/ so a new index can be accepted while a bundle is in flight.
struct DesktopArtifactStore: Sendable {
    let paths: CCHPaths
    var https = PluginHTTPS()
    var keys = DesktopAppIndex.productionKeys
    var now: @Sendable () -> Date = { Date() }
    var hostSpaceOverride: (@Sendable (DesktopSpaceFailure.HostTarget, UInt64) throws -> Void)?

    var downloadRetryDelays: [Duration] = [.seconds(1), .seconds(3)]
    // Each manifest fetch (including retries) and local verification gets its own budget.
    // Package transfers use the request idle timeout instead.
    var operationTimeout: Duration = .seconds(15 * 60)
    private var operationDeadline: ContinuousClock.Instant { .now.advanced(by: operationTimeout) }

    private static let logger = Logger(subsystem: "com.cchouse.app", category: "DesktopDownload")
    var logDownloadFailure: @Sendable (String) -> Void = { message in
        logger.error("\(message, privacy: .public)")
    }
    /// Uses APFS `fclonefileat` by default; tests can override to exercise verified-copy fallback.
    var cloneArtifact: @Sendable (Int32, Int32, String) -> Int32 = { sourceFD, dstDirFD, dstName in
        fclonefileat(sourceFD, dstDirFD, dstName, UInt32(CLONE_NOOWNERCOPY))
    }

    struct ShareRoot {
        let url: URL
        fileprivate let directory: PluginDirectory

        func isStillInPlace(in paths: CCHPaths) -> Bool {
            guard let current = try? DesktopArtifactStore.openShare(in: paths) else { return false }
            return directory.matches(current)
        }
    }

    struct Selection: Equatable, Sendable {
        let app: DesktopAppIndex.Entry
        let variant: DesktopAppIndex.Variant
        let authorization: DesktopGuest.Authorization

        var downloadBytes: UInt64 { variant.artifacts.reduce(variant.manifestSize) { $0 + $1.size } }
    }

    struct DownloadProgress: Equatable, Sendable {
        let receivedBytes: UInt64
        let totalBytes: UInt64

        init(receivedBytes: UInt64, totalBytes: UInt64) {
            self.receivedBytes = min(receivedBytes, totalBytes)
            self.totalBytes = totalBytes
        }
    }

    struct DownloadTimeout: Error {}

    /// Keep a shared flock on the immutable directory until the guest's last read settles.
    final class BundleLease {
        fileprivate let directory: PluginDirectory
        let manifest: DesktopAppManifest

        fileprivate init(directory: PluginDirectory, manifest: DesktopAppManifest) {
            self.directory = directory
            self.manifest = manifest
        }
    }

    static func prepareShare(in paths: CCHPaths) throws -> ShareRoot {
        let apps = try openApps(in: paths, create: true)
        let root = try apps.ensureDirectory("sha256", mode: 0o755)
        let url = try root.kernelURL()
        let share = ShareRoot(url: url, directory: root)
        guard share.isStillInPlace(in: paths) else { throw DesktopAppError.unavailable }
        return share
    }

    private static func openApps(in paths: CCHPaths, create: Bool) throws -> PluginDirectory {
        try DataLayout.requirePrepared(paths.root)
        guard let root = try PluginDirectory.openRoot(paths.root, prepare: false, verifyOwners: true) else {
            throw DesktopAppError.unavailable
        }
        let info = try PluginFiles.stat(root.fd)
        guard info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { throw DesktopAppError.unavailable }
        if create { return try root.ensureDirectory("apps", mode: 0o700) }
        guard let apps = try root.openDirectory("apps", mode: 0o700) else { throw DesktopAppError.unavailable }
        return apps
    }

    private static func openShare(in paths: CCHPaths) throws -> PluginDirectory? {
        try openApps(in: paths, create: false).openDirectory("sha256", mode: 0o755)
    }

    private func locked<T>(_ body: (PluginDirectory) throws -> T) throws -> T {
        let apps = try Self.openApps(in: paths, create: true)
        let fd = openat(apps.fd, ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DesktopAppError.unavailable }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        _ = try PluginFiles.verifyRegular(lock, mode: 0o600)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw DesktopAppError.busy }
        return try withExtendedLifetime(lock) { try body(apps) }
    }

    func fetchIndex(deadline: ContinuousClock.Instant) async throws -> DesktopAppIndex {
        let data = try await https.desktop(url: DesktopAppIndex.officialURL, limit: DesktopAppIndex.maxBytes,
                                           deadline: deadline)
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw DownloadTimeout() }
        return try accept(data)
    }

    func accept(_ envelope: Data) throws -> DesktopAppIndex {
        let index = try DesktopAppIndex.verify(envelope, keys: keys, now: now())
        return try locked { apps in
            guard now() < index.expires else { throw DesktopAppError.expired }
            let previous = try indexState(in: apps)
            let accepted = try DesktopIndexState(accepting: index, after: previous)
            if accepted != previous {
                try apps.writePrivate(JSONEncoder().encode(accepted), to: "index-state.json")
            }
            try apps.writePrivate(envelope, to: "index.json")
            return index
        }
    }

    func acceptedIndex() throws -> DesktopAppIndex { try locked { try acceptedIndex(in: $0) } }

    func acceptedIndexState() throws -> DesktopIndexState? { try locked { try indexState(in: $0) } }

    func readRevocations() throws -> [DesktopRevocation] {
        try locked { try indexState(in: $0)?.revoked ?? [] }
    }

    func library() throws -> DesktopAppLibrary { try locked { try readLibrary(in: $0) } }

    func cachedBudget(_ selection: Selection, previousDigest: String?) throws -> DesktopSpaceBudget {
        try locked { apps in
            let library = try requireCurrent(selection, in: apps)
            let descriptor = DesktopAppLibrary.Bundle(app: selection.app, variant: selection.variant)
            guard library.entries.first?.bundles.contains(descriptor) == true else { throw DesktopAppError.unavailable }
            let next = try bundle(descriptor.digest, in: apps, matching: selection)
            let previous = try previousDigest.map { try bundle($0, in: apps, matching: nil) }
            return try Self.spaceBudget(new: next.manifest, coexisting: previous?.manifest)
        }
    }

    func beginRemoval() throws -> [AccountID] {
        try locked { apps in
            var library = try readLibrary(in: apps)
            guard var entry = library.entries.first else { return [] }
            let accounts = try accountDirectories().compactMap { AccountID($0.lastPathComponent) }.sorted {
                $0.rawValue < $1.rawValue
            }
            entry.state = .removing
            // A new removal sweeps all extant media, including disks without host registration.
            if entry.pendingAccounts == nil { entry.pendingAccounts = accounts }
            library.entries = [entry]
            try save(library, in: apps)
            return entry.pendingAccounts ?? []
        }
    }

    func settledRemoval(_ account: AccountID) throws {
        try locked { apps in
            var library = try readLibrary(in: apps)
            guard library.entries.first?.state == .removing else { throw DesktopAppError.busy }
            library.entries[0].pendingAccounts?.removeAll { $0 == account }
            try save(library, in: apps)
        }
    }

    func finishRemoval() throws {
        try locked { apps in
            let library = try readLibrary(in: apps)
            guard let entry = library.entries.first, entry.state == .removing, entry.pendingAccounts == []
            else { throw DesktopAppError.busy }
            guard let protected = try referencedBundles() else { throw DesktopAppError.busy }
            let root = try apps.ensureDirectory("sha256", mode: 0o755)
            let directories = try entry.bundles.compactMap { bundle -> (String, PluginDirectory)? in
                guard !protected.contains(bundle.digest) else { throw DesktopAppError.busy }
                guard let directory = try root.openDirectory(bundle.digest) else { return nil }
                guard flock(directory.fd, LOCK_EX | LOCK_NB) == 0 else { throw DesktopAppError.busy }
                // A crash during remove can leave a partially unlinked directory writable.
                let info = try PluginFiles.stat(directory.fd)
                guard info.st_uid == geteuid(), [0o555, 0o700].contains(info.st_mode & 0o7777)
                else { throw DesktopAppError.invalidArtifact }
                return (bundle.digest, directory)
            }
            for (name, directory) in directories { try Self.remove(name, directory: directory, from: root) }
            try save(.init(), in: apps)
        }
    }

    func sweepOrphans() throws {
        try locked { apps in
            let library = try readLibrary(in: apps)
            guard var protected = try referencedBundles() else { return }
            protected.formUnion(library.entries.flatMap { $0.bundles.map(\.digest) })
            guard let root = try apps.openDirectory("sha256", mode: 0o755) else { return }
            for bytes in try root.names(limit: 65_536) {
                let name = String(decoding: bytes, as: UTF8.self)
                guard PluginRules.validDigest(name), !protected.contains(name),
                      let directory = try root.openDirectory(name),
                      flock(directory.fd, LOCK_EX | LOCK_NB) == 0 else { continue }
                let info = try PluginFiles.stat(directory.fd)
                guard info.st_uid == geteuid(), [0o555, 0o700].contains(info.st_mode & 0o7777) else { continue }
                try Self.remove(name, directory: directory, from: root)
            }
        }
    }

    /// Reclaims cached desktop-app bundles whose `base_disk_id` is no longer needed by any real account
    /// and whose manifest digest is not referenced by any account registration, pending job, removal flow,
    /// active download, or open bundle lease. Also sweeps unreferenced directories under `apps/sha256/`.
    @discardableResult
    func reclaimOrphanBundles(retainingDiskIDs: Set<String> = [],
                              protectedDigests: Set<String> = []) throws -> Set<String> {
        try locked { apps in
            var library = try readLibrary(in: apps)
            if library.entries.first?.state == .removing { return [] }
            guard let references = try accountBundleReferences() else { return [] }
            var retainedDiskIDs = references.diskIDs
            retainedDiskIDs.formUnion(retainingDiskIDs)
            var protected = references.installedDigests
            protected.formUnion(protectedDigests)
            protected.formUnion(try activeTransferDigests(in: apps))

            var reclaimed: Set<String> = []
            let root = try apps.openDirectory("sha256", mode: 0o755)

            if var entry = library.entries.first {
                var keptBundles: [DesktopAppLibrary.Bundle] = []
                var libraryChanged = false
                for bundle in entry.bundles {
                    if retainedDiskIDs.contains(bundle.baseDiskID) || protected.contains(bundle.digest) {
                        keptBundles.append(bundle)
                        continue
                    }
                    guard let root else {
                        reclaimed.insert(bundle.digest)
                        libraryChanged = true
                        continue
                    }
                    if let directory = try root.openDirectory(bundle.digest) {
                        guard flock(directory.fd, LOCK_EX | LOCK_NB) == 0 else {
                            keptBundles.append(bundle)
                            continue
                        }
                        let info = try PluginFiles.stat(directory.fd)
                        guard info.st_uid == geteuid(), [0o555, 0o700].contains(info.st_mode & 0o7777) else {
                            keptBundles.append(bundle)
                            continue
                        }
                        do {
                            try Self.remove(bundle.digest, directory: directory, from: root)
                            reclaimed.insert(bundle.digest)
                            libraryChanged = true
                        } catch {
                            keptBundles.append(bundle)
                        }
                    } else {
                        reclaimed.insert(bundle.digest)
                        libraryChanged = true
                    }
                }
                if libraryChanged {
                    if keptBundles.isEmpty {
                        library.entries = []
                    } else {
                        entry.bundles = keptBundles
                        library.entries = [entry]
                    }
                    try save(library, in: apps)
                }
            }

            protected.formUnion(library.entries.flatMap { $0.bundles.map(\.digest) })
            if let root {
                for bytes in try root.names(limit: 65_536) {
                    let name = String(decoding: bytes, as: UTF8.self)
                    guard PluginRules.validDigest(name), !protected.contains(name),
                          let directory = try root.openDirectory(name),
                          flock(directory.fd, LOCK_EX | LOCK_NB) == 0 else { continue }
                    let info = try PluginFiles.stat(directory.fd)
                    guard info.st_uid == geteuid(), [0o555, 0o700].contains(info.st_mode & 0o7777) else { continue }
                    if (try? Self.remove(name, directory: directory, from: root)) != nil {
                        reclaimed.insert(name)
                    }
                }
            }
            return reclaimed
        }
    }

    private struct AccountBundleReferences {
        var diskIDs: Set<String> = []
        var installedDigests: Set<String> = []
    }

    private func accountBundleReferences() throws -> AccountBundleReferences? {
        let accounts = try accountDirectories()
        guard !accounts.isEmpty else { return AccountBundleReferences() }
        guard let root = try PluginDirectory.openTrustedRoot(paths.root),
              let accountsDir = try root.openDirectory("accounts") else { return nil }
        var result = AccountBundleReferences()
        for account in accounts {
            do {
                if let registration = try DesktopAppRegistration.read(in: account, root: paths.root) {
                    guard registration.pending == nil else { return nil }
                    result.installedDigests.formUnion(registration.apps.map(\.digest))
                }
            } catch {
                return nil
            }
            guard let dir = try? accountsDir.openDirectory(account.lastPathComponent),
                  let configFile = try? dir.openRegular("config.json"),
                  let data = try? configFile.read(upToCount: 256 * 1024 + 1),
                  data.count <= 256 * 1024,
                  let config = try? AccountConfig.decode(data) else {
                return nil
            }
            if let diskID = config.desktopDiskID {
                result.diskIDs.insert(diskID)
            }
        }
        return result
    }

    private func activeTransferDigests(in apps: PluginDirectory) throws -> Set<String> {
        guard let part = try apps.openDirectory("part", mode: 0o700) else { return [] }
        var active: Set<String> = []
        for bytes in try part.names(limit: 65_536) {
            let name = String(decoding: bytes, as: UTF8.self)
            guard name.hasSuffix(".lock") else { continue }
            let digest = String(name.dropLast(5))
            guard PluginRules.validDigest(digest) else { continue }
            let fd = openat(part.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            if flock(fd, LOCK_SH | LOCK_NB) != 0 {
                active.insert(digest)
            }
        }
        return active
    }

    private func referencedBundles() throws -> Set<String>? {
        var protected: Set<String> = []
        for account in try accountDirectories() {
            do {
                if let registration = try DesktopAppRegistration.read(in: account, root: paths.root) {
                    guard registration.pending == nil else { return nil }
                    protected.formUnion(registration.apps.map(\.digest))
                }
            } catch {
                return nil
            }
        }
        return protected
    }

    private static func remove(_ name: String, directory: PluginDirectory, from root: PluginDirectory) throws {
        let names = try directory.names(limit: 257).map { String(decoding: $0, as: UTF8.self) }
        guard names.allSatisfy({ $0 == "manifest.json" || ($0.hasSuffix(".deb") && PluginRules.validDigest(String($0.dropLast(4)))) }),
              fchmod(directory.fd, 0o700) == 0 else { throw DesktopAppError.invalidArtifact }
        defer { _ = fchmod(directory.fd, 0o555) }
        for file in names {
            guard unlinkat(directory.fd, file, 0) == 0 else { throw DesktopAppError.unavailable }
        }
        guard unlinkat(root.fd, name, AT_REMOVEDIR) == 0, fsync(root.fd) == 0 else { throw DesktopAppError.unavailable }
    }

    private func indexState(in apps: PluginDirectory) throws -> DesktopIndexState? {
        if let bytes = try apps.readPrivate("index-state.json", limit: DesktopAppIndex.maxBytes) {
            return try PluginJSON.decode(DesktopIndexState.self, from: bytes, limit: DesktopAppIndex.maxBytes)
        }
        if try apps.openRegular("index.json", mode: 0o600) != nil { throw DesktopAppError.corruptState }
        for account in try accountDirectories() {
            if let record = try DesktopAppRegistration.read(in: account, root: paths.root),
               !record.apps.isEmpty || record.pending != nil { throw DesktopAppError.corruptState }
        }
        return nil
    }

    private func acceptedIndex(in apps: PluginDirectory) throws -> DesktopAppIndex {
        guard let state = try indexState(in: apps),
              let data = try apps.readPrivate("index.json", limit: DesktopAppIndex.maxBytes)
        else { throw DesktopAppError.unavailable }
        let index = try DesktopAppIndex.verify(data, keys: keys, now: now())
        guard state.matches(index) else { throw DesktopAppError.corruptState }
        return index
    }

    private func readLibrary(in apps: PluginDirectory) throws -> DesktopAppLibrary {
        guard let data = try apps.readPrivate("library.json", limit: DesktopAppIndex.maxBytes)
        else { return .init() }
        return try PluginJSON.decode(DesktopAppLibrary.self, from: data, limit: DesktopAppIndex.maxBytes)
    }

    private func save(_ library: DesktopAppLibrary, in apps: PluginDirectory) throws {
        try apps.writePrivate(JSONEncoder().encode(library), to: "library.json")
    }

    private func accountDirectories() throws -> [URL] {
        guard let root = try PluginDirectory.openRoot(paths.accountsDir, prepare: false) else { return [] }
        return try root.names(limit: 65_536).compactMap { bytes in
            guard let name = String(data: bytes, encoding: .utf8), AccountID(name) != nil else { return nil }
            return paths.accountsDir.appendingPathComponent(name, isDirectory: true)
        }
    }

    func selection(index: DesktopAppIndex, baseDiskID: String, hostVersion: String) throws -> Selection {
        guard let app = index.apps.first, app.supports(hostVersion: hostVersion),
              let variant = app.variants.first(where: { $0.baseDiskID == baseDiskID })
        else { throw DesktopAppError.unavailable }
        let auth = DesktopGuest.Authorization(appVersion: app.version, manifestDigest: variant.manifestDigest,
                                               indexSerial: index.serial, indexDigest: index.payloadDigest,
                                               expiresAt: index.expiresAt)
        return Selection(app: app, variant: variant, authorization: auth)
    }

    private func requireCurrent(_ selection: Selection, in apps: PluginDirectory) throws -> DesktopAppLibrary {
        let index = try acceptedIndex(in: apps)
        guard index.serial == selection.authorization.indexSerial,
              index.payloadDigest == selection.authorization.indexDigest,
              index.expiresAt == selection.authorization.expiresAt,
              index.apps.contains(selection.app), selection.app.variants.contains(selection.variant),
              selection.authorization.appVersion == selection.app.version,
              selection.authorization.manifestDigest == selection.variant.manifestDigest
        else { throw DesktopAppError.authorizationChanged }
        let library = try readLibrary(in: apps)
        guard library.entries.first?.state != .removing else { throw DesktopAppError.busy }
        return library
    }

    func cache(_ selection: Selection, replacing previousDigest: String? = nil, on accountDisk: URL? = nil,
               progress: (@Sendable (DownloadProgress) -> Void)? = nil) async throws {
        let total = selection.downloadBytes
        progress?(.init(receivedBytes: 0, totalBytes: total))
        let prepared = try locked { apps -> (part: PluginDirectory?, shareRoot: PluginDirectory?,
                                             preferredDigests: [String], previous: BundleLease?, cached: BundleLease?) in
            let library = try requireCurrent(selection, in: apps)
            if library.entries.first?.bundles.contains(.init(app: selection.app, variant: selection.variant)) == true {
                return (nil, nil, [], nil, try bundle(selection.variant.manifestDigest, in: apps, matching: selection))
            }
            let previous = try previousDigest.map { try bundle($0, in: apps, matching: nil) }
            let shareRoot = try apps.openDirectory("sha256", mode: 0o755)
            let preferredDigests = library.entries.flatMap { $0.bundles.map(\.digest) }
            return (try apps.ensureDirectory("part", mode: 0o700), shareRoot, preferredDigests, previous, nil)
        }
        if let cached = prepared.cached {
            guard try Self.verifyTree(cached.directory, selection: selection, deadline: operationDeadline)
            else { throw DesktopAppError.invalidArtifact }
            _ = try locked { try requireCurrent(selection, in: $0) }
            progress?(.init(receivedBytes: total, totalBytes: total))
            return
        }
        guard let part = prepared.part else { throw DesktopAppError.unavailable }

        let digest = selection.variant.manifestDigest
        let fd = openat(part.fd, digest + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DesktopAppError.unavailable }
        let transferLock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? transferLock.close() }
        _ = try PluginFiles.verifyRegular(transferLock, mode: 0o600)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw DesktopAppError.busy }
        let staging = try part.ensureDirectory(digest, mode: 0o700)
        let variant = selection.variant
        let packageNames = variant.artifacts.map { $0.sha256 + ".deb" }
        // Clean up any temp reuse files left by an abrupt crash in private staging.
        for bytes in try staging.names(limit: packageNames.count + 32) {
            let name = String(decoding: bytes, as: UTF8.self)
            if name.hasPrefix("."), name.hasSuffix(".reuse") {
                _ = unlinkat(staging.fd, name, 0)
            }
        }
        // A crash before rename can leave already sealed children in private staging.
        for name in packageNames {
            if let file = try staging.openRegular(name) {
                let info = try PluginFiles.stat(file.fileDescriptor)
                guard [0o600, 0o444].contains(info.st_mode & 0o7777),
                      fchmod(file.fileDescriptor, 0o600) == 0 else { throw DesktopAppError.invalidArtifact }
            }
        }
        let manifestURL = URL(string: "https://cchouse.app/apps/manifests/\(digest).json")!
        let (manifest, verified) = try await downloadVerified(url: manifestURL, size: variant.manifestSize,
                                                               digest: digest) { data, actualDigest in
            do {
                return (data, try DesktopAppManifest.verify(data, app: selection.app, variant: variant))
            } catch {
                actualDigest = DesktopAppRules.digest(data)
                throw error
            }
        }

        // Reuse verified artifacts already present in staging or committed under apps/sha256/ via APFS clonefile
        // before computing missing cache space (CoW clones consume zero extra data blocks).
        var verifiedInStaging: Set<String> = []
        for artifact in variant.artifacts {
            let name = artifact.sha256 + ".deb"
            if let existing = try staging.openRegular(name, mode: 0o600),
               try PluginFiles.stat(existing.fileDescriptor).st_size == artifact.size,
               try Self.verify(file: existing, digest: artifact.sha256, size: artifact.size, deadline: operationDeadline) {
                verifiedInStaging.insert(artifact.sha256)
                continue
            }
            if try reuseFromCommittedBundles(
                artifact,
                in: staging,
                shareRoot: prepared.shareRoot,
                excluding: digest,
                preferredDigests: prepared.preferredDigests,
                allowCopyFallback: false,
                deadline: operationDeadline
            ) {
                verifiedInStaging.insert(artifact.sha256)
            }
        }

        var missing = UInt64(manifest.count)
        for artifact in variant.artifacts {
            if verifiedInStaging.contains(artifact.sha256) { continue }
            let file = try staging.openRegular(artifact.sha256 + ".deb", mode: 0o600)
            let size = try file.map { try PluginFiles.stat($0.fileDescriptor).st_size } ?? 0
            let remaining = size < artifact.size ? artifact.size - UInt64(size) : artifact.size
            missing = try Self.sumSpace(missing, remaining, target: .cache)
        }
        if let accountDisk {
            let budget = try Self.spaceBudget(new: verified, coexisting: prepared.previous?.manifest)
            let required = try Self.hostRequiredBytes(budget.hostGrowth, target: .accountDisk)
            var metadata = stat()
            guard lstat(accountDisk.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG
            else { throw DesktopSpaceFailure.checkFailed(target: .host(.accountDisk, requiredBytes: required)) }
            if try PluginFiles.stat(staging.fd).st_dev == metadata.st_dev {
                missing = try Self.sumSpace(missing, budget.hostGrowth, target: .cache)
            } else {
                try checkHostDiskSpace(accountDisk, bytes: required, target: .accountDisk)
            }
        }
        // Sum downloads and growth first when they share a volume. Each volume
        // needs just one reserve even when the old and new apps coexist.
        missing = try Self.hostRequiredBytes(missing, target: .cache)
        if let hostSpaceOverride {
            try hostSpaceOverride(.cache, missing)
        } else {
            try Self.requireSpace(at: staging.fd, bytes: missing, target: .cache)
        }
        var received = UInt64(manifest.count)
        for artifact in variant.artifacts {
            if !verifiedInStaging.contains(artifact.sha256) {
                let reused = try reuseFromCommittedBundles(
                    artifact,
                    in: staging,
                    shareRoot: prepared.shareRoot,
                    excluding: digest,
                    preferredDigests: prepared.preferredDigests,
                    allowCopyFallback: true,
                    deadline: operationDeadline
                )
                if !reused {
                    let previous = received
                    let report: (@Sendable (UInt64) -> Void)?
                    if let progress {
                        report = { bytes in progress(.init(receivedBytes: previous + bytes, totalBytes: total)) }
                    } else {
                        report = nil
                    }
                    try await download(artifact, in: staging, progress: report)
                }
            }
            received += artifact.size
            progress?(.init(receivedBytes: received, totalBytes: total))
        }
        try staging.writePrivate(manifest, to: "manifest.json")
        try Task.checkCancellation()

        try locked { apps in
            var library = try requireCurrent(selection, in: apps)
            guard let currentPart = try apps.openDirectory("part", mode: 0o700), part.matches(currentPart)
            else { throw DesktopAppError.unavailable }
            let root = try apps.ensureDirectory("sha256", mode: 0o755)
            let installed: PluginDirectory
            let needsSeal: Bool
            if let existing = try root.openDirectory(digest) {
                // A crash between rename, seal and registration leaves a recoverable orphan.
                let info = try PluginFiles.stat(existing.fd)
                guard info.st_uid == geteuid(), [0o555, 0o700].contains(info.st_mode & 0o7777),
                      try Self.verifyTree(existing, selection: selection, deadline: operationDeadline)
                else { throw DesktopAppError.invalidArtifact }
                installed = existing
                needsSeal = info.st_mode & 0o7777 == 0o700
            } else {
                let names = Set(packageNames.map { Data($0.utf8) } + [Data("manifest.json".utf8)])
                guard try Set(staging.names(limit: names.count)) == names else { throw DesktopAppError.invalidArtifact }
                let files = try names.map { name in
                    guard let file = try staging.openRegular(String(decoding: name, as: UTF8.self), mode: 0o600)
                    else { throw DesktopAppError.invalidArtifact }
                    return file
                }
                do {
                    for file in files {
                        guard fchmod(file.fileDescriptor, 0o444) == 0 else { throw DesktopAppError.unavailable }
                        try file.synchronize()
                    }
                    // APFS requires a writable source directory for a cross-parent
                    // rename. The contents are sealed first and the library lock spans
                    // rename, root sealing and registration.
                    guard fsync(staging.fd) == 0, renameatx_np(part.fd, digest, root.fd, digest, UInt32(RENAME_EXCL)) == 0
                    else { throw DesktopAppError.unavailable }
                } catch {
                    for file in files { _ = fchmod(file.fileDescriptor, 0o600) }
                    throw error
                }
                installed = staging
                needsSeal = true
            }
            let current = try root.openDirectory(digest)
            guard current.map(installed.matches) == true, !needsSeal || fchmod(installed.fd, 0o555) == 0,
                  fsync(installed.fd) == 0,
                  fsync(root.fd) == 0, fsync(part.fd) == 0 else { throw DesktopAppError.unavailable }
            _ = try bundle(digest, in: apps, matching: selection)
            try Task.checkCancellation()
            guard DesktopAppRules.date(selection.authorization.expiresAt).map({ now() < $0 }) == true
            else { throw DesktopAppError.expired }
            var entry = library.entries.first ?? .init(app: selection.app)
            entry.name = selection.app.name
            entry.description = selection.app.description
            let registered = DesktopAppLibrary.Bundle(app: selection.app, variant: variant)
            if !entry.bundles.contains(registered) { entry.bundles.append(registered) }
            library.entries = [entry]
            try save(library, in: apps)
        }
    }

    private static func verifyTree(_ directory: PluginDirectory, selection: Selection,
                                   deadline: ContinuousClock.Instant) throws -> Bool {
        let variant = selection.variant
        guard let file = try directory.openRegular("manifest.json", mode: 0o444),
              let data = try file.read(upToCount: DesktopAppManifest.maxBytes + 1) else { return false }
        _ = try DesktopAppManifest.verify(data, app: selection.app, variant: variant)
        for artifact in variant.artifacts {
            guard let package = try directory.openRegular(artifact.sha256 + ".deb", mode: 0o444),
                  try verify(file: package, digest: artifact.sha256, size: artifact.size, deadline: deadline)
            else { return false }
        }
        return true
    }

    /// Searches committed sealed bundle directories under `apps/sha256/` for a verified regular file
    /// matching `artifact.sha256` and `artifact.size`. Re-verifies SHA-256 before reusing via APFS
    /// `fclonefileat` (or verified byte-for-byte copy when `clonefile` fails and `allowCopyFallback` is true).
    /// Hardlinks are intentionally avoided because `PluginFiles.verifyRegular` enforces `st_nlink == 1`
    /// and staging (`0o600`) vs sealed (`0o444`) files require independent permissions.
    private func reuseFromCommittedBundles(
        _ artifact: DesktopAppIndex.Artifact,
        in staging: PluginDirectory,
        shareRoot: PluginDirectory?,
        excluding targetDigest: String,
        preferredDigests: [String],
        allowCopyFallback: Bool,
        deadline: ContinuousClock.Instant
    ) throws -> Bool {
        guard let shareRoot else { return false }
        let name = artifact.sha256 + ".deb"
        var seen = Set<String>([targetDigest])
        var candidates: [String] = []
        for digest in preferredDigests where PluginRules.validDigest(digest) && seen.insert(digest).inserted {
            candidates.append(digest)
        }
        let onDisk = try shareRoot.names(limit: 65_536)
            .map { String(decoding: $0, as: UTF8.self) }
            .sorted()
        for digest in onDisk where PluginRules.validDigest(digest) && seen.insert(digest).inserted {
            candidates.append(digest)
        }

        for bundleDigest in candidates {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DownloadTimeout() }
            guard let directory = try? shareRoot.openDirectory(bundleDigest, mode: 0o555),
                  flock(directory.fd, LOCK_SH | LOCK_NB) == 0,
                  let source = try? directory.openRegular(name, flags: O_RDONLY, mode: 0o444) else {
                continue
            }
            let verified: Bool
            do {
                verified = try Self.verify(file: source, digest: artifact.sha256, size: artifact.size, deadline: deadline)
            } catch let timeout as DownloadTimeout {
                throw timeout
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            guard verified else { continue }

            if try materializeVerifiedArtifact(
                from: source,
                artifact: artifact,
                toName: name,
                in: staging,
                allowCopyFallback: allowCopyFallback,
                deadline: deadline
            ) {
                return true
            }
        }
        return false
    }

    private func materializeVerifiedArtifact(
        from source: FileHandle,
        artifact: DesktopAppIndex.Artifact,
        toName name: String,
        in staging: PluginDirectory,
        allowCopyFallback: Bool,
        deadline: ContinuousClock.Instant
    ) throws -> Bool {
        let tempName = ".\(artifact.sha256).\(UUID().uuidString).reuse"
        defer { unlinkat(staging.fd, tempName, 0) }

        if cloneArtifact(source.fileDescriptor, staging.fd, tempName) == 0 {
            if let cloned = try? staging.openRegular(tempName, flags: O_RDONLY),
               fchmod(cloned.fileDescriptor, 0o600) == 0,
               (try? PluginFiles.verifyRegular(cloned, mode: 0o600)) != nil,
               (try? Self.verify(file: cloned, digest: artifact.sha256, size: artifact.size, deadline: deadline)) == true {
                try cloned.synchronize()
                try cloned.close()
                if renameat(staging.fd, tempName, staging.fd, name) == 0, fsync(staging.fd) == 0 {
                    return true
                }
            }
            _ = unlinkat(staging.fd, tempName, 0)
        }

        guard allowCopyFallback else { return false }

        let output = try staging.createFile(tempName)
        do {
            let hash = try VerifiedDownload.hash(source, limit: artifact.size, copyingTo: output) {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw DownloadTimeout() }
            }
            guard hash?.bytes == artifact.size, hash?.sha256 == artifact.sha256 else {
                try? output.close()
                return false
            }
            try output.synchronize()
            _ = try PluginFiles.verifyRegular(output, mode: 0o600)
            try output.close()
            guard renameat(staging.fd, tempName, staging.fd, name) == 0, fsync(staging.fd) == 0 else {
                return false
            }
            return true
        } catch let timeout as DownloadTimeout {
            try? output.close()
            throw timeout
        } catch is CancellationError {
            try? output.close()
            throw CancellationError()
        } catch {
            try? output.close()
            return false
        }
    }

    private func download(_ artifact: DesktopAppIndex.Artifact, in staging: PluginDirectory,
                          progress: (@Sendable (UInt64) -> Void)?) async throws {
        let name = artifact.sha256 + ".deb"
        let file = try VerifiedDownload.openPartial(name, in: staging)
        let size = try PluginFiles.stat(file.fileDescriptor).st_size
        if size == artifact.size,
           try Self.verify(file: file, digest: artifact.sha256, size: artifact.size, deadline: operationDeadline) { return }

        try await downloadVerified(url: artifact.url, size: artifact.size, digest: artifact.sha256,
                                   file: file, progress: progress) { _, actualDigest in
            let valid = try Self.verify(file: file, digest: artifact.sha256, size: artifact.size,
                                        deadline: operationDeadline) { actualDigest = $0 }
            guard valid else { throw DesktopAppError.invalidArtifact }
            try file.synchronize()
        }
    }

    private func downloadVerified<T>(url: URL, size: UInt64, digest: String, file: FileHandle? = nil,
                                     progress: (@Sendable (UInt64) -> Void)? = nil,
                                     verify: (Data, inout String?) throws -> T) async throws -> T {
        let deadline = file == nil ? operationDeadline : nil
        var highWater = 0
        let attempts = downloadRetryDelays.count + 1
        var attempt = 1
        while true {
            try Task.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline { throw DownloadTimeout() }
            let staged = try file.map { try PluginFiles.stat($0.fileDescriptor).st_size } ?? 0
            let offset = VerifiedDownload.resumeOffset(staged: staged, size: size)
            highWater = max(highWater, offset)
            var info = PluginHTTPS.Diagnostics()
            var actualDigest: String?
            do {
                // Join the progress reader before verification, truncation or the next transfer.
                let data = try await withThrowingTaskGroup(of: Void.self) { group in
                    if let file, let progress {
                        group.addTask {
                            while !Task.isCancelled {
                                if let bytes = try? PluginFiles.stat(file.fileDescriptor).st_size {
                                    progress(min(size, UInt64(max(0, bytes))))
                                }
                                try await Task.sleep(for: .milliseconds(200))
                            }
                        }
                    }
                    defer { group.cancelAll() }
                    return try await https.desktop(url: url, limit: Int(size), file: file, offset: offset,
                                                   deadline: deadline) { info = $0 }
                }
                try Task.checkCancellation()
                if let deadline, ContinuousClock.now >= deadline { throw DownloadTimeout() }
                info.reason = "verification"
                return try verify(data, &actualDigest)
            } catch {
                try Task.checkCancellation()
                let invalidResponse = error as? PluginStoreError == .invalidDownload
                let invalidArtifact = error as? DesktopAppError == .invalidArtifact
                let retryable = error is URLError || invalidResponse || (file != nil && invalidArtifact)
                // A 200 response to a Range request can replay old bytes. Only a new
                // resumable prefix earns a fresh retry budget, never a rejected body.
                if file != nil, error is URLError, info.received > highWater, info.received < size {
                    highWater = info.received
                    attempt = 1
                }
                let canRetry = retryable && attempt < attempts
                let retryAt = canRetry ? ContinuousClock.now.advanced(by: downloadRetryDelays[attempt - 1]) : .now
                let retry = canRetry && (deadline.map { retryAt < $0 } ?? true)
                var hashes = ""
                if let actualDigest, actualDigest != digest {
                    info.reason = "checksum"
                    hashes = " expectedSHA256=\(digest.prefix(12)) actualSHA256=\(actualDigest.prefix(12))"
                }
                logDownloadFailure("file=\(url.lastPathComponent) host=\(url.host ?? "-") attempt=\(attempt)/\(attempts) " +
                    "status=\(info.status.map(String.init) ?? "-") expected=\(size) actual=\(info.received)\(hashes) " +
                    "declaredLength=\(info.declaredLength.map(String.init) ?? "-") reason=\(info.reason) " +
                    "error=\(Self.errorCode(error)) retry=\(retry)")
                if invalidResponse || invalidArtifact { try file?.truncate(atOffset: 0) }
                try Task.checkCancellation()
                if let deadline, ContinuousClock.now >= deadline { throw DownloadTimeout() }
                guard canRetry else {
                    if file != nil, let transport = error as? URLError,
                       transport.code == .timedOut || transport.code == .networkConnectionLost {
                        throw DownloadTimeout()
                    }
                    throw error
                }
                try await Task.sleep(until: deadline.map { min($0, retryAt) } ?? retryAt, clock: .continuous)
                attempt += 1
            }
        }
    }

    // NSError descriptions and userInfo may contain URLs, headers or file paths.
    private static func errorCode(_ error: Error) -> String {
        switch error {
        case let url as URLError: return "URLError(\(url.errorCode))"
        case let plugin as PluginStoreError: return "PluginStoreError.\(plugin)"
        case let desktop as DesktopAppError: return "DesktopAppError.\(desktop)"
        default: return "NSError(\((error as NSError).code))"
        }
    }

    static func verify(file: FileHandle, digest: String, size: UInt64, deadline: ContinuousClock.Instant,
                       reportDigest: (String) -> Void = { _ in }) throws -> Bool {
        let before = try PluginFiles.verifyRegular(file)
        guard before.st_size == size else { return false }
        let hash = try VerifiedDownload.hash(file, limit: size) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DownloadTimeout() }
        }
        guard let hash else { return false }
        let after = try PluginFiles.verifyRegular(file)
        reportDigest(hash.sha256)
        return hash.bytes == size && before.st_size == after.st_size &&
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
            hash.sha256 == digest
    }

    /// Called on main, with the reservation closure doing no asynchronous work and acquiring
    /// only the account permit. The artifact and exact authorization survive unlocking.
    func admit<T>(_ selection: Selection, previousDigest: String?, disk: URL,
                  reserve: (BundleLease, DesktopSpaceBudget) throws -> T) throws -> T {
        try locked { apps in
            let library = try requireCurrent(selection, in: apps)
            let descriptor = DesktopAppLibrary.Bundle(app: selection.app, variant: selection.variant)
            guard library.entries.first?.bundles.contains(descriptor) == true else { throw DesktopAppError.unavailable }
            let lease = try bundle(descriptor.digest, in: apps, matching: selection)
            let previous = try previousDigest.map { try bundle($0, in: apps, matching: nil) }
            let budget = try Self.spaceBudget(new: lease.manifest, coexisting: previous?.manifest)
            let required = try Self.hostRequiredBytes(budget.hostGrowth, target: .accountDisk)
            try checkHostDiskSpace(disk, bytes: required, target: .accountDisk)
            return try reserve(lease, budget)
        }
    }

    private func bundle(_ digest: String, in apps: PluginDirectory, matching selection: Selection?) throws -> BundleLease {
        guard PluginRules.validDigest(digest), let root = try apps.openDirectory("sha256", mode: 0o755),
              let directory = try root.openDirectory(digest, mode: 0o555),
              flock(directory.fd, LOCK_SH | LOCK_NB) == 0,
              let file = try directory.openRegular("manifest.json", mode: 0o444),
              let bytes = try file.read(upToCount: DesktopAppManifest.maxBytes + 1),
              DesktopAppRules.digest(bytes) == digest else { throw DesktopAppError.invalidArtifact }
        let manifest: DesktopAppManifest
        if let selection {
            manifest = try DesktopAppManifest.verify(bytes, app: selection.app, variant: selection.variant)
        } else {
            manifest = try DesktopAppManifest.decode(bytes)
        }
        var names: Set<Data> = [Data("manifest.json".utf8)]
        for package in manifest.packages {
            guard let hash = package.sha256, let size = package.size else { throw DesktopAppError.invalidArtifact }
            let name = hash + ".deb"
            guard let file = try directory.openRegular(name, mode: 0o444),
                  try PluginFiles.stat(file.fileDescriptor).st_size == size else { throw DesktopAppError.invalidArtifact }
            names.insert(Data(name.utf8))
        }
        guard try Set(directory.names(limit: names.count)) == names else { throw DesktopAppError.invalidArtifact }
        return BundleLease(directory: directory, manifest: manifest)
    }

    func checkHostDiskSpace(_ url: URL, bytes: UInt64,
                            target: DesktopSpaceFailure.HostTarget = .accountDisk) throws {
        if let hostSpaceOverride {
            try hostSpaceOverride(target, bytes)
            return
        }
        try Self.requireDiskSpace(url, bytes: bytes, target: target)
    }

    static func requireDiskSpace(_ disk: URL, bytes: UInt64,
                                 target: DesktopSpaceFailure.HostTarget = .accountDisk) throws {
        let fd = open(disk.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw DesktopSpaceFailure.checkFailed(target: .host(target, requiredBytes: bytes))
        }
        defer { close(fd) }
        try requireSpace(at: fd, bytes: bytes, target: target)
    }

    private static func requireSpace(at fd: Int32, bytes: UInt64,
                                     target: DesktopSpaceFailure.HostTarget) throws {
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0 else {
            throw DesktopSpaceFailure.checkFailed(target: .host(target, requiredBytes: bytes))
        }
        let type = withUnsafeBytes(of: &fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let (available, overflow) = fs.f_bavail.multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        try evaluateHostSpace(fsType: type, availableBytes: overflow ? nil : available,
                              requiredBytes: bytes, target: target)
    }

    static func evaluateHostSpace(fsType: String, availableBytes: UInt64?, requiredBytes: UInt64,
                                  target: DesktopSpaceFailure.HostTarget) throws {
        guard fsType == "apfs", let availableBytes else {
            throw DesktopSpaceFailure.checkFailed(target: .host(target, requiredBytes: requiredBytes))
        }
        guard availableBytes >= requiredBytes else {
            throw DesktopSpaceFailure.macSpace(requiredBytes: requiredBytes, target: target)
        }
    }

    private static func spaceBudget(new: DesktopAppManifest, coexisting old: DesktopAppManifest?) throws -> DesktopSpaceBudget {
        do {
            return try DesktopSpaceBudget(new: new, coexisting: old)
        } catch DesktopAppError.insufficientSpace {
            throw DesktopSpaceFailure.checkFailed(target: .host(.accountDisk, requiredBytes: minimumHostBytes))
        }
    }

    static let minimumHostBytes = DesktopSpaceBudget.minimumBytes + DesktopSpaceBudget.hostHeadroomBytes

    static func hostRequiredBytes(_ bytes: UInt64, target: DesktopSpaceFailure.HostTarget) throws -> UInt64 {
        try sumSpace(bytes, DesktopSpaceBudget.hostHeadroomBytes, target: target)
    }

    private static func sumSpace(_ lhs: UInt64, _ rhs: UInt64,
                                 target: DesktopSpaceFailure.HostTarget) throws -> UInt64 {
        do {
            return try DesktopSpaceBudget.sum(lhs, rhs)
        } catch DesktopAppError.insufficientSpace {
            throw DesktopSpaceFailure.checkFailed(target: .host(target, requiredBytes: lhs))
        }
    }
}
