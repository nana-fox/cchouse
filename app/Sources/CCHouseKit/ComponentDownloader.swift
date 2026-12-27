import CCHCore
import CryptoKit
import Darwin
import Foundation
import os

struct ComponentDownloader: ComponentDownloaderProtocol {
    struct SourceFailure: Equatable, Sendable {
        enum Category: Equatable, Sendable {
            case transientNetwork
            case checksumMismatch
            case permanentHTTP
            case protocolOrSecurity
        }

        let host: String
        let statusOrReason: String
        let category: Category

        init(host: String, statusOrReason: String, category: Category? = nil) {
            self.host = host
            self.statusOrReason = statusOrReason
            self.category = category ?? Self.inferCategory(from: statusOrReason)
        }

        private static func inferCategory(from reason: String) -> Category {
            if reason == "SHA-256 校验失败" || reason == "文件大小不符" { return .checksumMismatch }
            if reason == "重定向未通过安全检查" || reason == "响应无效" || reason == "Content-Range 无效" { return .protocolOrSecurity }
            if reason.hasPrefix("HTTP "), let code = Int(reason.dropFirst(5)) {
                return (code == 408 || code == 429 || (500...599).contains(code)) ? .transientNetwork : .permanentHTTP
            }
            return .transientNetwork
        }
    }

    enum Failure: LocalizedError, Equatable {
        case insufficientDiskSpace(required: UInt64, available: UInt64)
        case invalidSize
        case invalidCacheEntry
        case invalidPackagesIndex
        case sourcesExhausted([SourceFailure])

        /// True only when at least one source failed due to a transient transport or server issue
        /// (never when every mirror returned bad checksums, permanent HTTP errors, or invalid redirects).
        var isTransientNetworkFailure: Bool {
            guard case .sourcesExhausted(let failures) = self, !failures.isEmpty else { return false }
            return failures.contains { $0.category == .transientNetwork }
        }

        var errorDescription: String? {
            switch self {
            case .insufficientDiskSpace(let required, let available):
                return "磁盘空间不足。需要 \(Self.gb(required)) GB，当前可用 \(Self.gb(available)) GB。"
            case .invalidSize: return "组件大小超出支持范围。"
            case .invalidCacheEntry: return "下载缓存包含无法使用的文件或目录。"
            case .invalidPackagesIndex: return "App 内置的软件包索引缺失或校验失败。"
            case .sourcesExhausted(let failures):
                let detail = failures.map { "\($0.host)（\($0.statusOrReason)）" }.joined(separator: "、")
                return "所有下载源均不可用。\n\(detail)"
            }
        }

        private static func gb(_ bytes: UInt64) -> String {
            let billion: UInt64 = 1_000_000_000
            return "\(bytes / billion)." + String(format: "%09llu", bytes % billion)
        }
    }

    private struct Source: Sendable {
        let url: URL
        let allowedHosts: [String]
        var snapshotLimit: Int? = nil

        var permit: DownloadCoordination.Permit { snapshotLimit.map { .snapshot($0) } ?? .ordinary }

        static func mirrors(_ mirrors: [MirrorSource], path: String) -> [Self] {
            mirrors.map { Self(url: $0.baseURL.appendingPathComponent(path), allowedHosts: $0.allowedHosts) }
        }

        static func snapshot(_ mirror: SnapshotMirror, package: DebPackage) -> Self {
            // The spike's origin is snapshot.debian.org/archive. A manifest can also supply
            // the bare official origin or an archive root on another host.
            var base = mirror.baseURL
            if base.host?.lowercased() == "snapshot.debian.org", base.path.isEmpty || base.path == "/" {
                base.appendPathComponent("archive", isDirectory: true)
            }
            let archive = package.archive == .debianMain ? "debian" : "debian-security"
            return Self(url: base.appendingPathComponent(archive).appendingPathComponent(mirror.timestamp)
                .appendingPathComponent(package.poolPath), allowedHosts: mirror.allowedHosts,
                snapshotLimit: mirror.maxConcurrency)
        }
    }

    private struct Artifact: Sendable {
        let hash: String
        let size: UInt64
        var canResume: Bool { size > 20_000_000 }
    }

    private struct Component: Sendable {
        let artifact: Artifact
        let sources: [Source]
        var bundledFile: URL? = nil
    }

    private static let coordination = DownloadCoordination()
    private let paths: CCHPaths
    private let resources: URL?
    private let transport: ComponentTransport
    private let freeBytes: @Sendable (URL) throws -> UInt64

    init(paths: CCHPaths, resources: URL? = Bundle.main.resourceURL) {
        self.paths = paths
        self.resources = resources
        self.transport = ComponentTransport()
        self.freeBytes = { try ComponentFiles.availableBytes(at: $0) }
    }

