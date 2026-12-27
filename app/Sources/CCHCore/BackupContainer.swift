import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Security

/// Metadata carried inside the encrypted `.cchbackup` payload (`0x01 manifest.json`).
/// Never written into the plaintext container header and never holds host paths, inode IDs,
/// hardware identifiers, probe results, or proxy credentials.
public struct BackupManifest: Codable, Equatable, Sendable {
    public struct Source: Codable, Equatable, Sendable {
        public var appVersion: String
        public var chromiumVersion: String?
        public var chromiumMajor: Int?

        public init(appVersion: String, chromiumVersion: String? = nil, chromiumMajor: Int? = nil) {
            self.appVersion = appVersion
            self.chromiumVersion = chromiumVersion
            self.chromiumMajor = chromiumMajor
        }

        enum CodingKeys: String, CodingKey {
            case appVersion = "app_version"
            case chromiumVersion = "chromium_version"
            case chromiumMajor = "chromium_major"
        }
    }

    public struct Account: Codable, Equatable, Sendable {
        public var suggestedID: AccountID
        public var displayName: String
        public var cpus: Int
        public var memoryMiB: Int
        public var network: NetworkMode
        public var fixedNodeLocked: Bool
        public var clipboardSync: Bool
        public var samePath: Bool
        public var sharedFolderNames: [String]

        public init(
            suggestedID: AccountID,
            displayName: String,
            cpus: Int,
            memoryMiB: Int,
            network: NetworkMode,
            fixedNodeLocked: Bool,
            clipboardSync: Bool,
            samePath: Bool = false,
            sharedFolderNames: [String] = []
        ) {
            self.suggestedID = suggestedID
            self.displayName = displayName
            self.cpus = cpus
            self.memoryMiB = memoryMiB
            self.network = network
            self.fixedNodeLocked = fixedNodeLocked
            self.clipboardSync = clipboardSync
            self.samePath = samePath
            self.sharedFolderNames = sharedFolderNames
        }

        enum CodingKeys: String, CodingKey {
            case suggestedID = "suggested_id"
            case displayName = "display_name"
            case cpus
            case memoryMiB = "memory_mib"
            case network
            case fixedNodeLocked = "fixed_node_locked"
            case clipboardSync = "clipboard_sync"
            case samePath = "same_path"
            case sharedFolderNames = "shared_folder_names"
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            suggestedID = try c.decode(AccountID.self, forKey: .suggestedID)
            displayName = try c.decode(String.self, forKey: .displayName)
            cpus = try c.decode(Int.self, forKey: .cpus)
            memoryMiB = try c.decode(Int.self, forKey: .memoryMiB)
            network = try c.decode(NetworkMode.self, forKey: .network)
            fixedNodeLocked = try c.decode(Bool.self, forKey: .fixedNodeLocked)
            clipboardSync = try c.decode(Bool.self, forKey: .clipboardSync)
            samePath = try c.decodeIfPresent(Bool.self, forKey: .samePath) ?? false
            sharedFolderNames = try c.decode([String].self, forKey: .sharedFolderNames)
        }
    }

    public struct Contents: Codable, Equatable, Sendable {
        public var hasProxySecret: Bool
        public var hasClaudeState: Bool
        public var hasBrowserState: Bool
        public var claudeArchiveSHA256: String?
        public var browserArchiveSHA256: String?

        public init(
            hasProxySecret: Bool,
            hasClaudeState: Bool,
            hasBrowserState: Bool,
            claudeArchiveSHA256: String? = nil,
            browserArchiveSHA256: String? = nil
        ) {
            self.hasProxySecret = hasProxySecret
            self.hasClaudeState = hasClaudeState
            self.hasBrowserState = hasBrowserState
            self.claudeArchiveSHA256 = claudeArchiveSHA256
            self.browserArchiveSHA256 = browserArchiveSHA256
        }

        enum CodingKeys: String, CodingKey {
            case hasProxySecret = "has_proxy_secret"
            case hasClaudeState = "has_claude_state"
            case hasBrowserState = "has_browser_state"
            case claudeArchiveSHA256 = "claude_archive_sha256"
            case browserArchiveSHA256 = "browser_archive_sha256"
        }
    }

    public static let currentFormatVersion = 1

    public var formatVersion: Int
    public var source: Source
    public var account: Account
    public var contents: Contents

    public init(
        formatVersion: Int = Self.currentFormatVersion,
        source: Source,
        account: Account,
        contents: Contents
    ) {
        self.formatVersion = formatVersion
        self.source = source
        self.account = account
        self.contents = contents
    }

    enum CodingKeys: String, CodingKey {
        case formatVersion = "format_version"
        case source
        case account
        case contents
    }

    public func validate(hasSecretEntry: Bool, hasClaudeEntry: Bool, hasBrowserEntry: Bool) throws {
        guard formatVersion == Self.currentFormatVersion else {
            throw BackupContainer.Error.unsupportedVersion(formatVersion)
        }
        guard account.cpus > 0, account.memoryMiB > 0 else {
            throw BackupContainer.Error.invalidManifest("环境 CPU 或内存配置无效")
        }
        if account.fixedNodeLocked && account.network != .fixedNode {
            throw BackupContainer.Error.invalidManifest("独立网络锁定与网络模式冲突")
        }
        if contents.hasProxySecret && account.network != .fixedNode {
            throw BackupContainer.Error.invalidManifest("只有使用独立网络的环境才能携带网络凭据")
        }
        guard contents.hasProxySecret == hasSecretEntry else {
            throw BackupContainer.Error.invalidManifest("网络凭据声明与归档内容不一致")
        }
        guard contents.hasClaudeState == hasClaudeEntry else {
            throw BackupContainer.Error.invalidManifest("Claude 登录态声明与归档内容不一致")
        }
        guard contents.hasBrowserState == hasBrowserEntry else {
            throw BackupContainer.Error.invalidManifest("浏览器登录态声明与归档内容不一致")
        }
        try validateDigest(contents.claudeArchiveSHA256, present: hasClaudeEntry, label: "Claude")
        try validateDigest(contents.browserArchiveSHA256, present: hasBrowserEntry, label: "浏览器")
    }

