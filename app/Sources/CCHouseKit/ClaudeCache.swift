import CCHCore
import Combine
import CryptoKit
import Darwin
import Foundation
import os

@MainActor
final class ClaudeCache: ObservableObject {
    enum State: Equatable, Sendable {
        case idle
        case working(title: String, detail: String?, fraction: Double?)
        case failed(String, detail: String?)
    }

    @Published private(set) var installedVersion: String?
    @Published private(set) var state: State = .idle

    var isInstalled: Bool { installedVersion != nil }
    var isWorking: Bool { if case .working = state { return true }; return false }

    /// Updates still own the download button, but only a first install must hold up other work.
    var blocksUse: Bool { isWorking && !isInstalled }

    private let paths: CCHPaths
    private let configuration: URLSessionConfiguration
    private let retryDelays: [Duration]
    private var work: Task<Void, Never>?
    private var operation: UUID?
    private var completions: [(Bool) -> Void] = []

    convenience init(paths: CCHPaths) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 15 * 60
        self.init(paths: paths, configuration: config)
    }

    init(paths: CCHPaths, configuration: URLSessionConfiguration,
         retryDelays: [Duration] = TransientNetworkRetry.defaultDelays) {
        self.paths = paths
        self.configuration = configuration
        self.retryDelays = retryDelays
        refresh()
    }

    func refresh() {
        installedVersion = ClaudeCacheStorage.current(in: paths)
    }

    #if DEBUG
    func setStateForTesting(_ newState: State) { state = newState }
    #endif

    func installPinned(_ artifact: PreparedClaudeComponent, manifest: ClaudeCodePinned) async throws {
        defer { refresh() }
        try await ClaudeCacheStorage.installPinned(artifact, manifest: manifest, in: paths)
    }

    func ensureLatest(forceCheck: Bool = true, onDone: ((Bool) -> Void)? = nil) {
        if let onDone { completions.append(onDone) }
        start(forceCheck: forceCheck, pinned: nil)
    }

    func updateIfOlder(than pinned: ClaudeCodePinned, availableBytes: UInt64?) {
        guard let installedVersion, ClaudeCacheStorage.isOlder(installedVersion, than: pinned.version) else { return }
        // Avoid pushing the data volume below the VM start / account creation reserve.
        guard let bytes = availableBytes else { return }
        guard bytes >= HostDiskSpaceGuard.criticalBytes,
              pinned.rawSizeBytes <= bytes - HostDiskSpaceGuard.criticalBytes,
              pinned.zstSizeBytes <= bytes - HostDiskSpaceGuard.criticalBytes - pinned.rawSizeBytes else {
            state = .failed("空间不足，仍可使用 \(installedVersion)", detail: nil)
            return
        }
        start(forceCheck: false, pinned: pinned)
    }

    private func start(forceCheck: Bool, pinned: ClaudeCodePinned?) {
        guard work == nil else { return }
        let id = UUID()
        operation = id
        let update: @MainActor @Sendable (State) -> Void = { [weak self] state in
            guard let self, self.operation == id, self.work?.isCancelled == false else { return }
            self.state = state
        }
        work = Task { [weak self, paths, configuration, retryDelays] in
            let result: Result<Void, Error>
            do {
                try await ClaudeCacheInstaller.install(paths: paths, configuration: configuration,
                                                       forceCheck: forceCheck, pinned: pinned, retryDelays: retryDelays) { state in
                    if pinned == nil { Task { @MainActor in update(state) } }
                }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            self?.finish(result)
        }
        state = .working(title: pinned == nil ? "正在检查 Claude Code" : "正在后台更新 Claude Code",
                         detail: pinned?.version, fraction: nil)
    }

    func cancel() { work?.cancel() }
    func waitUntilStopped() async { await work?.value }

    func clearError() {
        if case .failed = state { state = .idle }
    }

    private func finish(_ result: Result<Void, Error>) {
        let cancelled = work?.isCancelled == true
        operation = nil
        refresh()
        let succeeded: Bool
        switch result {
        case .success:
            succeeded = true
            state = .idle
        case .failure(let error):
            succeeded = false
            let message = installedVersion.map { "更新失败，仍可使用 \($0)" } ?? "无法准备 Claude Code"
            state = cancelled ? .idle : .failed(message, detail: error.localizedDescription)
        }
        let callbacks = completions
        completions.removeAll()
        work = nil
        callbacks.forEach { $0(succeeded) }
    }
}