    #if DEBUG
    /// Validated HTTPS fixture URLs are routed to a loopback origin after the URL policy runs.
    init(paths: CCHPaths, resources: URL, loopbackOriginForTesting: URL,
         freeBytes: @escaping @Sendable (URL) throws -> UInt64 = { _ in .max }) {
        precondition(loopbackOriginForTesting.scheme == "http" && loopbackOriginForTesting.host == "127.0.0.1")
        self.paths = paths
        self.resources = resources
        self.transport = ComponentTransport(loopbackOriginForTesting: loopbackOriginForTesting)
        self.freeBytes = freeBytes
    }
    #endif

    func prepareSystemComponents(
        _ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
    ) async throws -> PreparedSystemComponents {
        try preflight(manifest)
        guard let index = resources?.appendingPathComponent(manifest.packagesIndex.resource),
              let indexSize = try? ComponentFiles.size(of: index), indexSize > 0 else {
            throw Failure.invalidPackagesIndex
        }
        let image = manifest.debianImage
        let mirrors = manifest.mirrors
        let components = [
            Component(artifact: Artifact(hash: image.sha256, size: image.sizeBytes),
                      sources: Source.mirrors(mirrors.debianCloud, path: image.relativePath)),
            Component(artifact: Artifact(hash: manifest.packagesIndex.sha256, size: indexSize),
                      sources: [], bundledFile: index),
        ] + debComponents(manifest.debPackages, manifest: manifest)
        let prepared = try await prepareComponents(components, lastSourceRetry: .lastMirror, progress: progress)
        let packages = Dictionary(uniqueKeysWithValues: zip(manifest.debPackages.map(\.filename), prepared.dropFirst(2)))
        return PreparedSystemComponents(debianImage: prepared[0], packagesIndex: prepared[1], debPackages: packages)
    }

    /// Account maintenance needs neither the base image nor its full staging space.
    func prepareUpgradePackages(_ upgrade: AccountUpgrade, allowDownload: Bool) async throws -> Bool {
        try upgrade.manifest.validate()
        guard upgrade.browserTarget != nil else { throw ProvisioningError.invalidComponents }
        let components = debComponents(upgrade.packages, manifest: upgrade.manifest)
        // AccountUpgrade already retries transport failures and rechecks pause between attempts.
        let files = try await prepareComponents(components, allowDownload: allowDownload,
                                                lastSourceRetry: .throttling) { _ in }
        return files.count == components.count
    }

    private func debComponents(_ packages: [DebPackage], manifest: RuntimeManifest) -> [Component] {
        let mirrors = manifest.mirrors
        return packages.map { package in
            let ordered = package.archive == .debianMain ? mirrors.debianMain : mirrors.debianSecurity
            return Component(artifact: Artifact(hash: package.sha256, size: package.sizeBytes),
                             sources: Source.mirrors(ordered, path: package.poolPath)
                                 + [.snapshot(mirrors.snapshot, package: package)])
        }
    }

    private func prepareComponents(
        _ components: [Component], allowDownload: Bool = true, lastSourceRetry: RetryPolicy,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
    ) async throws -> [URL] {
        let sizes = components.map(\.artifact.size)
        let total = try sizes.reduce(UInt64(0)) { sum, size in
            let (next, overflow) = sum.addingReportingOverflow(size)
            guard !overflow, size <= UInt64(Int64.max) else { throw Failure.invalidSize }
            return next
        }

        return try await withCache(components.map(\.artifact.hash)) {
            var files = [URL?](repeating: nil, count: components.count)
            for (index, component) in components.enumerated() {
                files[index] = try await cached(component.artifact)
            }
            if !allowDownload, files.contains(nil) { return [] }
            let tracker = PreparationProgress(total: total, budgets: sizes,
                                              cached: files.map { $0 != nil },
                                              partial: components.map { partialBytes($0.artifact) },
                                              callback: progress)
            return try await tracker.run { [files] in
                try await withThrowingTaskGroup(of: (Int, URL).self, returning: [URL].self) { group in
                    var results = files
                    for (index, component) in components.enumerated() where files[index] == nil {
                        group.addTask { (index, try await prepare(component, tracker: tracker, index: index,
                                                                  lastSourceRetry: lastSourceRetry)) }
                    }
                    for try await (index, file) in group { results[index] = file }
                    return results.compactMap { $0 }
                }
            }
        }
    }