    private func validateDigest(_ raw: String?, present: Bool, label: String) throws {
        if !present {
            guard raw == nil else {
                throw BackupContainer.Error.invalidManifest("未包含\(label)归档却存在摘要")
            }
            return
        }
        guard let raw, Self.isLowercaseSHA256(raw) else {
            throw BackupContainer.Error.invalidManifest("\(label)归档摘要无效")
        }
    }

    static func isLowercaseSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }
}

/// Encrypted single-file `.cchbackup` container codec (`CCHBK01\0`).
/// Uses PBKDF2-HMAC-SHA256 + HKDF-SHA256 + chunked AES-256-GCM over a 4-tag TLV stream.
public enum BackupContainer {
    public static let magic = Data("CCHBK01\0".utf8) // 8 bytes
    public static let currentFormatVersion = 1
    public static let maxHeaderBytes = 65_536
    public static let minPassphraseLength = 8
    public static let defaultIterations: UInt32 = 600_000
    public static let minIterations: UInt32 = 600_000
    public static let maxIterations: UInt32 = 10_000_000
    public static let defaultChunkSize = 1_048_576
    public static let minChunkSize = 65_536
    public static let maxChunkSize = 4_194_304
    public static let defaultMaxPlaintextBytes: UInt64 = 2 * 1024 * 1024 * 1024
    public static let defaultMaxEntryBytes: UInt64 = 1_073_741_824
    /// 8 (magic) + 4 (headerLen) + 65,536 (maxHeaderBytes) + 4 (frameLen) + 1,048,576 (defaultChunkSize) + 16 (tag).
    public static let defaultProbeByteCount = magic.count + 4 + maxHeaderBytes + 4 + defaultChunkSize + aeadTagByteCount
    /// Minimum possible valid CCHBK01 file size: magic (8) + headerLen (4) + header (>=1) + frameLen (4) + tag (16).
    public static let minContainerBytes: UInt64 = UInt64(magic.count + 4 + 1 + 4 + aeadTagByteCount)

    public struct PrefixHeaderInfo: Equatable, Sendable {
        public let header: Header
        public let headerLength: Int
        public let plainLength: Int
        /// Total byte count from offset 0 through the end of chunk 0 (`12 + headerLength + 4 + plainLength + 16`).
        public let chunk0EndBytes: UInt64
        public let isFinal: Bool
    }

    static let hkdfInfo = Data("cchouse-backup-v1".utf8)
    static let saltByteCount = 32
    static let aeadTagByteCount = 16
    static let maxJSONMemberBytes = 1_048_576

    public struct Limits: Sendable, Equatable {
        public var maxPlaintextBytes: UInt64
        public var maxEntryBytes: UInt64

        public init(
            maxPlaintextBytes: UInt64 = BackupContainer.defaultMaxPlaintextBytes,
            maxEntryBytes: UInt64 = BackupContainer.defaultMaxEntryBytes
        ) {
            self.maxPlaintextBytes = maxPlaintextBytes
            self.maxEntryBytes = maxEntryBytes
        }
    }

    public struct Header: Codable, Equatable, Sendable {
        public struct KDF: Codable, Equatable, Sendable {
            public var alg: String
            public var saltB64: String
            public var iterations: UInt32

            public init(alg: String = "pbkdf2-hmac-sha256", saltB64: String, iterations: UInt32) {
                self.alg = alg
                self.saltB64 = saltB64
                self.iterations = iterations
            }

            enum CodingKeys: String, CodingKey {
                case alg
                case saltB64 = "salt_b64"
                case iterations
            }
        }

        public var formatVersion: Int
        public var createdAt: Date
        public var kdf: KDF
        public var cipher: String
        public var chunkSize: Int

        public init(
            formatVersion: Int = BackupContainer.currentFormatVersion,
            createdAt: Date = Date(),
            kdf: KDF,
            cipher: String = "aes-256-gcm-chunked",
            chunkSize: Int = BackupContainer.defaultChunkSize
        ) {
            self.formatVersion = formatVersion
            self.createdAt = createdAt
            self.kdf = kdf
            self.cipher = cipher
            self.chunkSize = chunkSize
        }

        enum CodingKeys: String, CodingKey {
            case formatVersion = "format_version"
            case createdAt = "created_at"
            case kdf
            case cipher
            case chunkSize = "chunk_size"
        }
    }

    public struct Opened: Equatable, Sendable {
        public var manifest: BackupManifest
        public var createdAt: Date
        public var secret: ProxySecret?
        public var claudeArchiveURL: URL?
        public var browserArchiveURL: URL?

        public init(
            manifest: BackupManifest,
            secret: ProxySecret?,
            claudeArchiveURL: URL?,
            browserArchiveURL: URL?,
            createdAt: Date = Date()
        ) {
            self.manifest = manifest
            self.createdAt = createdAt
            self.secret = secret
            self.claudeArchiveURL = claudeArchiveURL
            self.browserArchiveURL = browserArchiveURL
        }
    }

    public enum Error: Swift.Error, Equatable, LocalizedError, CustomStringConvertible {
        case passphraseTooShort(minimum: Int)
        case invalidFormat(String)
        case unsupportedVersion(Int)
        case corruptOrWrongPassphrase
        /// The first chunk decrypted, so the password is right and a later part is broken.
        case damaged
        /// The file ends before its last chunk, as after an interrupted copy or download.
        case truncated
        /// The backup file itself could not be opened or read.
        case unreadable
        case sizeLimitExceeded
        case configurationTooLarge
        case digestMismatch(String)
        case invalidManifest(String)
        /// No room where the backup is being saved, or on the Mac disk it is being unpacked to.
        case destinationFull, stagingFull
        /// Unpacking on this Mac failed for another reason than space; the backup file is untouched.
        case stagingFailed
        /// The backup is in place, but the disk failed while recording its name.
        case unconfirmedSave
        case ioError(String)