private enum ClaudeCacheError: LocalizedError {
    case http(Int)
    case invalidResponse
    case invalidVersion
    case invalidManifest
    case invalidSize
    case invalidChecksum
    case incompleteZstd
    case invalidDirectory

    var errorDescription: String? {
        switch self {
        case .http(let status): return "Claude Code 下载服务返回 HTTP \(status)。"
        case .invalidResponse: return "Claude Code 下载服务返回了无效响应。"
        case .invalidVersion: return "Claude Code 版本号无效。"
        case .invalidManifest: return "Claude Code 下载清单无效或缺少 Linux ARM64 文件。"
        case .invalidSize: return "Claude Code 文件大小与下载清单不符。"
        case .invalidChecksum: return "Claude Code 文件的 SHA-256 与下载清单不符。"
        case .incompleteZstd: return "Claude Code 的 zstd 压缩包不完整。"
        case .invalidDirectory: return "Claude Code 缓存路径必须是本地目录。"
        }
    }
}

private typealias ClaudeArtifact = ClaudeCacheReceipt

private struct ClaudeManifest: Decodable {
    static let maxCompressedBytes: Int64 = 512 << 20
    static let maxBinaryBytes: Int64 = 1024 << 20

    struct Platforms: Decodable {
        let linuxARM64: ClaudeArtifact?
        enum CodingKeys: String, CodingKey { case linuxARM64 = "linux-arm64" }
    }
    let version: String
    let platforms: Platforms

    static func artifact(in data: Data, version: String, maxSize: Int64 = maxBinaryBytes) throws -> ClaudeArtifact? {
        guard let manifest = try? JSONDecoder().decode(Self.self, from: data), manifest.version == version else {
            throw ClaudeCacheError.invalidManifest
        }
        let artifact = manifest.platforms.linuxARM64
        if let artifact, !artifact.isValid || artifact.size > maxSize { throw ClaudeCacheError.invalidManifest }
        return artifact
    }
}

enum ClaudeCacheStorage {
    private static let fm = FileManager.default

    static func validVersion(_ version: String) -> Bool {
        ClaudeCodePinned.isValidVersion(version)
    }

    private static func attributes(_ url: URL) -> [FileAttributeKey: Any]? {
        try? fm.attributesOfItem(atPath: url.path)
    }