    func prepareClaudeCode(
        _ manifest: RuntimeManifest,
        progress: @escaping @Sendable (ComponentDownloadProgress) -> Void
    ) async throws -> PreparedClaudeComponent {
        try preflight(manifest)
        let pinned = manifest.claudeCode
        let compressed = Artifact(hash: pinned.zstSHA256, size: pinned.zstSizeBytes)
        let raw = Artifact(hash: pinned.rawSHA256, size: pinned.rawSizeBytes)
        // Either representation can finish this preparation. Reserve a fixed byte budget that
        // can cover both choices, and credit the full budget once either file is verified.
        let budget = max(compressed.size, raw.size)
        guard budget <= UInt64(Int64.max) else { throw Failure.invalidSize }
        return try await withCache([compressed.hash, raw.hash]) {
            let compressedFile = try await cached(compressed)
            let rawFile = compressedFile == nil ? try await cached(raw) : nil
            let cached = compressedFile ?? rawFile
            let tracker = PreparationProgress(total: budget, budgets: [budget],
                                              cached: [cached != nil], partial: [partialBytes(compressed)],
                                              callback: progress)
            return try await tracker.run {
                if let compressedFile { return .zst(compressedFile) }
                if let rawFile { return .raw(rawFile) }
                let zstSource = Source(url: pinned.zstURL, allowedHosts: pinned.allowedHosts)
                var failures: [SourceFailure] = []
                do {
                    return try await .zst(prepare(compressed, from: zstSource, tracker: tracker, index: 0))
                } catch let error as ComponentTransfer.Failure {
                    failures.append(error.diagnostic(for: zstSource.url))
                    guard error.isMissing else { throw Failure.sourcesExhausted(failures) }
                }
                tracker.update(0, stage: .downloading, switching: true, confirmed: false)
                let rawSource = Source(url: pinned.rawURL, allowedHosts: pinned.allowedHosts)
                do {
                    return try await .raw(prepare(raw, from: rawSource, tracker: tracker, index: 0))
                } catch let error as ComponentTransfer.Failure {
                    failures.append(error.diagnostic(for: rawSource.url))
                    throw Failure.sourcesExhausted(failures)
                }
            }
        }
    }

    func garbageCollect(retaining manifest: RuntimeManifest) async throws {
        try manifest.validate()
        let retained = [manifest.debianImage.sha256, manifest.packagesIndex.sha256,
                        manifest.claudeCode.zstSHA256, manifest.claudeCode.rawSHA256] + manifest.debPackages.map(\.sha256)
        try await Self.coordination.collect(in: paths, retaining: Set(retained))
    }

    static func availableBytes(at root: URL) throws -> UInt64 {
        try ComponentFiles.availableBytes(at: root)
    }

    static func hasPartials(in paths: CCHPaths) -> Bool {
        ((try? partialFiles(in: paths)) ?? []).contains { (try? ComponentFiles.size(of: $0)) ?? 0 > 0 }
    }

    static func discardPartials(in paths: CCHPaths) throws {
        for file in try partialFiles(in: paths) {
            try ComponentFiles.remove(file, ignoringDirectories: true)
        }
    }