        public var description: String {
            switch self {
            case .passphraseTooShort(let min): return "备份密码至少需要 \(min) 个字符"
            case .invalidFormat(let msg): return "备份文件格式无效：\(msg)"
            case .unsupportedVersion(let v): return "不支持的备份格式版本（\(v)）"
            case .corruptOrWrongPassphrase: return "密码错误或备份文件已损坏。请核对密码，仍打不开时换一份备份。"
            case .damaged: return "备份文件已损坏。请换一份备份，或在原环境重新导出。"
            case .truncated: return "备份文件不完整，可能没有拷贝或下载完。请重新拷贝或换一份备份，也可以在原环境重新导出。"
            case .unreadable: return "无法读取备份文件。请确认文件没有移走、所在磁盘已连接并允许读取，再重新选择。"
            case .configurationTooLarge:
                return "环境配置或网络凭据超过 \(maxJSONMemberBytes >> 20) MiB。请检查原环境的共享文件夹列表和网络配置，精简后重新导出。"
            case .sizeLimitExceeded:
                return "备份过大。Claude Code 和浏览器资料压缩后各限 \(defaultMaxEntryBytes >> 30) GiB，含配置合计限 \(defaultMaxPlaintextBytes >> 30) GiB。请精简资料后重新导出。"
            case .digestMismatch(let what): return "备份内容校验失败（\(what)摘要不匹配）"
            case .invalidManifest(let msg): return "备份清单无效：\(msg)"
            case .destinationFull: return "存放备份的磁盘空间不足。请清理空间，或把备份保存到其他磁盘。"
            case .unconfirmedSave: return "备份文件已写入，但磁盘报错，无法确认是否保存妥当。请检查磁盘，把备份另存到其他磁盘，核对前不要删除原环境。"
            case .stagingFull: return "Mac 磁盘空间不足，无法展开备份。请清理空间后重试。"
            case .stagingFailed: return "无法在 Mac 上展开备份。请检查存放环境的磁盘是否已连接且可写，再重试。"
            case .ioError(let msg): return "备份文件读写失败：\(msg)"
            }
        }

        public var errorDescription: String? { description }
    }

    enum TLVTag: UInt8 {
        case manifest = 0x01
        case secret = 0x02
        case claudeArchive = 0x03
        case browserArchive = 0x04
    }

    /// Unicode NFC normalization so GUI and CLI passphrases derive identical keys.
    public static func normalizePassphrase(_ raw: String) -> String {
        raw.precomposedStringWithCanonicalMapping
    }

