import CCHCore
import CryptoKit
import Darwin
import Foundation

// MARK: - Link URL Parsing & Validation

struct BackupLinkURL: Equatable, Sendable {
    static let productionHost = "cchouse.app"
    static let pathPrefix = "b"
    static let minIDLength = 16
    static let maxIDLength = 64

    let linkID: String
    let canonicalURL: String

    static func isLinkCandidate(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
    }

    static func isValidLinkID(_ id: String) -> Bool {
        guard id.count >= minIDLength && id.count <= maxIDLength else { return false }
        return id.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) // 0-9
                || (b >= 0x41 && b <= 0x5A) // A-Z
                || (b >= 0x61 && b <= 0x7A) // a-z
                || b == 0x2D // -
                || b == 0x5F // _
        }
    }

    static func parse(_ raw: String, allowLoopbackHost: String? = nil) -> BackupLinkURL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return nil }
        guard !trimmed.contains("?"), !trimmed.contains("#") else { return nil }
        guard let components = URLComponents(string: trimmed) else { return nil }
        guard components.user == nil, components.password == nil else { return nil }
        guard components.query == nil, components.fragment == nil else { return nil }

        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        let isLoopbackTest: Bool
        if let allowLoopbackHost, scheme == "http", host == allowLoopbackHost.lowercased(), components.port != nil {
            isLoopbackTest = true
        } else {
            guard scheme == "https", host == productionHost, components.port == nil else { return nil }
            isLoopbackTest = false
        }

        // Strict path check: exact `/b/<link_id>`, no trailing slash, no `.` or `..` segments.
        let path = components.percentEncodedPath
        guard path.hasPrefix("/\(pathPrefix)/"), !path.hasSuffix("/") else { return nil }
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2, segments[0] == Substring(pathPrefix) else { return nil }
        let id = String(segments[1])
        guard isValidLinkID(id) else { return nil }

        let canonical: String
        if isLoopbackTest, let port = components.port, let host {
            canonical = "http://\(host):\(port)/\(pathPrefix)/\(id)"
        } else {
            canonical = "https://\(productionHost)/\(pathPrefix)/\(id)"
        }
        return BackupLinkURL(linkID: id, canonicalURL: canonical)
    }

    static func validateUploadURL(_ raw: String, allowLoopbackHTTP: Bool = false) -> URL? {
        guard raw.count <= 2048, !raw.contains("#") else { return nil }
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty else {
            return nil
        }
        guard components.user == nil, components.password == nil, components.fragment == nil else {
            return nil
        }
        if scheme == "http" {
            guard allowLoopbackHTTP && host == "127.0.0.1" else { return nil }
        } else if scheme != "https" {
            return nil
        }
        // Host must be lowercase per contract §1.
        guard host == host.lowercased() else { return nil }
        let pathSegments = components.percentEncodedPath.split(separator: "/")
        if pathSegments.contains(".") || pathSegments.contains("..") { return nil }
        return components.url
    }

    static let allowedUploadHeaderNames: Set<String> = [
        "content-type",
        "content-length",
        "content-md5",
    ]

    static func validateUploadHeaders(_ headers: [String: String]?) -> Bool {
        guard let headers else { return true }
        for (k, v) in headers {
            if !allowedUploadHeaderNames.contains(k.lowercased()) { return false }
            if v.contains("\r") || v.contains("\n") { return false }
        }
        return true
    }
}

// MARK: - Error & Sanitized Category Codes

enum BackupLinkError: Error, Equatable, Sendable {
    case invalidLink
    case linkExpiredOrUsed
    case linkInUse
    case wrongPassword
    case corruptDownloadRetryable
    case corruptDownloadUnrecoverable
    case downloadInterrupted(receivedBytes: UInt64, totalBytes: UInt64)
    case uploadInterrupted
    case payloadTooLarge(actualBytes: UInt64, maxBytes: UInt64)
    case serviceUnavailable(category: String)
    case revokeUsed
    case revokeFailed(category: String)
    case diskFull

    /// Safe category code for logs/diagnostics (never includes URLs, tokens, or raw URLError text).
    var categoryCode: String {
        switch self {
        case .invalidLink: return "invalid_link"
        case .linkExpiredOrUsed: return "link_expired_or_used"
        case .linkInUse: return "link_in_use"
        case .wrongPassword: return "wrong_password"
        case .corruptDownloadRetryable: return "corrupt_download_retryable"
        case .corruptDownloadUnrecoverable: return "corrupt_download_unrecoverable"
        case .downloadInterrupted: return "download_interrupted"
        case .uploadInterrupted: return "upload_interrupted"
        case .payloadTooLarge: return "payload_too_large"
        case .serviceUnavailable(let cat): return cat
        case .revokeUsed: return "revoke_used"
        case .revokeFailed(let cat): return cat
        case .diskFull: return "disk_full"
        }
    }