    private static func ensureDirectory(_ url: URL) throws {
        if attributes(url) == nil {
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            } catch where attributes(url)?[.type] as? FileAttributeType == .typeDirectory {
                // Another cache writer or VM created it first.
            }
        }
        guard attributes(url)?[.type] as? FileAttributeType == .typeDirectory else {
            throw ClaudeCacheError.invalidDirectory
        }
    }

    static func prepareShare(in paths: CCHPaths) throws {
        try DataLayout.prepare(paths.root)
        try ensureDirectory(paths.claudeCacheDir)
    }

    static func prepareVersions(in paths: CCHPaths) throws {
        try prepareShare(in: paths)
        try ensureDirectory(paths.claudeVersionsDir)
    }

    /// Removes orphaned `.install-*` staging directories left behind by a crashed install.
    /// Must only be called during startup recovery before any cache install begins.
    static func cleanOrphanInstalls(in paths: CCHPaths) {
        guard attributes(paths.claudeCacheDir)?[.type] as? FileAttributeType == .typeDirectory,
              let entries = try? fm.contentsOfDirectory(at: paths.claudeCacheDir, includingPropertiesForKeys: nil) else { return }
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix(".install-") || name.range(of: #"^\.current\.[0-9]+\.[0-9]+\.tmp$"#, options: .regularExpression) != nil {
                try? fm.removeItem(at: url)
            }
        }

        // Only at startup under app.lock, before any VM starts, can we rule out a guest
        // still executing any earlier version, even after several updates in one run.
        guard let current = current(in: paths),
              let versions = try? fm.contentsOfDirectory(at: paths.claudeVersionsDir, includingPropertiesForKeys: nil) else { return }
        for url in versions where validVersion(url.lastPathComponent) {
            guard url.lastPathComponent.caseInsensitiveCompare(current) != .orderedSame else { continue }
            guard attributes(url)?[.type] as? FileAttributeType == .typeDirectory else { continue }
            try? fm.removeItem(at: url)
        }
    }

    static func directory(for version: String, in paths: CCHPaths) -> URL {
        paths.claudeVersionsDir.appendingPathComponent(version, isDirectory: true)
    }

    private static func readSmallFile(_ url: URL, max: Int) -> Data? {
        guard let attrs = attributes(url), attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.intValue, size <= max,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: max + 1), data.count <= max else { return nil }
        return data
    }

    fileprivate static func receipt(for version: String, in paths: CCHPaths) -> ClaudeArtifact? {
        ClaudeCacheVerification.receipt(for: version, in: paths)
    }

    static func current(in paths: CCHPaths) -> String? {
        guard attributes(paths.claudeCacheDir)?[.type] as? FileAttributeType == .typeDirectory,
              attributes(paths.claudeVersionsDir)?[.type] as? FileAttributeType == .typeDirectory,
              let data = readSmallFile(paths.claudeCurrentFile, max: 256),
              let marker = String(data: data, encoding: .utf8) else { return nil }
        let version = marker.hasSuffix("\n") ? String(marker.dropLast()) : marker
        guard validVersion(version), let size = binarySize(for: version, in: paths) else { return nil }
        if let artifact = receipt(for: version, in: paths), artifact.size != size { return nil }
        return version
    }

    private static func binarySize(for version: String, in paths: CCHPaths) -> Int64? {
        let dir = directory(for: version, in: paths)
        let binary = dir.appendingPathComponent("claude")
        guard attributes(dir)?[.type] as? FileAttributeType == .typeDirectory,
              let attrs = attributes(binary), attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value, size > 0,
              fm.isExecutableFile(atPath: binary.path) else { return nil }
        return size
    }

    static func isOlder(_ version: String, than other: String) -> Bool {
        guard let lhs = ReleaseVersion(version), let rhs = ReleaseVersion(other) else { return false }
        return lhs < rhs
    }

    fileprivate static func publish(_ staged: URL, artifact: ClaudeArtifact, version: String, in paths: CCHPaths) async throws {
        let binary = staged.appendingPathComponent("claude")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try FileOps.writeAtomically(JSONEncoder().encode(artifact), to: staged.appendingPathComponent("manifest.json"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)

        // Writers stage independently. Serialize publication across app processes.
        let lockURL = paths.claudeCacheDir.appendingPathComponent(".install.lock")
        let fd = open(lockURL.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EINTR || errno == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        let previous = current(in: paths)
        if let previous {
            if isOlder(version, than: previous) { return }
            if previous == version, receipt(for: version, in: paths) == artifact,
               ClaudeCacheVerification.matches(artifact, version: version, in: paths) { return }
        }
        let destination = directory(for: version, in: paths)
        let existing = attributes(destination)
        if let existing, existing[.type] as? FileAttributeType != .typeDirectory {
            throw ClaudeCacheError.invalidDirectory
        }

        // Publish the verified binary and its receipt as a unit, then switch the marker.
        let result = existing == nil
            ? rename(staged.path, destination.path)
            : renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP))
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            try FileOps.writeAtomically(Data((version + "\n").utf8), to: paths.claudeCurrentFile)
        } catch {
            // Directory sync may fail after the marker rename. Never remove its new target.
            if current(in: paths) == version { throw error }
            if existing == nil {
                _ = rename(destination.path, staged.path)
            } else {
                _ = renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP))
            }
            throw error
        }
    }

    static func installPinned(_ prepared: PreparedClaudeComponent, manifest: ClaudeCodePinned, in paths: CCHPaths) async throws {
        try Task.checkCancellation()
        guard validVersion(manifest.version) else { throw ClaudeCacheError.invalidVersion }
        let raw = try pinnedArtifact(size: manifest.rawSizeBytes, hash: manifest.rawSHA256)
        try prepareVersions(in: paths)
        let workspace = paths.claudeCacheDir.appendingPathComponent(".install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: workspace) }
        let staged = workspace.appendingPathComponent("release", isDirectory: true)
        try fm.createDirectory(at: staged, withIntermediateDirectories: false)
        let binary = staged.appendingPathComponent("claude")
        switch prepared {
        case .zst(let url):
            let compressed = try pinnedArtifact(size: manifest.zstSizeBytes, hash: manifest.zstSHA256)
            let input = try pinnedInput(url, expected: compressed)
            defer { try? input.close() }
            // Revalidate the archive through the same descriptor before handing bytes to zstd.
            var digest = ClaudeDigest(expected: compressed)
            try ClaudeCacheInstaller.readChunks(input) { try digest.consume($0) }
            try digest.verify()
            try input.seek(toOffset: 0)
            try ClaudeCacheInstaller.decompress(input, to: binary, expected: raw)
        case .raw(let url):
            let input = try pinnedInput(url, expected: raw)
            defer { try? input.close() }
            let output = try ClaudeCacheInstaller.outputFile(binary)
            defer { try? output.close() }
            var digest = ClaudeDigest(expected: raw)
            try ClaudeCacheInstaller.readChunks(input) { data in
                try digest.consume(data)
                try output.write(contentsOf: data)
            }
            try digest.verify()
            try output.synchronize()
        }
        try await publish(staged, artifact: raw, version: manifest.version, in: paths)
    }

    fileprivate static func pinnedArtifact(size: UInt64, hash: String) throws -> ClaudeArtifact {
        guard let size = Int64(exactly: size) else { throw ClaudeCacheError.invalidSize }
        let artifact = ClaudeArtifact(checksum: hash, size: size)
        guard artifact.isValid else { throw ClaudeCacheError.invalidManifest }
        return artifact
    }

    private static func pinnedInput(_ url: URL, expected: ClaudeArtifact) throws -> FileHandle {
        guard url.isFileURL else { throw ClaudeCacheError.invalidDirectory }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size == expected.size else { throw ClaudeCacheError.invalidSize }
        return input
    }
}