    private static func partialFiles(in paths: CCHPaths) throws -> [URL] {
        guard try ComponentFiles.isDirectory(paths.downloadsDir),
              try ComponentFiles.isDirectory(paths.downloadsPartDir) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: paths.downloadsPartDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.wholeMatch(of: #/[a-f0-9]{64}\.part/#) != nil }
    }

    private func preflight(_ manifest: RuntimeManifest) throws {
        try manifest.validate()
        try Task.checkCancellation()
        let available = try freeBytes(paths.root)
        guard available >= manifest.requiredFreeBytes else {
            throw Failure.insufficientDiskSpace(required: manifest.requiredFreeBytes, available: available)
        }
    }

    private func withCache<T: Sendable>(_ hashes: [String], operation: @Sendable () async throws -> T) async throws -> T {
        try await Self.coordination.withCache(in: paths, hashes: Set(hashes), operation: operation)
    }

    private func cacheFile(_ artifact: Artifact) -> URL {
        paths.downloadsSHA256Dir.appendingPathComponent(artifact.hash)
    }

    private func partialFile(_ artifact: Artifact) -> URL {
        paths.downloadsPartDir.appendingPathComponent(artifact.hash + ".part")
    }

    private func partialBytes(_ artifact: Artifact) -> UInt64 {
        artifact.canResume ? (try? ComponentFiles.size(of: partialFile(artifact))) ?? 0 : 0
    }

    private func cachePermit(_ artifact: Artifact) -> DownloadCoordination.Permit {
        .artifact(paths.root.resolvingSymlinksInPath().path, artifact.hash)
    }

    private func cached(_ artifact: Artifact) async throws -> URL? {
        try await Self.coordination.withPermit(cachePermit(artifact)) { try verifiedCache(artifact) }
    }

    private func verifiedCache(_ artifact: Artifact) throws -> URL? {
        let file = cacheFile(artifact)
        guard let input = try? ComponentFiles.openRegular(file, flags: O_RDONLY, privateFile: true) else { return nil }
        defer { try? input.close() }
        guard try Self.verify(input, artifact: artifact) else { return nil }
        try ComponentFiles.makePrivate(input)
        return file
    }

    private func prepare(_ component: Component, tracker: PreparationProgress, index: Int,
                         lastSourceRetry: RetryPolicy) async throws -> URL {
        let artifact = component.artifact
        return try await Self.coordination.withPermit(cachePermit(artifact)) {
            if let file = try verifiedCache(artifact) {
                tracker.update(index, stage: .verifying, complete: true, confirmed: true)
                return file
            }
            if let bundledFile = component.bundledFile {
                tracker.update(index, stage: .verifying)
                let file = try cacheBundledFile(bundledFile, artifact: artifact)
                tracker.update(index, stage: .verifying, complete: true, confirmed: true)
                return file
            }
            var failures: [SourceFailure] = []
            for (position, source) in component.sources.enumerated() {
                try Task.checkCancellation()
                if !failures.isEmpty { tracker.update(index, stage: .downloading, switching: true, confirmed: false) }
                do {
                    return try await download(artifact, from: source, tracker: tracker, index: index,
                                              retry: position == component.sources.count - 1 ? lastSourceRetry : .none)
                } catch let error as ComponentTransfer.Failure {
                    failures.append(error.diagnostic(for: source.url))
                }
            }
            throw Failure.sourcesExhausted(failures)
        }
    }

    private func prepare(_ artifact: Artifact, from source: Source, tracker: PreparationProgress,
                         index: Int) async throws -> URL {
        try await Self.coordination.withPermit(cachePermit(artifact)) {
            if let file = try verifiedCache(artifact) {
                tracker.update(index, stage: .verifying, complete: true, confirmed: true)
                return file
            }
            // Each Claude representation has one source. Only a missing zst may select raw.
            return try await download(artifact, from: source, tracker: tracker, index: index, retry: .lastMirror)
        }
    }

    private func cacheBundledFile(_ source: URL, artifact: Artifact) throws -> URL {
        guard let input = try? ComponentFiles.openRegular(source, flags: O_RDONLY) else { throw Failure.invalidPackagesIndex }
        defer { try? input.close() }
        let staged = ComponentFiles.stagingFile(in: paths, hash: artifact.hash)
        let output = try ComponentFiles.openRegular(staged, flags: O_RDWR | O_CREAT | O_EXCL, privateFile: true)
        defer {
            try? output.close()
            try? ComponentFiles.remove(staged)
        }
        guard try Self.verify(input, artifact: artifact, copyingTo: output) else { throw Failure.invalidPackagesIndex }
        return try publish(staged, handle: output, artifact: artifact)
    }

    /// Do not queue behind an in-flight transfer. Check bytes on the open
    /// descriptor, so a concurrent cache hit reapplying mode 0600 cannot
    /// invalidate the read. Staging verifies the private copy again.
    static func browserPackagesCached(_ upgrade: AccountUpgrade) async -> Bool {
        guard upgrade.browserTarget != nil else { return false }
        for package in upgrade.packages {
            let file = upgrade.paths.downloadsSHA256Dir.appendingPathComponent(package.sha256)
            guard let input = try? ComponentFiles.openRegular(file, flags: O_RDONLY, privateFile: true) else { return false }
            defer { try? input.close() }
            let artifact = Artifact(hash: package.sha256, size: package.sizeBytes)
            guard (try? verify(input, artifact: artifact)) == true else { return false }
        }
        return true
    }

    private static func verify(_ input: FileHandle, artifact: Artifact, copyingTo output: FileHandle? = nil) throws -> Bool {
        guard try ComponentFiles.size(of: input) == artifact.size else { return false }
        try input.seek(toOffset: 0)
        var digest = SHA256()
        var bytes: UInt64 = 0
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            guard UInt64(chunk.count) <= artifact.size - bytes else { return false }
            bytes += UInt64(chunk.count)
            digest.update(data: chunk)
            try output?.write(contentsOf: chunk)
        }
        return bytes == artifact.size && digest.finalize().map { String(format: "%02x", $0) }.joined() == artifact.hash
    }

    private func publish(_ staged: URL, handle: FileHandle, artifact: Artifact) throws -> URL {
        try Task.checkCancellation()
        try ComponentFiles.makePrivate(handle)
        try handle.synchronize()
        let destination = cacheFile(artifact)
        guard rename(staged.path, destination.path) == 0 else { throw ComponentFiles.posixError() }
        return destination
    }

    private enum RetryPolicy { case none, throttling, lastMirror }