    var userMessage: String {
        switch self {
        case .invalidLink:
            return "链接不完整或有误，请重新复制。"
        case .linkExpiredOrUsed:
            return "链接已被使用或已过期，请在原设备上重新生成。"
        case .linkInUse:
            return "这个链接正在其他设备上下载，请稍后再试。"
        case .wrongPassword:
            return "密码不正确"
        case .corruptDownloadRetryable:
            return "下载的备份已损坏，请重新下载。"
        case .corruptDownloadUnrecoverable:
            return "下载的备份已损坏，请在原设备上重新生成链接。"
        case .downloadInterrupted(let received, let total):
            return "下载中断，已下载 \(Self.formatMB(received)) / \(Self.formatMB(total))。连上网后点「继续下载」，不用从头开始。"
        case .uploadInterrupted:
            return "上传中断，没有生成链接。可以重试，或改为保存到本机。"
        case .payloadTooLarge(let actual, let max):
            return "备份有 \(Self.formatGB(actual))，超过 \(Self.formatGB(max)) 的上限，请改为保存到本机。"
        case .serviceUnavailable:
            return "暂时连不上备份服务，请稍后再试。"
        case .revokeUsed:
            return "这个链接已经被使用，无法撤销。"
        case .revokeFailed:
            return "撤销失败，请连上网后再试。"
        case .diskFull:
            return "磁盘空间不足，请清理空间后重试。"
        }
    }

    static func formatMB(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576.0
        if mb < 10 {
            return String(format: "%.1f MB", mb)
        }
        return String(format: "%.0f MB", mb)
    }

    static func formatGB(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        return String(format: "%.2f GB", max(gb, 0.01))
    }
}

// MARK: - Receipt & Progress Types

struct BackupLinkReceipt: Equatable, Sendable {
    let linkID: String
    let url: String
    let revokeToken: String
    let size: UInt64
    let expiresAt: Date
}

enum BackupLinkRevokeOutcome: Equatable, Sendable {
    case revoked
    case expiredOrMissing
}

enum BackupLinkDownloadPhase: Equatable, Sendable {
    case verifyingPassword
    case downloading(receivedBytes: UInt64, totalBytes: UInt64)
}

// MARK: - Redirect-Blocking Delegate

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var rejectedRedirectTaskIDs: Set<Int> = []
    private var uploadProgressHandlers: [Int: @Sendable (UInt64, UInt64) -> Void] = [:]

    func registerUploadProgress(taskID: Int, handler: @escaping @Sendable (UInt64, UInt64) -> Void) {
        lock.withLock { uploadProgressHandlers[taskID] = handler }
    }

    func unregister(taskID: Int) {
        lock.withLock {
            uploadProgressHandlers.removeValue(forKey: taskID)
            rejectedRedirectTaskIDs.remove(taskID)
        }
    }

    func didRejectRedirect(taskID: Int) -> Bool {
        lock.withLock { rejectedRedirectTaskIDs.contains(taskID) }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // P2: Forbid all redirects on control, payload, and upload endpoints.
        lock.withLock { _ = rejectedRedirectTaskIDs.insert(task.taskIdentifier) }
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let handler = lock.withLock { uploadProgressHandlers[task.taskIdentifier] }
        handler?(UInt64(max(totalBytesSent, 0)), UInt64(max(totalBytesExpectedToSend, 0)))
    }
}

// MARK: - Wire Models

private struct WireErrorEnvelope: Decodable {
    struct Detail: Decodable {
        let code: String
        let maxSizeBytes: UInt64?
        let retryAfterSeconds: Int?

        enum CodingKeys: String, CodingKey {
            case code
            case maxSizeBytes = "max_size_bytes"
            case retryAfterSeconds = "retry_after_seconds"
        }
    }
    let error: Detail
}

private struct CreateUploadResponse: Decodable {
    let linkID: String
    let uploadURL: String
    let uploadMethod: String
    let uploadHeaders: [String: String]?
    let uploadExpiresAt: Date
    let revokeToken: String
    let maxSizeBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case linkID = "link_id"
        case uploadURL = "upload_url"
        case uploadMethod = "upload_method"
        case uploadHeaders = "upload_headers"
        case uploadExpiresAt = "upload_expires_at"
        case revokeToken = "revoke_token"
        case maxSizeBytes = "max_size_bytes"
    }
}

private struct CompleteUploadResponse: Decodable {
    let linkID: String
    let url: String
    let size: UInt64
    let expiresAt: Date
    let maxDownloads: Int

    enum CodingKeys: String, CodingKey {
        case linkID = "link_id"
        case url
        case size
        case expiresAt = "expires_at"
        case maxDownloads = "max_downloads"
    }
}

private struct ClaimSessionResponse: Decodable {
    let downloadToken: String
    let size: UInt64
    let etag: String
    let sha256: String
    let expiresAt: Date
    let sessionIdleTimeoutSeconds: Int
    let sessionHardExpiresAt: Date

    enum CodingKeys: String, CodingKey {
        case downloadToken = "download_token"
        case size
        case etag
        case sha256
        case expiresAt = "expires_at"
        case sessionIdleTimeoutSeconds = "session_idle_timeout_seconds"
        case sessionHardExpiresAt = "session_hard_expires_at"
    }
}

// MARK: - BackupLinkClient

final class BackupLinkClient: @unchecked Sendable {
    static let productionBaseURL = URL(string: "https://cchouse.app")!
    private static let apiPrefix = "/api/v1/backup-links"
    /// Reasonable ciphertext upper bound for 2 GiB plaintext + framing overhead.
    private static let maxAllowedDownloadBytes: UInt64 = BackupContainer.defaultMaxPlaintextBytes + 64 * 1024 * 1024

    private let delegate = NoRedirectSessionDelegate()
    private let session: URLSession

    #if DEBUG
    var baseURLForTesting: URL?
    var allowsLoopbackHTTPForTesting = false
    #endif

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    private var activeBaseURL: URL {
        #if DEBUG
        if let baseURLForTesting { return baseURLForTesting }
        #endif
        return Self.productionBaseURL
    }