private struct ClaudeDigest {
    let expected: ClaudeArtifact
    private(set) var count: Int64 = 0
    private var hash = SHA256()

    init(expected: ClaudeArtifact) { self.expected = expected }

    mutating func consume(_ data: Data) throws {
        guard Int64(data.count) <= expected.size - count else { throw ClaudeCacheError.invalidSize }
        count += Int64(data.count)
        hash.update(data: data)
    }

    func verify() throws {
        guard count == expected.size else { throw ClaudeCacheError.invalidSize }
        let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == expected.checksum.lowercased() else { throw ClaudeCacheError.invalidChecksum }
    }
}

private enum ClaudeCacheInstaller {
    private static let releases = URL(string: "https://downloads.claude.ai/claude-code-releases")!

    static func install(paths: CCHPaths, configuration: URLSessionConfiguration, forceCheck: Bool, pinned: ClaudeCodePinned?,
                        retryDelays: [Duration] = TransientNetworkRetry.defaultDelays,
                        progress: @escaping @Sendable (ClaudeCache.State) -> Void) async throws {
        try Task.checkCancellation()
        try ClaudeCacheStorage.prepareVersions(in: paths)
        let installed = ClaudeCacheStorage.current(in: paths)
        if let pinned {
            guard let installed, ClaudeCacheStorage.validVersion(pinned.version),
                  ClaudeCacheStorage.isOlder(installed, than: pinned.version) else { return }
            let raw = try ClaudeCacheStorage.pinnedArtifact(size: pinned.rawSizeBytes, hash: pinned.rawSHA256)
            let compressed = try ClaudeCacheStorage.pinnedArtifact(size: pinned.zstSizeBytes, hash: pinned.zstSHA256)
            // Keep the idle timeout, but give a slow transfer time to finish. Never
            // automatically restart a failed transfer within this launch.
            let background = configuration.copy() as! URLSessionConfiguration
            background.timeoutIntervalForResource = 60 * 60
            return try await fetch(paths: paths, configuration: background, version: pinned.version,
                                   raw: raw, rawURL: pinned.rawURL, compressed: compressed, zstURL: pinned.zstURL,
                                   retryDelays: [], progress: progress)
        }
        let receipt = installed.flatMap { ClaudeCacheStorage.receipt(for: $0, in: paths) }
        if !forceCheck, let installed, let receipt,
           ClaudeCacheVerification.matches(receipt, version: installed, in: paths) { return }

        let session = URLSession(configuration: configuration, delegate: ClaudeHTTPSDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let latestURL = releases.appendingPathComponent("latest")
        let latest = try await metadata(at: latestURL, session: session, limit: 256, retryDelays: retryDelays)
        guard let version = String(data: latest, encoding: .utf8)?.trimmingCharacters(in: .newlines),
              ClaudeCacheStorage.validVersion(version) else { throw ClaudeCacheError.invalidVersion }
        if let installed, ClaudeCacheStorage.isOlder(version, than: installed) { return }
        if forceCheck, installed == version, let receipt,
           ClaudeCacheVerification.matches(receipt, version: version, in: paths) { return }

        let release = releases.appendingPathComponent(version, isDirectory: true)
        let rawManifest = try await metadata(at: release.appendingPathComponent("manifest.json"),
                                             session: session, retryDelays: retryDelays)
        guard let raw = try ClaudeManifest.artifact(in: rawManifest, version: version) else {
            throw ClaudeCacheError.invalidManifest
        }
        if installed == version, receipt != raw,
           ClaudeCacheVerification.matches(raw, version: version, in: paths) { return }

        let zstdManifest = try await ifAvailable {
            try await metadata(at: release.appendingPathComponent("manifest.zst.json"),
                               session: session, retryDelays: retryDelays)
        }
        let compressed = try zstdManifest.flatMap {
            try ClaudeManifest.artifact(in: $0, version: version, maxSize: ClaudeManifest.maxCompressedBytes)
        }
        let platform = release.appendingPathComponent("linux-arm64", isDirectory: true)
        try await fetch(paths: paths, configuration: configuration, version: version,
                        raw: raw, rawURL: platform.appendingPathComponent("claude"),
                        compressed: compressed, zstURL: platform.appendingPathComponent("claude.zst"),
                        retryDelays: retryDelays, progress: progress)
    }

    private static func fetch(paths: CCHPaths, configuration: URLSessionConfiguration, version: String,
                              raw: ClaudeArtifact, rawURL: URL, compressed: ClaudeArtifact?, zstURL: URL,
                              retryDelays: [Duration], progress: @escaping @Sendable (ClaudeCache.State) -> Void) async throws {
        let fm = FileManager.default
        let workspace = paths.claudeCacheDir.appendingPathComponent(".install-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: workspace) }
        let staged = workspace.appendingPathComponent("release", isDirectory: true)
        try fm.createDirectory(at: staged, withIntermediateDirectories: false)
        let binary = staged.appendingPathComponent("claude")
        let archive = workspace.appendingPathComponent("claude.zst")

        var downloadedCompressed = false
        if let compressed {
            downloadedCompressed = try await ifAvailable {
                try await download(zstURL, to: archive, artifact: compressed,
                                   configuration: configuration, retryDelays: retryDelays, progress: progress)
            } != nil
        }
        if downloadedCompressed {
            progress(.working(title: "正在解压并校验 Claude Code", detail: version, fraction: nil))
            try decompress(archive, to: binary, expected: raw)
        } else {
            try await download(rawURL, to: binary, artifact: raw,
                               configuration: configuration, retryDelays: retryDelays, progress: progress)
        }
        try await ClaudeCacheStorage.publish(staged, artifact: raw, version: version, in: paths)
    }

    /// Missing compressed assets can fall back to raw. Integrity and transport errors stop the install.
    private static func ifAvailable<T>(_ fetch: () async throws -> T) async throws -> T? {
        do { return try await fetch() }
        catch ClaudeCacheError.http(404) { return nil }
        catch ClaudeCacheError.http(410) { return nil }
    }

    private static func metadata(at url: URL, session: URLSession, limit: Int = 64 << 10,
                                 retryDelays: [Duration] = TransientNetworkRetry.defaultDelays) async throws -> Data {
        try await TransientNetworkRetry.run(delays: retryDelays) {
            let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
            try ClaudeHTTPSDelegate.validate(response)
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw ClaudeCacheError.invalidResponse }
                data.append(byte)
            }
            return data
        }
    }