    /// Generates a 120-bit CSPRNG recovery passphrase formatted as 6 groups of 4 Crockford Base32 chars.
    public static func generateRecoveryPassphrase() throws -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw Error.ioError("无法从系统安全随机源生成密码（\(status)）")
        }
        var groups: [String] = []
        groups.reserveCapacity(6)
        for g in 0..<6 {
            var chars = ""
            chars.reserveCapacity(4)
            for c in 0..<4 {
                chars.append(alphabet[Int(bytes[g * 4 + c] & 0x1F)])
            }
            groups.append(chars)
        }
        return groups.joined(separator: "-")
    }

    // MARK: - Seal (Export)

    /// A producer's measurement of the compressed bytes, checked during encryption.
    public struct ArchiveIntegrity: Sendable {
        let size: UInt64
        let sha256: String

        public init?(size: UInt64, sha256: String) {
            guard size > 0, BackupManifest.isLowercaseSHA256(sha256) else { return nil }
            self.size = size
            self.sha256 = sha256
        }
    }

    public static func seal(
        manifest initialManifest: BackupManifest,
        secret: ProxySecret?,
        claudeArchiveURL: URL?,
        browserArchiveURL: URL?,
        passphrase rawPassphrase: String,
        to destinationURL: URL,
        expectedClaude: ArchiveIntegrity? = nil,
        expectedBrowser: ArchiveIntegrity? = nil,
        chunkSize: Int = defaultChunkSize,
        iterations: UInt32 = defaultIterations,
        limits: Limits = Limits(),
        isCancelled: (() -> Bool)? = nil,
        onProgress: ((UInt64, UInt64) -> Void)? = nil
    ) throws {
        let passphrase = normalizePassphrase(rawPassphrase)
        guard passphrase.count >= minPassphraseLength else {
            throw Error.passphraseTooShort(minimum: minPassphraseLength)
        }
        guard (minChunkSize...maxChunkSize).contains(chunkSize) else {
            throw Error.invalidFormat("chunk_size 超出范围")
        }
        guard (minIterations...maxIterations).contains(iterations) else {
            throw Error.invalidFormat("KDF 迭代次数超出范围")
        }

        // Open archive inputs once with O_NOFOLLOW and verify regular files before computing sizes/digests.
        let claudeInput = try openArchiveInput(claudeArchiveURL, expected: expectedClaude, label: "Claude")
        defer { if let fd = claudeInput?.fd { close(fd) } }
        let browserInput = try openArchiveInput(browserArchiveURL, expected: expectedBrowser, label: "浏览器")
        defer { if let fd = browserInput?.fd { close(fd) } }

        var manifest = initialManifest
        manifest.formatVersion = currentFormatVersion
        manifest.contents.hasProxySecret = (secret != nil)
        manifest.contents.hasClaudeState = (claudeInput != nil)
        manifest.contents.hasBrowserState = (browserInput != nil)
        manifest.contents.claudeArchiveSHA256 = claudeInput?.sha256
        manifest.contents.browserArchiveSHA256 = browserInput?.sha256
        try manifest.validate(
            hasSecretEntry: secret != nil,
            hasClaudeEntry: claudeInput != nil,
            hasBrowserEntry: browserInput != nil
        )

        let manifestData = try jsonEncoder().encode(manifest)
        let secretData = try secret.map { try jsonEncoder().encode($0) }
        guard manifestData.count <= maxJSONMemberBytes,
              (secretData?.count ?? 0) <= maxJSONMemberBytes else {
            throw Error.configurationTooLarge
        }
        guard (claudeInput?.size ?? 0) <= limits.maxEntryBytes,
              (browserInput?.size ?? 0) <= limits.maxEntryBytes,
              (claudeInput?.size ?? 0) <= UInt64(UInt32.max),
              (browserInput?.size ?? 0) <= UInt64(UInt32.max)
        else {
            throw Error.sizeLimitExceeded
        }

        var tlvSegments: [TLVInputSegment] = [
            .memory(tag: .manifest, data: manifestData),
        ]
        if let secretData {
            tlvSegments.append(.memory(tag: .secret, data: secretData))
        }
        if let claudeInput {
            tlvSegments.append(.file(
                tag: .claudeArchive,
                fd: claudeInput.fd,
                byteCount: claudeInput.size,
                expectedSHA256: claudeInput.sha256
            ))
        }
        if let browserInput {
            tlvSegments.append(.file(
                tag: .browserArchive,
                fd: browserInput.fd,
                byteCount: browserInput.size,
                expectedSHA256: browserInput.sha256
            ))
        }

        let totalPlaintextBytes = tlvSegments.reduce(UInt64(0)) { $0 + 5 + $1.byteCount }
        guard totalPlaintextBytes <= limits.maxPlaintextBytes else {
            throw Error.sizeLimitExceeded
        }

        let salt = try randomBytes(count: saltByteCount)
        let header = Header(
            kdf: .init(saltB64: salt.base64EncodedString(), iterations: iterations),
            chunkSize: chunkSize
        )
        let headerData = try jsonEncoder().encode(header)
        guard headerData.count <= maxHeaderBytes else {
            throw Error.invalidFormat("Header 过大")
        }

        let headerPrefix = makeHeaderPrefix(headerData: headerData)
        let headerHash = Data(SHA256.hash(data: headerPrefix))
        let masterKey = try deriveMasterKey(passphrase: passphrase, salt: salt, iterations: iterations)
        if isCancelled?() == true { throw CancellationError() }
        let contentKey = deriveContentKey(masterKey: masterKey, headerHash: headerHash)

        // Write to an atomic 0600 sibling file, fsync, then rename over destinationURL.
        let parent = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let tempURL = parent.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp"
        )
        let outFD = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outFD >= 0 else {
            throw writeError("无法创建备份临时文件")
        }
        var committed = false
        defer {
            close(outFD)
            if !committed { unlink(tempURL.path) }
        }
        fchmod(outFD, 0o600)

        try writeAll(headerPrefix, to: outFD)

        var chunkIndex: UInt64 = 0
        var writtenPlaintext: UInt64 = 0
        var pending = Data()
        pending.reserveCapacity(chunkSize)

        func flushFullChunks() throws {
            while pending.count >= chunkSize {
                if isCancelled?() == true { throw CancellationError() }
                let slice = Data(pending.prefix(chunkSize))
                pending.removeFirst(chunkSize)
                let frame = try sealChunk(
                    slice,
                    index: chunkIndex,
                    isFinal: false,
                    key: contentKey,
                    headerHash: headerHash
                )
                try writeAll(frame, to: outFD)
                chunkIndex += 1
                writtenPlaintext += UInt64(slice.count)
                onProgress?(writtenPlaintext, totalPlaintextBytes)
            }
        }

        for segment in tlvSegments {
            var tlvHeader = Data([segment.tag.rawValue])
            tlvHeader.append(bigEndianUInt32(UInt32(segment.byteCount)))
            pending.append(tlvHeader)
            try flushFullChunks()

            switch segment {
            case .memory(_, let data):
                var offset = 0
                while offset < data.count {
                    let take = min(chunkSize - pending.count, data.count - offset)
                    pending.append(data[offset..<(offset + take)])
                    offset += take
                    try flushFullChunks()
                }
            case .file(let tag, let fd, let expectedSize, let expectedSHA256):
                var remaining = expectedSize
                var segmentHasher = SHA256()
                var ioBuf = [UInt8](repeating: 0, count: min(chunkSize, 262_144))
                while remaining > 0 {
                    if isCancelled?() == true { throw CancellationError() }
                    let want = Int(min(UInt64(ioBuf.count), remaining))
                    let n = ioBuf.withUnsafeMutableBytes { raw in
                        Darwin.read(fd, raw.baseAddress!, want)
                    }
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 {
                        throw Error.ioError("读取归档输入提前结束")
                    }
                    segmentHasher.update(data: ioBuf[0..<n])
                    pending.append(contentsOf: ioBuf[0..<n])
                    remaining -= UInt64(n)
                    try flushFullChunks()
                }
                let streamedDigest = segmentHasher.finalize().map { String(format: "%02x", $0) }.joined()
                guard streamedDigest == expectedSHA256, try readOptionalByte(from: fd) == nil else {
                    throw Error.digestMismatch(tag == .claudeArchive ? "Claude" : "浏览器")
                }
            }
        }

        // Emit the final authenticated chunk (0 bytes if total was an exact multiple of chunkSize).
        if isCancelled?() == true { throw CancellationError() }
        assert(pending.count < chunkSize)
        let finalFrame = try sealChunk(
            pending,
            index: chunkIndex,
            isFinal: true,
            key: contentKey,
            headerHash: headerHash
        )
        try writeAll(finalFrame, to: outFD)
        writtenPlaintext += UInt64(pending.count)
        onProgress?(writtenPlaintext, totalPlaintextBytes)

        guard syncToDisk(outFD) == 0 else {
            throw writeError("同步备份文件失败")
        }
        guard rename(tempURL.path, destinationURL.path) == 0 else {
            throw writeError("落盘备份文件失败")
        }
        committed = true
    }

    // MARK: - Open (Verify + Decrypt in Single Pass)

    public static func open(
        at sourceURL: URL,
        passphrase rawPassphrase: String,
        stagingDirectory: URL,
        limits: Limits = Limits(),
        isCancelled: (() -> Bool)? = nil,
        onProgress: ((UInt64, UInt64) -> Void)? = nil
    ) throws -> Opened {
        let passphrase = normalizePassphrase(rawPassphrase)
        guard !passphrase.isEmpty else {
            throw Error.corruptOrWrongPassphrase
        }

        let inFD = Darwin.open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard inFD >= 0 else {
            throw Error.unreadable
        }
        defer { close(inFD) }

        var st = stat()
        guard fstat(inFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw Error.invalidFormat("备份路径不是普通文件")
        }
        let totalFileBytes = UInt64(max(st.st_size, 0))

        // Parse fixed prefix: Magic (8) + HeaderLen (4).
        let magicBytes = try readExact(magic.count, from: inFD)
        guard magicBytes == magic else {
            throw Error.invalidFormat("不是有效的 cchouse 备份文件")
        }
        let lenBytes = try readExact(4, from: inFD)
        let headerLen = Int(readBigEndianUInt32(lenBytes))
        guard headerLen > 0, headerLen <= maxHeaderBytes else {
            throw Error.invalidFormat("Header 长度非法")
        }
        let headerData = try readExact(headerLen, from: inFD)

        let header: Header
        do {
            header = try jsonDecoder().decode(Header.self, from: headerData)
        } catch {
            throw Error.invalidFormat("无法解析备份 Header")
        }
        guard header.formatVersion == currentFormatVersion else {
            throw Error.unsupportedVersion(header.formatVersion)
        }
        guard header.kdf.alg == "pbkdf2-hmac-sha256",
              let salt = Data(base64Encoded: header.kdf.saltB64),
              salt.count == saltByteCount,
              (minIterations...maxIterations).contains(header.kdf.iterations)
        else {
            throw Error.invalidFormat("不支持或过弱的 KDF 参数")
        }
        guard header.cipher == "aes-256-gcm-chunked",
              (minChunkSize...maxChunkSize).contains(header.chunkSize)
        else {
            throw Error.invalidFormat("不支持的加密参数")
        }

        let headerPrefix = makeHeaderPrefix(headerData: headerData)
        let headerHash = Data(SHA256.hash(data: headerPrefix))
        let masterKey = try deriveMasterKey(passphrase: passphrase, salt: salt, iterations: header.kdf.iterations)
        if isCancelled?() == true { throw CancellationError() }
        let contentKey = deriveContentKey(masterKey: masterKey, headerHash: headerHash)

        try preparePrivateStagingDirectory(stagingDirectory)
        var tlvDecoder = TLVStreamDecoder(stagingDirectory: stagingDirectory, maxEntryBytes: limits.maxEntryBytes)
        var openedSuccessfully = false
        defer {
            tlvDecoder.closeHandles()
            if !openedSuccessfully {
                tlvDecoder.cleanupCreatedFiles()
            }
        }

        var chunkIndex: UInt64 = 0
        var totalPlaintext: UInt64 = 0
        var readFileBytes: UInt64 = UInt64(magic.count + 4 + headerLen)
        var lookahead: UInt8? = try readOptionalByte(from: inFD)

        guard lookahead != nil else {
            throw Error.truncated
        }

        while let firstByte = lookahead {
            if isCancelled?() == true { throw CancellationError() }
            var frameLenBytes = Data([firstByte])
            frameLenBytes.append(try readExact(3, from: inFD))
            let plainLen = Int(readBigEndianUInt32(frameLenBytes))
            guard plainLen <= header.chunkSize else {
                throw Error.invalidFormat("分块长度超出限制")
            }
            guard totalPlaintext + UInt64(plainLen) <= limits.maxPlaintextBytes else {
                throw Error.sizeLimitExceeded
            }

            let cipherAndTag = try readExact(plainLen + aeadTagByteCount, from: inFD)
            readFileBytes += UInt64(4 + plainLen + aeadTagByteCount)

            let nextByte = try readOptionalByte(from: inFD)
            let isFinal = (nextByte == nil)
            if isFinal {
                guard plainLen < header.chunkSize else {
                    throw Error.truncated
                }
            } else {
                guard plainLen == header.chunkSize else {
                    throw Error.invalidFormat("非末块长度与 chunk_size 不一致或存在尾随数据")
                }
            }

            let ciphertext = cipherAndTag.prefix(plainLen)
            let tag = cipherAndTag.suffix(aeadTagByteCount)
            let nonce = makeNonce(index: chunkIndex)
            let aad = makeChunkAAD(headerHash: headerHash, index: chunkIndex, isFinal: isFinal)
            let plaintext: Data
            do {
                let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
                plaintext = try AES.GCM.open(box, using: contentKey, authenticating: aad)
            } catch {
                throw chunkIndex == 0 ? Error.corruptOrWrongPassphrase : Error.damaged
            }

            totalPlaintext += UInt64(plaintext.count)
            try tlvDecoder.feed(plaintext)
            onProgress?(readFileBytes, totalFileBytes)

            chunkIndex += 1
            lookahead = nextByte
            if isFinal { break }
        }

        let result = try tlvDecoder.finalize(createdAt: header.createdAt)
        openedSuccessfully = true
        return result
    }

    // MARK: - Prefix Inspection & Passphrase Verification (Chunk 0)

    /// Parses the plaintext container header and chunk 0 frame length from an initial byte prefix.
    /// Does not require the full chunk 0 ciphertext to be present yet so callers can compute the exact
    /// byte range needed when `chunk_size > 1 MiB`.
    public static func inspectPrefixHeader(_ prefixData: Data, totalFileSize: UInt64) throws -> PrefixHeaderInfo {
        guard totalFileSize >= minContainerBytes else {
            throw Error.invalidFormat("备份文件长度非法")
        }
        guard prefixData.count >= magic.count + 4 else {
            throw Error.invalidFormat("备份文件头部不完整")
        }
        let start = prefixData.startIndex
        let magicBytes = Data(prefixData[start..<(start + magic.count)])
        guard magicBytes == magic else {
            throw Error.invalidFormat("不是有效的 cchouse 备份文件")
        }
        let lenStart = start + magic.count
        let headerLen = Int(readBigEndianUInt32(Data(prefixData[lenStart..<(lenStart + 4)])))
        guard headerLen > 0, headerLen <= maxHeaderBytes else {
            throw Error.invalidFormat("Header 长度非法")
        }
        let headerEndOffset = magic.count + 4 + headerLen
        guard prefixData.count >= headerEndOffset + 4 else {
            throw Error.invalidFormat("备份文件头部或首块长度不完整")
        }
        let headerData = Data(prefixData[(start + magic.count + 4)..<(start + headerEndOffset)])
        let header: Header
        do {
            header = try jsonDecoder().decode(Header.self, from: headerData)
        } catch {
            throw Error.invalidFormat("无法解析备份 Header")
        }
        guard header.formatVersion == currentFormatVersion else {
            throw Error.unsupportedVersion(header.formatVersion)
        }
        guard header.kdf.alg == "pbkdf2-hmac-sha256",
              let salt = Data(base64Encoded: header.kdf.saltB64),
              salt.count == saltByteCount,
              (minIterations...maxIterations).contains(header.kdf.iterations)
        else {
            throw Error.invalidFormat("不支持或过弱的 KDF 参数")
        }
        guard header.cipher == "aes-256-gcm-chunked",
              (minChunkSize...maxChunkSize).contains(header.chunkSize)
        else {
            throw Error.invalidFormat("不支持的加密参数")
        }

        let plainLen = Int(readBigEndianUInt32(Data(prefixData[(start + headerEndOffset)..<(start + headerEndOffset + 4)])))
        guard plainLen <= header.chunkSize else {
            throw Error.invalidFormat("分块长度超出限制")
        }
        let chunk0EndBytes = UInt64(headerEndOffset) + 4 + UInt64(plainLen) + UInt64(aeadTagByteCount)
        guard chunk0EndBytes <= totalFileSize else {
            throw Error.invalidFormat("首块长度超出备份文件总大小")
        }
        let isFinal = (chunk0EndBytes == totalFileSize)
        if isFinal {
            guard plainLen < header.chunkSize else {
                throw Error.invalidFormat("末块长度异常")
            }
        } else {
            guard plainLen == header.chunkSize else {
                throw Error.invalidFormat("非末块长度与 chunk_size 不一致或存在尾随数据")
            }
        }
        return PrefixHeaderInfo(
            header: header,
            headerLength: headerLen,
            plainLength: plainLen,
            chunk0EndBytes: chunk0EndBytes,
            isFinal: isFinal
        )
    }

    /// Whether the file can be the beginning of a longer backup. Only the last chunk is shorter than
    /// `chunk_size`, so a file ending right after a short chunk is a whole backup of its own.
    public static func isUnfinishedPrefix(_ url: URL) throws -> Bool {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        func read(_ count: Int, at offset: UInt64) throws -> Data {
            try file.seek(toOffset: offset)
            return try file.read(upToCount: count) ?? Data()
        }
        let start = try read(magic.count + 4, at: 0)
        guard start.prefix(magic.count) == magic.prefix(start.count) else { return false }
        guard start.count == magic.count + 4 else { return true }
        let headerLen = Int(readBigEndianUInt32(Data(start.suffix(4))))
        guard headerLen > 0, headerLen <= maxHeaderBytes else { return false }
        let body = UInt64(start.count + headerLen)
        guard size > body else { return true }
        guard let header = try? jsonDecoder().decode(Header.self, from: read(headerLen, at: UInt64(start.count))),
              (minChunkSize...maxChunkSize).contains(header.chunkSize) else { return false }
        let frameOverhead = UInt64(4 + aeadTagByteCount)
        let rest = (size - body) % (UInt64(header.chunkSize) + frameOverhead)
        guard rest >= frameOverhead else { return true }
        let length = UInt64(readBigEndianUInt32(try read(4, at: size - rest)))
        return length + frameOverhead != rest
    }

    /// Verifies the backup passphrase using only the container header and chunk 0.
    public static func verifyPassphrase(
        prefixData: Data,
        totalFileSize: UInt64,
        passphrase rawPassphrase: String
    ) throws -> Header {
        let passphrase = normalizePassphrase(rawPassphrase)
        guard !passphrase.isEmpty else {
            throw Error.corruptOrWrongPassphrase
        }
        let info = try inspectPrefixHeader(prefixData, totalFileSize: totalFileSize)
        guard UInt64(prefixData.count) >= info.chunk0EndBytes else {
            throw Error.invalidFormat("首块加密数据不完整")
        }

        let start = prefixData.startIndex
        let headerEndOffset = magic.count + 4 + info.headerLength
        let headerData = Data(prefixData[(start + magic.count + 4)..<(start + headerEndOffset)])
        let headerPrefix = makeHeaderPrefix(headerData: headerData)
        let headerHash = Data(SHA256.hash(data: headerPrefix))

        guard let salt = Data(base64Encoded: info.header.kdf.saltB64), salt.count == saltByteCount else {
            throw Error.invalidFormat("不支持或过弱的 KDF 参数")
        }
        let masterKey = try deriveMasterKey(passphrase: passphrase, salt: salt, iterations: info.header.kdf.iterations)
        let contentKey = deriveContentKey(masterKey: masterKey, headerHash: headerHash)

        let cipherStart = start + headerEndOffset + 4
        let cipherEnd = cipherStart + info.plainLength
        let tagEnd = cipherEnd + aeadTagByteCount
        let ciphertext = prefixData[cipherStart..<cipherEnd]
        let tag = prefixData[cipherEnd..<tagEnd]
        let nonce = makeNonce(index: 0)
        let aad = makeChunkAAD(headerHash: headerHash, index: 0, isFinal: info.isFinal)
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            _ = try AES.GCM.open(box, using: contentKey, authenticating: aad)
        } catch {
            throw Error.corruptOrWrongPassphrase
        }
        return info.header
    }

    // MARK: - Helpers

    private enum TLVInputSegment {
        case memory(tag: TLVTag, data: Data)
        case file(tag: TLVTag, fd: Int32, byteCount: UInt64, expectedSHA256: String)

        var tag: TLVTag {
            switch self {
            case .memory(let tag, _): return tag
            case .file(let tag, _, _, _): return tag
            }
        }

        var byteCount: UInt64 {
            switch self {
            case .memory(_, let data): return UInt64(data.count)
            case .file(_, _, let count, _): return count
            }
        }
    }

    private struct ArchiveInput {
        let fd: Int32
        let size: UInt64
        let sha256: String
    }

    private static func openArchiveInput(_ url: URL?, expected: ArchiveIntegrity?, label: String) throws -> ArchiveInput? {
        guard let url else {
            guard expected == nil else { throw Error.digestMismatch(label) }
            return nil
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw Error.ioError("无法打开\(label)归档：\(String(cString: strerror(errno)))")
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw Error.invalidFormat("\(label)归档不是普通文件")
        }
        // The guest already supplied the digest for the manifest. Verify the very same
        // descriptor in the TLV loop instead of reading the archive twice.
        if let expected {
            guard st.st_size == expected.size else {
                close(fd)
                throw Error.digestMismatch(label)
            }
            return ArchiveInput(fd: fd, size: expected.size, sha256: expected.sha256)
        }
        var hasher = SHA256()
        var total: UInt64 = 0
        var buf = [UInt8](repeating: 0, count: 131_072)
        while true {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, raw.count)
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 {
                let msg = String(cString: strerror(errno))
                close(fd)
                throw Error.ioError("读取\(label)归档失败：\(msg)")
            }
            if n == 0 { break }
            hasher.update(data: buf[0..<n])
            total += UInt64(n)
        }
        guard lseek(fd, 0, SEEK_SET) == 0 else {
            let msg = String(cString: strerror(errno))
            close(fd)
            throw Error.ioError("重置\(label)归档偏移失败：\(msg)")
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return ArchiveInput(fd: fd, size: total, sha256: digest)
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw Error.ioError("无法生成随机盐值（\(status)）")
        }
        return Data(bytes)
    }

    private static func deriveMasterKey(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        let passwordData = Data(passphrase.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = passwordData.withUnsafeBytes { passRaw in
            salt.withUnsafeBytes { saltRaw in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passRaw.bindMemory(to: Int8.self).baseAddress,
                    passwordData.count,
                    saltRaw.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else {
            throw Error.ioError("密钥派生失败（\(status)）")
        }
        return SymmetricKey(data: derived)
    }

    private static func deriveContentKey(masterKey: SymmetricKey, headerHash: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: headerHash,
            info: hkdfInfo,
            outputByteCount: 32
        )
    }

    private static func makeHeaderPrefix(headerData: Data) -> Data {
        var prefix = Data()
        prefix.reserveCapacity(magic.count + 4 + headerData.count)
        prefix.append(magic)
        prefix.append(bigEndianUInt32(UInt32(headerData.count)))
        prefix.append(headerData)
        return prefix
    }

    private static func makeNonce(index: UInt64) -> AES.GCM.Nonce {
        var bytes = Data(count: 12)
        var idxBE = index.bigEndian
        withUnsafeBytes(of: &idxBE) { raw in
            bytes.replaceSubrange(4..<12, with: raw)
        }
        // 12-byte nonce is always valid for AES.GCM.
        return try! AES.GCM.Nonce(data: bytes)
    }

    private static func makeChunkAAD(headerHash: Data, index: UInt64, isFinal: Bool) -> Data {
        var aad = Data()
        aad.reserveCapacity(41)
        aad.append(headerHash)
        var idxBE = index.bigEndian
        withUnsafeBytes(of: &idxBE) { aad.append(contentsOf: $0) }
        aad.append(isFinal ? 1 : 0)
        return aad
    }

    private static func sealChunk(
        _ plaintext: Data,
        index: UInt64,
        isFinal: Bool,
        key: SymmetricKey,
        headerHash: Data
    ) throws -> Data {
        let nonce = makeNonce(index: index)
        let aad = makeChunkAAD(headerHash: headerHash, index: index, isFinal: isFinal)
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        var frame = Data()
        frame.reserveCapacity(4 + plaintext.count + aeadTagByteCount)
        frame.append(bigEndianUInt32(UInt32(plaintext.count)))
        frame.append(box.ciphertext)
        frame.append(box.tag)
        return frame
    }

    private static func bigEndianUInt32(_ value: UInt32) -> Data {
        var be = value.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }

    private static func readBigEndianUInt32(_ data: Data) -> UInt32 {
        precondition(data.count == 4)
        let b0 = UInt32(data[data.startIndex]) << 24
        let b1 = UInt32(data[data.startIndex + 1]) << 16
        let b2 = UInt32(data[data.startIndex + 2]) << 8
        let b3 = UInt32(data[data.startIndex + 3])
        return b0 | b1 | b2 | b3
    }

    /// `fsync` may leave data in the drive's own cache, where a power cut loses it. Volumes that do not
    /// support a full sync fall back to `fsync`; a full sync that really failed does not.
    static func syncToDisk(_ fd: Int32, full: (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) }) -> Int32 {
        if full(fd) == 0 { return 0 }
        return diskFailures.contains(errno) ? -1 : fsync(fd)
    }

    private static let diskFailures: Set<Int32> = [EIO, ENOSPC, EDQUOT]

    /// Makes a rename survive a power cut. Volumes that cannot open or sync folders are not a failure.
    public static func syncFolder(of url: URL) throws { try syncFolder(of: url, sync: { syncToDisk($0) }) }

    static func syncFolder(of url: URL, sync: (Int32) -> Int32) throws {
        let fd = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        let result = fd >= 0 ? sync(fd) : -1
        let code = errno
        if fd >= 0 { close(fd) }
        if result != 0, diskFailures.contains(code) { throw Error.unconfirmedSave }
    }

    private static func writeError(_ what: String) -> Error {
        let code = errno
        return code == ENOSPC || code == EDQUOT ? .destinationFull : .ioError("\(what)：\(String(cString: strerror(code)))")
    }

    private static func stagingError() -> Error {
        errno == ENOSPC || errno == EDQUOT ? .stagingFull : .stagingFailed
    }

    private static func writeAll(_ data: Data, to fd: Int32, failure: () -> Error = { writeError("写入备份文件失败") }) throws {
        try data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    throw failure()
                }
                off += n
            }
        }
    }

    private static func readExact(_ count: Int, from fd: Int32) throws -> Data {
        if count == 0 { return Data() }
        var buf = [UInt8](repeating: 0, count: count)
        var off = 0
        while off < count {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress! + off, count - off)
            }
            if n < 0 && errno == EINTR { continue }
            if n < 0 {
                throw Error.unreadable
            }
            if n == 0 {
                throw Error.truncated
            }
            off += n
        }
        return Data(buf)
    }

    private static func readOptionalByte(from fd: Int32) throws -> UInt8? {
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            if n < 0 {
                throw Error.unreadable
            }
            return n == 0 ? nil : byte
        }
    }

    private static func preparePrivateStagingDirectory(_ dir: URL) throws {
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var st = stat()
        guard lstat(dir.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid()
        else {
            throw Error.ioError("暂存目录权限或类型异常")
        }
        guard chmod(dir.path, 0o700) == 0 else {
            throw stagingError()
        }
        var resourceDir = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try resourceDir.setResourceValues(values)
    }

    private static func jsonEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static func jsonDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    // MARK: - Incremental TLV Decoder

    private struct TLVStreamDecoder {
        private enum State {
            case readingHeader
            case readingPayload(tag: TLVTag, remaining: UInt64)
        }

        let stagingDirectory: URL
        let maxEntryBytes: UInt64

        private var state: State = .readingHeader
        private var headerBuffer = Data()
        private var seenTags: Set<UInt8> = []
        private var manifestData: Data?
        private var secretData: Data?
        private var claudeURL: URL?
        private var claudeHash: String?
        private var browserURL: URL?
        private var browserHash: String?

        private var activeMemory = Data()
        private var activeFileFD: Int32 = -1
        private var activeFileURL: URL?
        private var activeHasher = SHA256()
        private var createdFiles: [URL] = []

        init(stagingDirectory: URL, maxEntryBytes: UInt64) {
            self.stagingDirectory = stagingDirectory
            self.maxEntryBytes = maxEntryBytes
        }

        mutating func feed(_ chunk: Data) throws {
            var offset = chunk.startIndex
            while offset < chunk.endIndex {
                switch state {
                case .readingHeader:
                    let need = 5 - headerBuffer.count
                    let take = min(need, chunk.distance(from: offset, to: chunk.endIndex))
                    headerBuffer.append(chunk[offset..<chunk.index(offset, offsetBy: take)])
                    offset = chunk.index(offset, offsetBy: take)
                    if headerBuffer.count == 5 {
                        try beginEntry()
                    }
                case .readingPayload(let tag, let remaining):
                    let avail = UInt64(chunk.distance(from: offset, to: chunk.endIndex))
                    let take = Int(min(remaining, avail))
                    let slice = chunk[offset..<chunk.index(offset, offsetBy: take)]
                    offset = chunk.index(offset, offsetBy: take)
                    try appendEntryBytes(slice, tag: tag)
                    let left = remaining - UInt64(take)
                    if left == 0 {
                        try finishEntry(tag: tag)
                        state = .readingHeader
                    } else {
                        state = .readingPayload(tag: tag, remaining: left)
                    }
                }
            }
        }

        mutating func closeHandles() {
            if activeFileFD >= 0 {
                close(activeFileFD)
                activeFileFD = -1
            }
        }

        mutating func cleanupCreatedFiles() {
            closeHandles()
            for url in createdFiles {
                unlink(url.path)
            }
            createdFiles.removeAll()
        }

        mutating func finalize(createdAt: Date) throws -> Opened {
            guard case .readingHeader = state, headerBuffer.isEmpty else {
                throw Error.invalidFormat("TLV 记录不完整")
            }
            guard let manifestData else {
                throw Error.invalidManifest("备份缺少 manifest.json")
            }
            let manifest: BackupManifest
            do {
                manifest = try BackupContainer.jsonDecoder().decode(BackupManifest.self, from: manifestData)
            } catch {
                throw Error.invalidManifest("无法解析 manifest.json")
            }

            let secret: ProxySecret?
            if let secretData {
                do {
                    secret = try BackupContainer.jsonDecoder().decode(ProxySecret.self, from: secretData)
                } catch {
                    throw Error.invalidManifest("无法解析网络凭据")
                }
            } else {
                secret = nil
            }

            try manifest.validate(
                hasSecretEntry: secret != nil,
                hasClaudeEntry: claudeURL != nil,
                hasBrowserEntry: browserURL != nil
            )
            if let expected = manifest.contents.claudeArchiveSHA256, expected != claudeHash {
                throw Error.digestMismatch("Claude")
            }
            if let expected = manifest.contents.browserArchiveSHA256, expected != browserHash {
                throw Error.digestMismatch("浏览器")
            }
            return Opened(
                manifest: manifest,
                secret: secret,
                claudeArchiveURL: claudeURL,
                browserArchiveURL: browserURL,
                createdAt: createdAt
            )
        }

        private mutating func beginEntry() throws {
            let rawTag = headerBuffer[headerBuffer.startIndex]
            let len = UInt64(BackupContainer.readBigEndianUInt32(Data(headerBuffer.dropFirst())))
            headerBuffer.removeAll(keepingCapacity: true)

            guard let tag = TLVTag(rawValue: rawTag) else {
                throw Error.invalidFormat("未知 TLV 类型（\(rawTag)）")
            }
            guard seenTags.insert(rawTag).inserted else {
                throw Error.invalidFormat("重复 TLV 类型（\(rawTag)）")
            }
            guard len <= maxEntryBytes else {
                throw Error.sizeLimitExceeded
            }

            switch tag {
            case .manifest, .secret:
                guard len <= UInt64(BackupContainer.maxJSONMemberBytes) else {
                    throw Error.configurationTooLarge
                }
                activeMemory = Data()
                activeMemory.reserveCapacity(Int(len))
            case .claudeArchive, .browserArchive:
                let fileName = tag == .claudeArchive ? "claude-home.tgz" : "chromium-profile.tgz"
                let url = stagingDirectory.appendingPathComponent(fileName)
                let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else {
                    throw BackupContainer.stagingError()
                }
                fchmod(fd, 0o600)
                createdFiles.append(url)
                activeFileFD = fd
                activeFileURL = url
                activeHasher = SHA256()
            }

            if len == 0 {
                try finishEntry(tag: tag)
                state = .readingHeader
            } else {
                state = .readingPayload(tag: tag, remaining: len)
            }
        }

        private mutating func appendEntryBytes(_ bytes: Data.SubSequence, tag: TLVTag) throws {
            switch tag {
            case .manifest, .secret:
                activeMemory.append(contentsOf: bytes)
            case .claudeArchive, .browserArchive:
                let data = Data(bytes)
                activeHasher.update(data: data)
                try BackupContainer.writeAll(data, to: activeFileFD, failure: BackupContainer.stagingError)
            }
        }

        private mutating func finishEntry(tag: TLVTag) throws {
            switch tag {
            case .manifest:
                manifestData = activeMemory
                activeMemory = Data()
            case .secret:
                secretData = activeMemory
                activeMemory = Data()
            case .claudeArchive:
                guard fsync(activeFileFD) == 0 else {
                    throw BackupContainer.stagingError()
                }
                closeHandles()
                claudeURL = activeFileURL
                activeFileURL = nil
                claudeHash = activeHasher.finalize().map { String(format: "%02x", $0) }.joined()
            case .browserArchive:
                guard fsync(activeFileFD) == 0 else {
                    throw BackupContainer.stagingError()
                }
                closeHandles()
                browserURL = activeFileURL
                activeFileURL = nil
                browserHash = activeHasher.finalize().map { String(format: "%02x", $0) }.joined()
            }
        }
    }
}