    private var allowLoopback: Bool {
        #if DEBUG
        return allowsLoopbackHTTPForTesting
        #else
        return false
        #endif
    }

    private func endpointURL(_ suffix: String) -> URL {
        var base = activeBaseURL.absoluteString
        if base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + Self.apiPrefix + suffix)!
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    // MARK: - Upload & Activate (with P1-D activation_pending reconciliation)

    /// Reconciles any unverified `activation_pending` record before any explicit online action
    /// (generate or revoke). Never clears `activation_pending` until server confirms activation
    /// or confirms failure (P1-D).
    func reconcilePendingActivationIfNeeded(
        accountID: AccountID,
        store: AccountStore
    ) async throws -> BackupLinkRecord? {
        let linkStore = BackupLinkStore(paths: store.paths)
        guard var record = linkStore.load(accountID),
              let pending = record.activationPending else {
            return linkStore.load(accountID)
        }
        do {
            let receipt = try await sendCompleteUpload(
                linkID: pending.linkID,
                revokeToken: pending.revokeToken,
                replacesRevokeToken: pending.replacesRevokeToken
            )
            record.active = .init(
                linkID: receipt.linkID,
                url: receipt.url,
                revokeToken: receipt.revokeToken,
                createdAt: Date(),
                expiresAt: receipt.expiresAt
            )
            record.activationPending = nil
            try linkStore.save(record, for: accountID, store: store)
            return record
        } catch let err as BackupLinkError {
            // Definitive server rejection means activation did not happen -> safe to clear pending.
            if err == .uploadInterrupted || err == .linkExpiredOrUsed {
                record.activationPending = nil
                try linkStore.save(record, for: accountID, store: store)
                return record
            }
            // Transient / unreachable -> keep activationPending intact and surface uploadInterrupted.
            throw err
        }
    }