    fileprivate static func readChunks(_ input: FileHandle, consume: (Data) throws -> Void) throws {
        while true {
            try Task.checkCancellation()
            guard let data = try input.read(upToCount: 1 << 20), !data.isEmpty else { return }
            try consume(data)
        }
    }

    fileprivate static func outputFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func decompress(_ source: URL, to destination: URL, expected: ClaudeArtifact) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try decompress(input, to: destination, expected: expected)
    }

    fileprivate static func decompress(_ input: FileHandle, to destination: URL, expected: ClaudeArtifact) throws {
        let output = try outputFile(destination)
        defer { try? output.close() }
        let decoder = try ZstdStream()
        var digest = ClaudeDigest(expected: expected)
        try readChunks(input) { chunk in
            var failure: Error?
            try decoder.feed(chunk) { data in
                do {
                    try Task.checkCancellation()
                    try digest.consume(data)
                    try output.write(contentsOf: data)
                    return true
                } catch {
                    failure = error
                    return false
                }
            }
            if let failure { throw failure }
        }
        guard decoder.atFrameEnd else { throw ClaudeCacheError.incompleteZstd }
        try digest.verify()
        try output.synchronize()
    }

    private enum Transfer {
        case pending
        case running(URLSessionDataTask)
        case cancelled
    }

    private static func removePartialOutput(at url: URL) throws {
        if unlink(url.path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func download(_ url: URL, to destination: URL, artifact: ClaudeArtifact,
                                 configuration: URLSessionConfiguration,
                                 retryDelays: [Duration] = TransientNetworkRetry.defaultDelays,
                                 progress: @escaping @Sendable (ClaudeCache.State) -> Void) async throws {
        try await TransientNetworkRetry.run(delays: retryDelays, beforeRetry: {
            try removePartialOutput(at: destination)
        }) {
            try await downloadOnce(url, to: destination, artifact: artifact,
                                   configuration: configuration, progress: progress)
        }
    }

    private static func downloadOnce(_ url: URL, to destination: URL, artifact: ClaudeArtifact,
                                     configuration: URLSessionConfiguration,
                                     progress: @escaping @Sendable (ClaudeCache.State) -> Void) async throws {
        try Task.checkCancellation()
        let file = try outputFile(destination)
        let transfer = OSAllocatedUnfairLock(initialState: Transfer.pending)
        func report(_ fraction: Double, _ detail: String) {
            progress(.working(title: "正在下载 Claude Code", detail: detail, fraction: fraction))
        }
        report(0, DownloadProgress.detail(received: 0, total: artifact.size, bytesPerSecond: 0))
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                    let delegate = ClaudePayloadDelegate(file: file, artifact: artifact, progress: report, completion: completion)
                    let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                    let task = session.dataTask(with: url)
                    transfer.withLock { state in
                        if case .cancelled = state {
                            task.cancel()
                        } else {
                            state = .running(task)
                            task.resume()
                        }
                    }
                }
            } onCancel: {
                transfer.withLock { state in
                    if case .running(let task) = state { task.cancel() }
                    state = .cancelled
                }
            }
            try Task.checkCancellation()
        } catch {
            try? removePartialOutput(at: destination)
            throw error
        }
    }
}