    private func download(_ artifact: Artifact, from source: Source, tracker: PreparationProgress,
                          index: Int, retry: RetryPolicy) async throws -> URL {
        // Small artifacts may resume within this source, but never leave a durable partial.
        let staged = artifact.canResume
            ? partialFile(artifact)
            : ComponentFiles.stagingFile(in: paths, hash: artifact.hash)
        if !artifact.canResume { try ComponentFiles.remove(partialFile(artifact)) }
        defer { if !artifact.canResume { try? ComponentFiles.remove(staged) } }
        var retries = 0
        while true {
            try Task.checkCancellation()
            do {
                // Open the file only after admission. The locked manifest can queue hundreds
                // of packages, and waiting for a source slot must not consume a descriptor.
                let file = try await Self.coordination.withPermit(source.permit) {
                    try await downloadAttempt(artifact, from: source, staged: staged, tracker: tracker, index: index)
                }
                if let file { return file }
            } catch let error as ComponentTransfer.Failure {
                try Task.checkCancellation()
                guard retry != .none, retries < 2 else { throw error }
                let retryAfter: TimeInterval
                switch error {
                case .http(let status, let delay) where status == 429 || status == 503:
                    retryAfter = delay
                case .transport(let code) where retry == .lastMirror &&
                    TransientNetworkRetry.retryableURLErrorCodes.contains(URLError.Code(rawValue: code)):
                    retryAfter = 0
                default: throw error
                }
                let backoff = pow(2, Double(retries)) * Double.random(in: 0.25...0.5)
                try await Task.sleep(for: .seconds(max(backoff, retryAfter)))
                retries += 1
            }
        }
    }

    /// A nil result requests a fresh GET after the origin refused the range.
    private func downloadAttempt(_ artifact: Artifact, from source: Source, staged: URL,
                                 tracker: PreparationProgress, index: Int) async throws -> URL? {
        let handle = try ComponentFiles.openStaging(staged)
        defer { try? handle.close() }

        var start = try ComponentFiles.size(of: handle)
        if start == artifact.size {
            tracker.update(index, stage: .verifying, confirmed: false)
            if try Self.verify(handle, artifact: artifact) {
                let result = try publish(staged, handle: handle, artifact: artifact)
                tracker.update(index, stage: .verifying, complete: true, confirmed: true)
                return result
            }
        }
        if start >= artifact.size {
            try handle.truncate(atOffset: 0)
            start = 0
        }
        tracker.update(index, stage: .downloading, confirmed: start == 0)
        do {
            try await transport.transfer(from: source.url, allowedHosts: source.allowedHosts, to: handle,
                                         start: start, size: artifact.size) { bytes, payloadBytes in
                tracker.update(index, stage: .downloading, received: bytes, payload: payloadBytes, confirmed: true)
            }
            tracker.update(index, stage: .verifying, confirmed: true)
            guard try Self.verify(handle, artifact: artifact) else { throw ComponentTransfer.Failure.checksum }
            let file = try publish(staged, handle: handle, artifact: artifact)
            tracker.update(index, stage: .verifying, complete: true, confirmed: true)
            return file
        } catch let error as ComponentTransfer.Failure {
            try Task.checkCancellation()
            if error.discardPartial {
                try handle.truncate(atOffset: 0)
                if start != 0, error.canResetRange { return nil }
            }
            throw error
        }
    }
}

private actor DownloadCoordination {
    enum Permit: Sendable, Equatable {
        case artifact(String, String)
        case ordinary
        case snapshot(Int)
    }

    private struct Waiter {
        let id: UUID
        let permit: Permit
        let continuation: CheckedContinuation<Void, Error>
    }

    private var running: [UUID: Permit] = [:]
    private var waiting: [Waiter] = []
    private var activeHashes: [String: [String: Int]] = [:]

    func withCache<T: Sendable>(in paths: CCHPaths, hashes: Set<String>,
                                operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        try DataLayout.prepare(paths.root)
        try ComponentFiles.ensureCacheDirectories(in: paths)
        let root = paths.root.resolvingSymlinksInPath().path
        for hash in hashes { activeHashes[root, default: [:]][hash, default: 0] += 1 }
        defer {
            for hash in hashes {
                if activeHashes[root]?[hash] == 1 { activeHashes[root]?.removeValue(forKey: hash) }
                else { activeHashes[root]?[hash]? -= 1 }
            }
            if activeHashes[root]?.isEmpty == true { activeHashes.removeValue(forKey: root) }
        }
        return try await operation()
    }

    func collect(in paths: CCHPaths, retaining hashes: Set<String>) throws {
        try Task.checkCancellation()
        if let refusal = DataLayout.check(paths.root) { throw refusal }
        let active = activeHashes[paths.root.resolvingSymlinksInPath().path] ?? [:]
        for (dir, suffix) in [(paths.downloadsSHA256Dir, ""), (paths.downloadsPartDir, ".part")] {
            guard try ComponentFiles.isDirectory(paths.downloadsDir), try ComponentFiles.isDirectory(dir) else { continue }
            for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                let name = file.lastPathComponent
                let hash = name.hasSuffix(suffix) ? String(name.dropLast(suffix.count)) : name
                // Staging files for small payloads are exclusive to the active operation and
                // carry the hash so GC can also recover them after process exit.
                let reference = hash.split(separator: ".", maxSplits: 1).first.map(String.init) ?? hash
                guard active[reference] == nil, !hashes.contains(hash) else { continue }
                try ComponentFiles.remove(file, ignoringDirectories: true)
            }
        }
    }

    func withPermit<T: Sendable>(_ permit: Permit, operation: @Sendable () async throws -> T) async throws -> T {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiting.append(Waiter(id: id, permit: permit, continuation: continuation))
                    admitWaiters()
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        defer {
            running.removeValue(forKey: id)
            admitWaiters()
        }
        try Task.checkCancellation()
        return try await operation()
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        admitWaiters()
    }

    private func admitWaiters() {
        var blockedSnapshot = false
        waiting = waiting.filter { waiter in
            // A pending lower limit gets the next snapshot slot once existing requests drain.
            if case .snapshot = waiter.permit {
                if blockedSnapshot { return true }
                blockedSnapshot = !canAdmit(waiter.permit)
                if blockedSnapshot { return true }
            } else if !canAdmit(waiter.permit) {
                return true
            }
            running[waiter.id] = waiter.permit
            waiter.continuation.resume()
            return false
        }
    }

    private func canAdmit(_ permit: Permit) -> Bool {
        switch permit {
        case .artifact:
            return !running.values.contains(permit)
        case .ordinary:
            return running.values.filter { $0 == .ordinary }.count < 4
        case .snapshot(let limit):
            let limits = running.values.compactMap { permit -> Int? in
                if case .snapshot(let limit) = permit { return limit }
                return nil
            }
            return limits.count < min(limit, limits.min() ?? limit)
        }
    }
}