    func uploadAndActivate(
        fileURL: URL,
        accountID: AccountID,
        accountGeneration: UInt64,
        accountMachineIDB64: String,
        store: AccountStore,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> BackupLinkReceipt {
        let linkStore = BackupLinkStore(paths: store.paths)

        // P1-D: First reconcile any previous unverified activation_pending before starting a new upload.
        _ = try await reconcilePendingActivationIfNeeded(accountID: accountID, store: store)
        let existingRecord = linkStore.load(accountID)
        let existingActiveToken: String? = {
            guard let active = existingRecord?.active, Date() < active.expiresAt else { return nil }
            return active.revokeToken
        }()

        // Compute file size & sha256.
        var st = stat()
        guard lstat(fileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw BackupLinkError.uploadInterrupted
        }
        let fileSize = UInt64(max(st.st_size, 0))
        guard fileSize > 0 else { throw BackupLinkError.uploadInterrupted }
        let sha256 = try BackupLinkDownloadStore.sha256Hex(of: fileURL)

        // Step 1: Create upload session (POST /api/v1/backup-links).
        let createBody = try JSONSerialization.data(withJSONObject: ["size": fileSize, "sha256": sha256])
        var createReq = URLRequest(url: endpointURL(""))
        createReq.httpMethod = "POST"
        createReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        createReq.httpBody = createBody

        let (createData, createHTTP) = try await performDataRequest(createReq, context: .upload)
        if createHTTP.statusCode == 413 {
            let env = try? Self.makeDecoder().decode(WireErrorEnvelope.self, from: createData)
            throw BackupLinkError.payloadTooLarge(
                actualBytes: fileSize,
                maxBytes: env?.error.maxSizeBytes ?? 0
            )
        }
        guard createHTTP.statusCode == 201 else {
            throw mapControlError(status: createHTTP.statusCode, data: createData, context: .upload)
        }
        guard let created = try? Self.makeDecoder().decode(CreateUploadResponse.self, from: createData),
              created.uploadMethod == "PUT",
              BackupLinkURL.isValidLinkID(created.linkID),
              let uploadURL = BackupLinkURL.validateUploadURL(created.uploadURL, allowLoopbackHTTP: allowLoopback),
              BackupLinkURL.validateUploadHeaders(created.uploadHeaders) else {
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }

        // Step 2: Stream PUT payload.
        try await performFileUpload(
            fileURL: fileURL,
            fileSize: fileSize,
            to: uploadURL,
            headers: created.uploadHeaders,
            onProgress: onProgress
        )

        // Step 3 (P1-D): Atomically persist `activation_pending` BEFORE sending POST /complete.
        var record = existingRecord ?? BackupLinkRecord(
            accountGeneration: accountGeneration,
            accountMachineIDB64: accountMachineIDB64,
            active: nil,
            activationPending: nil
        )
        record.accountGeneration = accountGeneration
        record.accountMachineIDB64 = accountMachineIDB64
        record.activationPending = .init(
            linkID: created.linkID,
            revokeToken: created.revokeToken,
            replacesRevokeToken: existingActiveToken,
            uploadExpiresAt: created.uploadExpiresAt
        )
        try linkStore.save(record, for: accountID, store: store)

        // Send POST /complete with one automatic idempotent replay on transient drop.
        let receipt: BackupLinkReceipt
        do {
            receipt = try await sendCompleteUpload(
                linkID: created.linkID,
                revokeToken: created.revokeToken,
                replacesRevokeToken: existingActiveToken
            )
        } catch let err as BackupLinkError where err == .uploadInterrupted {
            // Idempotent replay once if response dropped right after server activated.
            receipt = try await sendCompleteUpload(
                linkID: created.linkID,
                revokeToken: created.revokeToken,
                replacesRevokeToken: existingActiveToken
            )
        }

        record.active = .init(
            linkID: receipt.linkID,
            url: receipt.url,
            revokeToken: receipt.revokeToken,
            createdAt: Date(),
            expiresAt: receipt.expiresAt
        )
        record.activationPending = nil
        try linkStore.save(record, for: accountID, store: store)
        return receipt
    }

    private func sendCompleteUpload(
        linkID: String,
        revokeToken: String,
        replacesRevokeToken: String?
    ) async throws -> BackupLinkReceipt {
        var bodyObj: [String: Any] = [:]
        if let replacesRevokeToken { bodyObj["replaces_revoke_token"] = replacesRevokeToken }
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)

        var req = URLRequest(url: endpointURL("/\(linkID)/complete"))
        req.httpMethod = "POST"
        req.setValue("Bearer \(revokeToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData

        let (data, http) = try await performDataRequest(req, context: .completeUpload)
        guard http.statusCode == 200 else {
            throw mapControlError(status: http.statusCode, data: data, context: .completeUpload)
        }
        guard let resp = try? Self.makeDecoder().decode(CompleteUploadResponse.self, from: data),
              resp.linkID == linkID,
              resp.maxDownloads == 1,
              let parsed = BackupLinkURL.parse(resp.url, allowLoopbackHost: allowLoopback ? "127.0.0.1" : nil),
              parsed.linkID == linkID else {
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }
        return BackupLinkReceipt(
            linkID: resp.linkID,
            url: parsed.canonicalURL,
            revokeToken: revokeToken,
            size: resp.size,
            expiresAt: resp.expiresAt
        )
    }

    // MARK: - Revoke

    func revokeLink(linkID: String, revokeToken: String) async throws -> BackupLinkRevokeOutcome {
        var req = URLRequest(url: endpointURL("/\(linkID)"))
        req.httpMethod = "DELETE"
        req.setValue("Bearer \(revokeToken)", forHTTPHeaderField: "Authorization")

        let (data, http) = try await performDataRequest(req, context: .revoke)
        if http.statusCode == 204 { return .revoked }
        let code = (try? Self.makeDecoder().decode(WireErrorEnvelope.self, from: data))?.error.code
        if http.statusCode == 410 {
            switch code {
            case "link_used": throw BackupLinkError.revokeUsed
            case "link_revoked": return .revoked
            case "link_expired": return .expiredOrMissing
            default: throw BackupLinkError.revokeFailed(category: "http_status_410")
            }
        }
        if http.statusCode == 404 {
            return .expiredOrMissing
        }
        throw BackupLinkError.revokeFailed(category: "http_status_\(http.statusCode)")
    }

    // MARK: - Download, Early Passphrase Check, Resume & Integrity

    func downloadAndVerify(
        linkID: String,
        passphrase: String,
        paths: CCHPaths,
        onPhase: @escaping @Sendable (BackupLinkDownloadPhase) -> Void
    ) async throws -> URL {
        let dlStore = BackupLinkDownloadStore(paths: paths)

        // P0-B Step 1: Check complete copy or length==size `.part` first before expiry/networking.
        let resolved = try dlStore.resolveLocalState(for: linkID)
        var state: BackupLinkDownloadStore.DownloadState
        var partURL: URL
        var currentBytes: UInt64

        switch resolved {
        case .complete(let completeURL):
            // Zero network requests: verify passphrase against local complete copy.
            onPhase(.verifyingPassword)
            let total = dlStore.fileSize(at: completeURL) ?? 0
            try verifyPassphraseOnFile(completeURL, totalSize: total, passphrase: passphrase)
            return completeURL

        case .incomplete(let st, let pURL, let bytes):
            state = st
            partURL = pURL
            currentBytes = bytes

        case .none:
            let claimID = Self.randomHexID(byteCount: 16)
            state = .init(linkID: linkID, claimID: claimID)
            try dlStore.saveState(state)
            partURL = dlStore.partURL(for: linkID)
            currentBytes = 0
        }

        // Ensure we have an active claimed session (idempotent via persisted claim_id).
        if state.downloadToken == nil || state.size == nil || state.etag == nil || state.sha256 == nil {
            onPhase(.verifyingPassword)
            let hadLocalPart = dlStore.fileSize(at: partURL) != nil && currentBytes > 0
            let prevETag = state.etag
            let prevSHA = state.sha256
            let claimed = try await claimSession(linkID: linkID, claimID: state.claimID, isCorruptRetry: state.corrupt)
            guard claimed.size >= BackupContainer.minContainerBytes,
                  claimed.size <= Self.maxAllowedDownloadBytes,
                  Self.isStrongETag(claimed.etag) else {
                throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
            }
            // P1-C①: If re-claimed the same version (etag & sha256 match), do NOT overwrite existing breakpoint.
            let sameVersion = hadLocalPart && prevETag == claimed.etag && prevSHA == claimed.sha256
            state.downloadToken = claimed.downloadToken
            state.size = claimed.size
            state.etag = claimed.etag
            state.sha256 = claimed.sha256
            state.expiresAt = claimed.expiresAt
            state.sessionIdleTimeoutSeconds = claimed.sessionIdleTimeoutSeconds
            state.sessionHardExpiresAt = claimed.sessionHardExpiresAt
            try dlStore.saveState(state)
            if !sameVersion {
                if hadLocalPart {
                    try dlStore.truncatePartToZero(for: linkID)
                } else {
                    try dlStore.ensureZeroPartFile(for: linkID)
                }
                currentBytes = 0
            }
        }

        guard let totalSize = state.size,
              let etag = state.etag,
              let expectedSHA = state.sha256 else {
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }

        // P1-C②: If corrupt retry, start fresh from 0 with existing download_token.
        if state.corrupt && currentBytes > 0 {
            try dlStore.truncatePartToZero(for: linkID)
            currentBytes = 0
        }

        // Step 2: Early passphrase verification via prefix Range (if not already cached).
        onPhase(.verifyingPassword)
        let initialTarget = min(totalSize, UInt64(BackupContainer.defaultProbeByteCount))
        if currentBytes < initialTarget {
            currentBytes = try await fetchRangeWithErrorSplit(
                linkID: linkID,
                state: &state,
                partURL: partURL,
                dlStore: dlStore,
                startOffset: currentBytes,
                endOffset: initialTarget - 1,
                totalSize: totalSize,
                etag: etag,
                reportProgress: false,
                onPhase: onPhase
            )
        }

        // Check if entire file arrived in the initial probe (P1-4).
        if currentBytes == totalSize {
            let completeURL = try await finalizeIfComplete(
                linkID: linkID,
                state: &state,
                partURL: partURL,
                expectedSHA: expectedSHA,
                dlStore: dlStore
            )
            try verifyPassphraseOnFile(completeURL, totalSize: totalSize, passphrase: passphrase)
            return completeURL
        }

        // Parse header to see if chunk_size > 1 MiB requires a second probe Range.
        let prefixForHeader = try readPrefix(from: partURL, maxBytes: Int(min(currentBytes, UInt64(BackupContainer.defaultProbeByteCount))))
        let headerInfo: BackupContainer.PrefixHeaderInfo
        do {
            headerInfo = try BackupContainer.inspectPrefixHeader(prefixForHeader, totalFileSize: totalSize)
        } catch {
            // Header itself is invalid/corrupt.
            state.corrupt = true
            try? dlStore.saveState(state)
            try? dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.corruptDownloadRetryable
        }

        if headerInfo.chunk0EndBytes > currentBytes {
            currentBytes = try await fetchRangeWithErrorSplit(
                linkID: linkID,
                state: &state,
                partURL: partURL,
                dlStore: dlStore,
                startOffset: currentBytes,
                endOffset: headerInfo.chunk0EndBytes - 1,
                totalSize: totalSize,
                etag: etag,
                reportProgress: false,
                onPhase: onPhase
            )
            if currentBytes == totalSize {
                let completeURL = try await finalizeIfComplete(
                    linkID: linkID,
                    state: &state,
                    partURL: partURL,
                    expectedSHA: expectedSHA,
                    dlStore: dlStore
                )
                try verifyPassphraseOnFile(completeURL, totalSize: totalSize, passphrase: passphrase)
                return completeURL
            }
        }

        // Verify passphrase on chunk 0 BEFORE downloading the rest of the file.
        let prefixForVerify = try readPrefix(from: partURL, maxBytes: Int(headerInfo.chunk0EndBytes))
        do {
            _ = try BackupContainer.verifyPassphrase(
                prefixData: prefixForVerify,
                totalFileSize: totalSize,
                passphrase: passphrase
            )
        } catch BackupContainer.Error.corruptOrWrongPassphrase {
            throw BackupLinkError.wrongPassword
        } catch {
            state.corrupt = true
            try? dlStore.saveState(state)
            try? dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.corruptDownloadRetryable
        }

        // Step 3: Password verified -> stream remaining bytes with Range resume.
        onPhase(.downloading(receivedBytes: currentBytes, totalBytes: totalSize))
        if currentBytes < totalSize {
            currentBytes = try await fetchRangeWithErrorSplit(
                linkID: linkID,
                state: &state,
                partURL: partURL,
                dlStore: dlStore,
                startOffset: currentBytes,
                endOffset: nil,
                totalSize: totalSize,
                etag: etag,
                reportProgress: true,
                onPhase: onPhase
            )
        }

        guard currentBytes == totalSize else {
            throw BackupLinkError.downloadInterrupted(receivedBytes: currentBytes, totalBytes: totalSize)
        }

        // Step 4: Full-file SHA-256 verification -> promote to local complete copy -> optional complete-download.
        return try await finalizeIfComplete(
            linkID: linkID,
            state: &state,
            partURL: partURL,
            expectedSHA: expectedSHA,
            dlStore: dlStore
        )
    }

    private func finalizeIfComplete(
        linkID: String,
        state: inout BackupLinkDownloadStore.DownloadState,
        partURL: URL,
        expectedSHA: String,
        dlStore: BackupLinkDownloadStore
    ) async throws -> URL {
        let actualSHA = try BackupLinkDownloadStore.sha256Hex(of: partURL)
        guard actualSHA == expectedSHA else {
            // P1-C②: mark corrupt=true, truncate .part, preserve download_token for same-session retry.
            state.corrupt = true
            try dlStore.saveState(state)
            try dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.corruptDownloadRetryable
        }
        let tokenForConfirm = state.downloadToken
        try dlStore.promotePartToComplete(dir: dlStore.directoryURL(for: linkID), state: &state)
        // Optional idempotent complete-download confirmation (restore does not depend on it).
        if let tokenForConfirm {
            await sendOptionalCompleteDownload(linkID: linkID, downloadToken: tokenForConfirm)
        }
        return dlStore.completeURL(for: linkID)
    }

    private func claimSession(linkID: String, claimID: String, isCorruptRetry: Bool) async throws -> ClaimSessionResponse {
        let body = try JSONSerialization.data(withJSONObject: ["claim_id": claimID])
        var req = URLRequest(url: endpointURL("/\(linkID)/download-session"))
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let (data, http) = try await performDataRequest(req, context: .claim)
        guard http.statusCode == 200 else {
            if isCorruptRetry && (http.statusCode == 403 || http.statusCode == 404 || http.statusCode == 410) {
                throw BackupLinkError.corruptDownloadUnrecoverable
            }
            throw mapControlError(status: http.statusCode, data: data, context: .claim)
        }
        guard let resp = try? Self.makeDecoder().decode(ClaimSessionResponse.self, from: data) else {
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }
        return resp
    }

    private func fetchRangeWithErrorSplit(
        linkID: String,
        state: inout BackupLinkDownloadStore.DownloadState,
        partURL: URL,
        dlStore: BackupLinkDownloadStore,
        startOffset: UInt64,
        endOffset: UInt64?,
        totalSize: UInt64,
        etag: String,
        reportProgress: Bool,
        onPhase: @escaping @Sendable (BackupLinkDownloadPhase) -> Void
    ) async throws -> UInt64 {
        guard let token = state.downloadToken else {
            throw state.corrupt ? BackupLinkError.corruptDownloadUnrecoverable : BackupLinkError.linkExpiredOrUsed
        }
        var req = URLRequest(url: endpointURL("/\(linkID)/payload"))
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let endOffset {
            req.setValue("bytes=\(startOffset)-\(endOffset)", forHTTPHeaderField: "Range")
        } else {
            req.setValue("bytes=\(startOffset)-", forHTTPHeaderField: "Range")
        }
        req.setValue(etag, forHTTPHeaderField: "If-Range")

        let bytesStream: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytesStream, response) = try await session.bytes(for: req, delegate: delegate)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if reportProgress {
                let current = dlStore.fileSize(at: partURL) ?? startOffset
                throw BackupLinkError.downloadInterrupted(receivedBytes: current, totalBytes: totalSize)
            }
            throw mapTransportError(error, context: .claim)
        }