private class ClaudeHTTPSDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static func allowedURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "downloads.claude.ai" || host.hasSuffix(".claude.ai") || host == "storage.googleapis.com"
    }

    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, allowedURL(http.url) else {
            throw ClaudeCacheError.invalidResponse
        }
        guard http.statusCode == 200 else { throw ClaudeCacheError.http(http.statusCode) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.allowedURL(request.url) ? request : nil)
    }
}

/// A dedicated URLSession serial delegate queue owns the output handle and digest until transfer completion.
private final class ClaudePayloadDelegate: ClaudeHTTPSDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let file: FileHandle
    private let progress: (Double, String) -> Void
    private let completion: CheckedContinuation<Void, Error>
    private var digest: ClaudeDigest
    private var failure: Error?
    private var progressSample = DownloadProgress()
    private var progressTimer: DispatchSourceTimer?

    init(file: FileHandle, artifact: ClaudeArtifact, progress: @escaping (Double, String) -> Void,
         completion: CheckedContinuation<Void, Error>) {
        self.file = file
        self.progress = progress
        self.completion = completion
        self.digest = ClaudeDigest(expected: artifact)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            try Self.validate(response)
            progressSample = DownloadProgress()
            progressTimer = DownloadProgress.ticker(on: session.delegateQueue) { [weak self] in self?.expireRate() }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            try digest.consume(data)
            try file.write(contentsOf: data)
            if let speed = progressSample.sample(received: digest.count, complete: false) { report(speed) }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    private func report(_ speed: Double) {
        let total = digest.expected.size
        progress(Double(digest.count) / Double(total),
                 DownloadProgress.detail(received: digest.count, total: total, bytesPerSecond: speed))
    }

    private func expireRate() {
        if let speed = progressSample.expireRate() { report(speed) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        progressTimer?.cancel()
        progressTimer = nil
        session.finishTasksAndInvalidate()
        do {
            if let failure = failure ?? error { throw failure }
            try digest.verify()
            if let speed = progressSample.finishProgress(received: digest.count) { report(speed) }
            try file.synchronize()
            try file.close()
            completion.resume()
        } catch {
            try? file.close()
            completion.resume(throwing: error)
        }
    }
}