enum ComponentFiles {
    static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    static func availableBytes(at root: URL, importantUsage: (URL) -> Int64? = importantUsageBytes,
                               volumeFree: (URL) throws -> UInt64 = volumeFreeBytes) throws -> UInt64 {
        // A first run can preflight an absent root using the nearest existing parent.
        var directory = root
        while !FileManager.default.fileExists(atPath: directory.path), directory.path != "/" {
            directory.deleteLastPathComponent()
        }
        // Volumes mounted with nobrowse and network shares report zero even when they have room.
        if let bytes = importantUsage(directory), bytes > 0 {
            return UInt64(bytes)
        }
        return try volumeFree(directory)
    }

    static func importantUsageBytes(_ directory: URL) -> Int64? {
        (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    static func volumeFreeBytes(_ directory: URL) throws -> UInt64 {
        var info = statfs()
        guard statfs(directory.path, &info) == 0 else { throw posixError() }
        let (bytes, overflow) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        return overflow ? .max : bytes
    }

    static func ensureCacheDirectories(in paths: CCHPaths) throws {
        for url in [paths.downloadsDir, paths.downloadsPartDir, paths.downloadsSHA256Dir] {
            if mkdir(url.path, 0o700) != 0, errno != EEXIST { throw posixError() }
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw ComponentDownloader.Failure.invalidCacheEntry }
            defer { close(fd) }
            guard fchmod(fd, 0o700) == 0 else { throw posixError() }
        }
    }

    static func isDirectory(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw ComponentDownloader.Failure.invalidCacheEntry }
            return true
        }
        if errno == ENOENT { return false }
        throw posixError()
    }

    static func openRegular(_ url: URL, flags: Int32, privateFile: Bool = false) throws -> FileHandle {
        let fd = open(url.path, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, !privateFile || info.st_nlink == 1 else {
            throw ComponentDownloader.Failure.invalidCacheEntry
        }
        return handle
    }

    static func openStaging(_ url: URL) throws -> FileHandle {
        let handle: FileHandle
        do {
            handle = try openRegular(url, flags: O_RDWR | O_CREAT, privateFile: true)
        } catch POSIXError.ELOOP {
            try remove(url)
            handle = try openRegular(url, flags: O_RDWR | O_CREAT | O_EXCL, privateFile: true)
        } catch ComponentDownloader.Failure.invalidCacheEntry {
            try remove(url)
            handle = try openRegular(url, flags: O_RDWR | O_CREAT | O_EXCL, privateFile: true)
        }
        try makePrivate(handle)
        return handle
    }

    static func stagingFile(in paths: CCHPaths, hash: String) -> URL {
        paths.downloadsPartDir.appendingPathComponent("\(hash).\(UUID().uuidString).tmp")
    }

    static func makePrivate(_ handle: FileHandle) throws {
        guard fchmod(handle.fileDescriptor, 0o600) == 0 else { throw posixError() }
    }

    static func size(of url: URL) throws -> UInt64 {
        let handle = try openRegular(url, flags: O_RDONLY)
        defer { try? handle.close() }
        return try size(of: handle)
    }

    static func size(of handle: FileHandle) throws -> UInt64 {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { throw posixError() }
        return UInt64(info.st_size)
    }

    static func remove(_ url: URL, ignoringDirectories: Bool = false) throws {
        if unlink(url.path) == 0 || errno == ENOENT { return }
        if ignoringDirectories, try isDirectory(url) { return }
        throw posixError()
    }
}

private final class PreparationProgress: @unchecked Sendable {
    private struct Entry {
        var reported: UInt64
        let budget: UInt64
        var confirmed: Bool
    }