        guard let http = response as? HTTPURLResponse else {
            if reportProgress {
                throw BackupLinkError.downloadInterrupted(receivedBytes: dlStore.fileSize(at: partURL) ?? startOffset, totalBytes: totalSize)
            }
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }

        if (300...399).contains(http.statusCode) {
            throw BackupLinkError.serviceUnavailable(category: "redirect_rejected")
        }

        if http.statusCode == 403 || http.statusCode == 404 || http.statusCode == 410 {
            if state.corrupt {
                dlStore.removeIncompleteDirectory(for: linkID)
                throw BackupLinkError.corruptDownloadUnrecoverable
            }
            if http.statusCode == 410 {
                dlStore.removeIncompleteDirectory(for: linkID)
                throw BackupLinkError.linkExpiredOrUsed
            }
            if http.statusCode == 404 {
                dlStore.removeIncompleteDirectory(for: linkID)
                throw BackupLinkError.invalidLink
            }
            // 403 invalid_download_token -> drop token and attempt re-claim if not corrupt.
            state.downloadToken = nil
            try? dlStore.saveState(state)
            let reclaimed = try await claimSession(linkID: linkID, claimID: state.claimID, isCorruptRetry: false)
            guard Self.isStrongETag(reclaimed.etag) else {
                throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
            }
            let sameVersion = (reclaimed.etag == etag && reclaimed.sha256 == state.sha256 && reclaimed.size == totalSize)
            state.downloadToken = reclaimed.downloadToken
            state.etag = reclaimed.etag
            state.sha256 = reclaimed.sha256
            state.size = reclaimed.size
            state.expiresAt = reclaimed.expiresAt
            state.sessionIdleTimeoutSeconds = reclaimed.sessionIdleTimeoutSeconds
            state.sessionHardExpiresAt = reclaimed.sessionHardExpiresAt
            try dlStore.saveState(state)
            if !sameVersion {
                try dlStore.truncatePartToZero(for: linkID)
                return try await fetchRangeWithErrorSplit(
                    linkID: linkID,
                    state: &state,
                    partURL: partURL,
                    dlStore: dlStore,
                    startOffset: 0,
                    endOffset: endOffset,
                    totalSize: reclaimed.size,
                    etag: reclaimed.etag,
                    reportProgress: reportProgress,
                    onPhase: onPhase
                )
            }
            return try await fetchRangeWithErrorSplit(
                linkID: linkID,
                state: &state,
                partURL: partURL,
                dlStore: dlStore,
                startOffset: startOffset,
                endOffset: endOffset,
                totalSize: totalSize,
                etag: etag,
                reportProgress: reportProgress,
                onPhase: onPhase
            )
        }