    // Hold the lock through callback delivery so close() also drains a delivery that has started.
    // The callback can synchronously cancel the preparation that is delivering it.
    private let lock = NSRecursiveLock()
    private let total: UInt64
    private let callback: @Sendable (ComponentDownloadProgress) -> Void
    private var entries: [Entry]
    private var completed: UInt64
    private var closed = false
    private var receivedSinceSample: UInt64 = 0
    private var sampleTime = ProcessInfo.processInfo.systemUptime
    private var rate: Double = 0

    init(total: UInt64, budgets: [UInt64], cached: [Bool], partial: [UInt64],
         callback: @escaping @Sendable (ComponentDownloadProgress) -> Void) {
        self.total = total
        self.callback = callback
        entries = budgets.indices.map { index in
            // Only a verified file reaches its full budget.
            Entry(reported: cached[index] ? budgets[index] : min(partial[index], budgets[index] - 1),
                  budget: budgets[index], confirmed: cached[index] || partial[index] == 0)
        }
        completed = entries.reduce(0) { $0 + $1.reported }
    }

    func run<T>(_ operation: () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            defer { close() }
            try Task.checkCancellation()
            update(nil, stage: .checkingCache)
            let result = try await operation()
            try Task.checkCancellation()
            return result
        } onCancel: { close() }
    }

    private func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
    }

    func update(_ index: Int?, stage: ComponentDownloadStage, received: UInt64 = 0, payload: Int = 0,
                complete: Bool = false, switching: Bool = false, confirmed: Bool? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        if let index {
            let entry = entries[index]
            // A restart or source switch must not make the aggregate run backwards.
            let next = complete ? entry.budget : max(entry.reported, min(received, entry.budget - 1))
            completed += next - entry.reported
            entries[index].reported = next
            if let confirmed { entries[index].confirmed = confirmed }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if payload > 0 {
            receivedSinceSample += UInt64(payload)
            guard now - sampleTime >= 0.25 else { return }
            rate = Double(receivedSinceSample) / (now - sampleTime)
            receivedSinceSample = 0
            sampleTime = now
        } else if switching || now - sampleTime >= 1 || completed == total {
            rate = 0
            receivedSinceSample = 0
            sampleTime = now
        }
        callback(ComponentDownloadProgress(stage: stage, totalBytes: total, completedBytes: completed,
                                           bytesPerSecond: rate, isSwitchingSource: switching,
                                           isResumeProgressConfirmed: entries.allSatisfy(\.confirmed)))
    }
}

private struct ComponentTransport: Sendable {
    #if DEBUG
    var loopbackOriginForTesting: URL? = nil
    #endif

    func requestURL(_ url: URL, allowedHosts: [String]) -> URL? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.port == nil || parts.port == 443,
              parts.user == nil, parts.password == nil, let host = parts.host,
              allowedHosts.contains(where: { $0.caseInsensitiveCompare(host) == .orderedSame }) else {
            return nil
        }
        #if DEBUG
        if let loopbackOriginForTesting,
           var mapped = URLComponents(url: loopbackOriginForTesting, resolvingAgainstBaseURL: false) {
            mapped.percentEncodedPath = "/" + host.lowercased() + parts.percentEncodedPath
            mapped.percentEncodedQuery = parts.percentEncodedQuery
            return mapped.url
        }
        #endif
        return url
    }

    func acceptsResponseURL(_ url: URL?, allowedHosts: [String]) -> Bool {
        guard let url else { return false }
        #if DEBUG
        if let loopbackOriginForTesting {
            return url.scheme == "http" && url.host == loopbackOriginForTesting.host && url.port == loopbackOriginForTesting.port
        }
        #endif
        return requestURL(url, allowedHosts: allowedHosts) != nil
    }

    func transfer(from url: URL, allowedHosts: [String], to file: FileHandle, start: UInt64, size: UInt64,
                  progress: @escaping @Sendable (UInt64, Int) -> Void) async throws {
        guard let url = requestURL(url, allowedHosts: allowedHosts) else { throw ComponentTransfer.Failure.redirect }
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if start > 0 { request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30 * 60
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let taskState = OSAllocatedUnfairLock(initialState: TransferTask.waiting)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let delegate = ComponentTransfer(transport: self, allowedHosts: allowedHosts, file: file,
                                                 start: start, size: size, progress: progress, completion: continuation)
                let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                let task = session.dataTask(with: request)
                let cancelled = taskState.withLock { state in
                    if case .cancelled = state { return true }
                    state = .running(task)
                    return false
                }
                if cancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            let task = taskState.withLock { state -> URLSessionDataTask? in
                defer { state = .cancelled }
                if case .running(let task) = state { return task }
                return nil
            }
            task?.cancel()
        }
        try Task.checkCancellation()
    }

    private enum TransferTask {
        case waiting
        case running(URLSessionDataTask)
        case cancelled
    }
}

/// URLSession calls these methods on a private serial delegate queue. Stream into the verified
/// descriptor and resume the awaiting task only after the final delegate callback has run.
private final class ComponentTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Error {
        case http(Int, retryAfter: TimeInterval)
        case redirect
        case response
        case range
        case length
        case checksum
        case transport(Int)

        var isMissing: Bool {
            switch self { case .http(404, _), .http(410, _): return true; default: return false }
        }

        var canResetRange: Bool {
            switch self { case .http(416, _), .range: return true; default: return false }
        }

        var discardPartial: Bool {
            switch self {
            case .length, .checksum: return true
            default: return canResetRange
            }
        }

        func diagnostic(for source: URL) -> ComponentDownloader.SourceFailure {
            let reason: String
            let category: ComponentDownloader.SourceFailure.Category
            switch self {
            case .http(let status, _):
                reason = "HTTP \(status)"
                category = (status == 408 || status == 429 || (500...599).contains(status))
                    ? .transientNetwork : .permanentHTTP
            case .redirect:
                reason = "重定向未通过安全检查"
                category = .protocolOrSecurity
            case .response:
                reason = "响应无效"
                category = .protocolOrSecurity
            case .range:
                reason = "Content-Range 无效"
                category = .protocolOrSecurity
            case .length:
                reason = "文件大小不符"
                category = .checksumMismatch
            case .checksum:
                reason = "SHA-256 校验失败"
                category = .checksumMismatch
            case .transport(let code):
                reason = "下载中断（\(code)）"
                category = .transientNetwork
            }
            return .init(host: source.host?.lowercased() ?? "未知主机", statusOrReason: reason, category: category)
        }
    }

    private let transport: ComponentTransport
    private let allowedHosts: [String]
    private let file: FileHandle
    private let start: UInt64
    private let size: UInt64
    private let progress: @Sendable (UInt64, Int) -> Void
    private let completion: CheckedContinuation<Void, Error>
    private var failure: Error?
    private var received: UInt64 = 0

    init(transport: ComponentTransport, allowedHosts: [String], file: FileHandle, start: UInt64, size: UInt64,
         progress: @escaping @Sendable (UInt64, Int) -> Void, completion: CheckedContinuation<Void, Error>) {
        self.transport = transport
        self.allowedHosts = allowedHosts
        self.file = file
        self.start = start
        self.size = size
        self.progress = progress
        self.completion = completion
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Check the Location too, in case URLSession normalized it before creating the request.
        guard let location = response.value(forHTTPHeaderField: "Location"),
              let locationURL = URL(string: location, relativeTo: response.url)?.absoluteURL,
              transport.requestURL(locationURL, allowedHosts: allowedHosts) != nil,
              let url = request.url, let destination = transport.requestURL(url, allowedHosts: allowedHosts) else {
            failure = Failure.redirect
            completionHandler(nil)
            return
        }
        var redirected = request
        redirected.url = destination
        redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if start > 0 { redirected.setValue("bytes=\(start)-", forHTTPHeaderField: "Range") }
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            if let failure { throw failure }
            guard let http = response as? HTTPURLResponse,
                  transport.acceptsResponseURL(http.url, allowedHosts: allowedHosts) else { throw Failure.response }
            switch http.statusCode {
            case 200:
                // Reset only after the origin has confirmed that this is a full response.
                try file.truncate(atOffset: 0)
            case 206:
                let expected = "bytes \(start)-\(size - 1)/\(size)"
                guard start > 0, http.value(forHTTPHeaderField: "Content-Range")?.lowercased() == expected else {
                    throw Failure.range
                }
                received = start
            default:
                throw Failure.http(http.statusCode, retryAfter: Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After")))
            }
            if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" {
                throw Failure.response
            }
            let length = http.expectedContentLength
            guard length < 0 || UInt64(length) == size - received else { throw Failure.length }
            try file.seek(toOffset: received)
            progress(received, 0)
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard UInt64(data.count) <= size - received else { throw Failure.length }
            try file.write(contentsOf: data)
            received += UInt64(data.count)
            progress(received, data.count)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if let failure {
            completion.resume(throwing: failure)
        } else if let error {
            let urlError = error as NSError
            let code = urlError.domain == NSURLErrorDomain ? urlError.code : URLError.unknown.rawValue
            completion.resume(throwing: Failure.transport(code))
        } else if received != size {
            // A short body with no declared length can still be continued on a range-capable source.
            completion.resume(throwing: Failure.transport(URLError.networkConnectionLost.rawValue))
        } else {
            completion.resume()
        }
    }

    private static func retryAfter(_ header: String?) -> TimeInterval {
        guard let value = header?.trimmingCharacters(in: .whitespaces) else { return 0 }
        if let seconds = UInt64(value) { return min(Double(seconds), 5) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return 0 }
        return min(max(0, date.timeIntervalSinceNow), 5)
    }
}