        if http.statusCode == 429 || (500...599).contains(http.statusCode) {
            if reportProgress {
                throw BackupLinkError.downloadInterrupted(receivedBytes: dlStore.fileSize(at: partURL) ?? startOffset, totalBytes: totalSize)
            }
            throw BackupLinkError.serviceUnavailable(category: "http_status_\(http.statusCode)")
        }

        // Strict 206 validation & error split (P1-C①).
        guard http.statusCode == 206 else {
            try? dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }
        guard let respETag = http.value(forHTTPHeaderField: "ETag"),
              Self.isStrongETag(respETag),
              respETag == etag else {
            // Strong ETag changed -> reset offset to 0.
            try? dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let parsedRange = Self.parseContentRange(contentRange),
              parsedRange.total == totalSize,
              parsedRange.start == startOffset else {
            // Size mismatch or 206 start != requested offset -> reset offset to 0.
            try? dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }

        let expectedBytes = parsedRange.end - parsedRange.start + 1
        let fd = Darwin.open(partURL.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == ENOSPC { throw BackupLinkError.diskFull }
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset, totalBytes: totalSize)
        }
        defer {
            _ = fsync(fd)
            close(fd)
        }
        _ = fchmod(fd, 0o600)
        guard lseek(fd, off_t(startOffset), SEEK_SET) == off_t(startOffset) else {
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset, totalBytes: totalSize)
        }

        var written: UInt64 = 0
        var chunkBuf = [UInt8]()
        chunkBuf.reserveCapacity(65_536)

        func flushBuffer() throws {
            guard !chunkBuf.isEmpty else { return }
            var off = 0
            while off < chunkBuf.count {
                let n = chunkBuf.withUnsafeBytes { raw in
                    Darwin.write(fd, raw.baseAddress!.advanced(by: off), chunkBuf.count - off)
                }
                if n < 0 && errno == EINTR { continue }
                if n < 0 {
                    if errno == ENOSPC { throw BackupLinkError.diskFull }
                    throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset + written, totalBytes: totalSize)
                }
                off += n
                written += UInt64(n)
            }
            chunkBuf.removeAll(keepingCapacity: true)
            if reportProgress {
                onPhase(.downloading(receivedBytes: startOffset + written, totalBytes: totalSize))
            }
        }

        do {
            for try await byte in bytesStream {
                try Task.checkCancellation()
                chunkBuf.append(byte)
                if chunkBuf.count >= 65_536 {
                    try flushBuffer()
                }
                if written + UInt64(chunkBuf.count) > expectedBytes {
                    break
                }
            }
            try flushBuffer()
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as BackupLinkError {
            throw err
        } catch {
            // P1-C①: Mid-206 disconnect / stream drop preserves already-written progress.
            _ = try? flushBuffer()
            let current = startOffset + written
            throw BackupLinkError.downloadInterrupted(receivedBytes: current, totalBytes: totalSize)
        }

        if written < expectedBytes {
            // Premature stream end preserves progress as downloadInterrupted.
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset + written, totalBytes: totalSize)
        }

        return startOffset + written
    }

    private func sendOptionalCompleteDownload(linkID: String, downloadToken: String) async {
        var req = URLRequest(url: endpointURL("/\(linkID)/complete-download"))
        req.httpMethod = "POST"
        req.setValue("Bearer \(downloadToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        _ = try? await performDataRequest(req, context: .completeDownload)
    }

    // MARK: - Low-Level HTTP Helpers

    private enum RequestContext {
        case upload, completeUpload, claim, completeDownload, revoke
    }

    private func performDataRequest(_ request: URLRequest, context: RequestContext) async throws -> (Data, HTTPURLResponse) {
        let box = DataTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let dataTask = session.dataTask(with: request) { [weak self] data, response, error in
                    guard let self else {
                        cont.resume(throwing: BackupLinkError.serviceUnavailable(category: "cancelled"))
                        return
                    }
                    if let id = box.taskID { self.delegate.unregister(taskID: id) }
                    if let error {
                        cont.resume(throwing: self.mapTransportError(error, context: context))
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        cont.resume(throwing: BackupLinkError.serviceUnavailable(category: "protocol_violation"))
                        return
                    }
                    if (300...399).contains(http.statusCode) {
                        cont.resume(throwing: BackupLinkError.serviceUnavailable(category: "redirect_rejected"))
                        return
                    }
                    cont.resume(returning: (data ?? Data(), http))
                }
                box.set(dataTask)
                dataTask.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func performFileUpload(
        fileURL: URL,
        fileSize: UInt64,
        to uploadURL: URL,
        headers: [String: String]?,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        var req = URLRequest(url: uploadURL)
        req.httpMethod = "PUT"
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let headers {
            for (k, v) in headers where k.lowercased() != "content-length" {
                req.setValue(v, forHTTPHeaderField: k)
            }
        }

        let box = UploadTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let task = session.uploadTask(with: req, fromFile: fileURL) { [weak self] _, response, error in
                    guard let self else {
                        cont.resume(throwing: BackupLinkError.uploadInterrupted)
                        return
                    }
                    if let id = box.taskID { self.delegate.unregister(taskID: id) }
                    if let error {
                        if (error as? URLError)?.code == .cancelled {
                            cont.resume(throwing: CancellationError())
                        } else {
                            cont.resume(throwing: BackupLinkError.uploadInterrupted)
                        }
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        cont.resume(throwing: BackupLinkError.uploadInterrupted)
                        return
                    }
                    if (300...399).contains(http.statusCode) {
                        cont.resume(throwing: BackupLinkError.serviceUnavailable(category: "redirect_rejected"))
                        return
                    }
                    guard http.statusCode == 200 || http.statusCode == 204 else {
                        cont.resume(throwing: BackupLinkError.uploadInterrupted)
                        return
                    }
                    onProgress(fileSize, fileSize)
                    cont.resume(returning: ())
                }
                box.set(task)
                delegate.registerUploadProgress(taskID: task.taskIdentifier, handler: onProgress)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func mapControlError(status: Int, data: Data, context: RequestContext) -> BackupLinkError {
        let code = (try? Self.makeDecoder().decode(WireErrorEnvelope.self, from: data))?.error.code
        switch context {
        case .upload:
            if status == 429 || (500...599).contains(status) {
                return .serviceUnavailable(category: "http_status_\(status)")
            }
            return .uploadInterrupted
        case .completeUpload:
            if status == 400 || status == 410 || status == 403 {
                return .uploadInterrupted
            }
            if status == 429 || (500...599).contains(status) {
                return .serviceUnavailable(category: "http_status_\(status)")
            }
            return .uploadInterrupted
        case .claim:
            if status == 404 { return .invalidLink }
            if status == 409 { return .linkInUse }
            if status == 410 { return .linkExpiredOrUsed }
            if status == 429 || (500...599).contains(status) {
                return .serviceUnavailable(category: "http_status_\(status)")
            }
            if code == "link_not_found" { return .invalidLink }
            return .serviceUnavailable(category: "http_status_\(status)")
        case .completeDownload:
            return .serviceUnavailable(category: "http_status_\(status)")
        case .revoke:
            if status == 410 && code == "link_used" { return .revokeUsed }
            return .revokeFailed(category: "http_status_\(status)")
        }
    }

    private func mapTransportError(_ error: Error, context: RequestContext) -> Error {
        if error is CancellationError { return error }
        if let urlErr = error as? URLError {
            if urlErr.code == .cancelled { return CancellationError() }
            let cat: String
            switch urlErr.code {
            case .timedOut: cat = "timeout"
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                cat = "tls_error"
            default:
                cat = "unreachable"
            }
            switch context {
            case .completeUpload: return BackupLinkError.uploadInterrupted
            case .revoke: return BackupLinkError.revokeFailed(category: cat)
            default: return BackupLinkError.serviceUnavailable(category: cat)
            }
        }
        switch context {
        case .completeUpload: return BackupLinkError.uploadInterrupted
        case .revoke: return BackupLinkError.revokeFailed(category: "unreachable")
        default: return BackupLinkError.serviceUnavailable(category: "unreachable")
        }
    }

    private func verifyPassphraseOnFile(_ url: URL, totalSize: UInt64, passphrase: String) throws {
        let initial = try readPrefix(from: url, maxBytes: Int(min(totalSize, UInt64(BackupContainer.defaultProbeByteCount))))
        let info = try BackupContainer.inspectPrefixHeader(initial, totalFileSize: totalSize)
        let prefix: Data
        if info.chunk0EndBytes > UInt64(initial.count) {
            prefix = try readPrefix(from: url, maxBytes: Int(info.chunk0EndBytes))
        } else {
            prefix = initial
        }
        do {
            _ = try BackupContainer.verifyPassphrase(prefixData: prefix, totalFileSize: totalSize, passphrase: passphrase)
        } catch BackupContainer.Error.corruptOrWrongPassphrase {
            throw BackupLinkError.wrongPassword
        } catch {
            throw BackupLinkError.corruptDownloadUnrecoverable
        }
    }

    private func readPrefix(from url: URL, maxBytes: Int) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BackupLinkError.corruptDownloadRetryable }
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: maxBytes)
        var total = 0
        while total < maxBytes {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: total), maxBytes - total)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            total += n
        }
        return Data(buf[0..<total])
    }

    private static func isStrongETag(_ etag: String) -> Bool {
        let trimmed = etag.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= 2 && trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"")
    }

    private static func parseContentRange(_ header: String) -> (start: UInt64, end: UInt64, total: UInt64)? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("bytes ") else { return nil }
        let rest = trimmed.dropFirst("bytes ".count)
        let parts = rest.split(separator: "/")
        guard parts.count == 2, let total = UInt64(parts[1]) else { return nil }
        let bounds = parts[0].split(separator: "-")
        guard bounds.count == 2, let start = UInt64(bounds[0]), let end = UInt64(bounds[1]), start <= end, end < total else {
            return nil
        }
        return (start, end, total)
    }

    private static func randomHexID(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

private final class DataTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    var taskID: Int? { lock.withLock { task?.taskIdentifier } }

    func set(_ task: URLSessionDataTask) {
        let shouldCancel = lock.withLock { () -> Bool in
            self.task = task
            return cancelled
        }
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        let current = lock.withLock { () -> URLSessionDataTask? in
            cancelled = true
            return task
        }
        current?.cancel()
    }
}

private final class UploadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionUploadTask?
    private var cancelled = false

    var taskID: Int? { lock.withLock { task?.taskIdentifier } }

    func set(_ task: URLSessionUploadTask) {
        let shouldCancel = lock.withLock { () -> Bool in
            self.task = task
            return cancelled
        }
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        let current = lock.withLock { () -> URLSessionUploadTask? in
            cancelled = true
            return task
        }
        current?.cancel()
    }
}
