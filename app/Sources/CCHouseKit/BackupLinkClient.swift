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
            (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || b == 0x2D
                || b == 0x5F
        }
    }

    static func parse(_ raw: String, allowLoopbackHost: String? = nil) -> BackupLinkURL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 2048 else { return nil }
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
        guard raw.utf8.count <= 2048, !raw.contains("#") else { return nil }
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
        guard host == host.lowercased() else { return nil }
        let pathSegments = components.percentEncodedPath.split(separator: "/")
        if pathSegments.contains(".") || pathSegments.contains("..") { return nil }
        guard let url = components.url, url.absoluteString.utf8.count <= 2048 else { return nil }
        return url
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
    case activationUnconfirmed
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
        case .activationUnconfirmed: return "activation_unconfirmed"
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
        case .activationUnconfirmed:
            return "上一次生成的链接还没确认，请连上网后再试。"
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

private final class ChunkedDownloadStream: @unchecked Sendable {
    private static let highWaterBytes = 8 * 1024 * 1024
    private static let lowWaterBytes = 2 * 1024 * 1024

    private let lock = NSLock()
    private weak var dataTask: URLSessionDataTask?
    private var responseContinuation: CheckedContinuation<URLResponse, Error>?
    private var receivedResponse: URLResponse?
    private var earlyFailure: Error?
    private var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var bufferedBytes = 0
    private var isSuspended = false
    private var finished = false

    let chunks: AsyncThrowingStream<Data, Error>

    init() {
        var cont: AsyncThrowingStream<Data, Error>.Continuation!
        self.chunks = AsyncThrowingStream<Data, Error>(bufferingPolicy: .unbounded) { c in
            cont = c
        }
        self.streamContinuation = cont
    }

    func attach(task: URLSessionDataTask) {
        lock.withLock { dataTask = task }
    }

    func awaitResponse() async throws -> URLResponse {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Result<URLResponse, Error>? = lock.withLock {
                if let resp = receivedResponse { return .success(resp) }
                if let err = earlyFailure { return .failure(err) }
                responseContinuation = cont
                return nil
            }
            if let immediate { cont.resume(with: immediate) }
        }
    }

    func deliver(response: URLResponse) {
        let cont: CheckedContinuation<URLResponse, Error>? = lock.withLock {
            guard receivedResponse == nil, earlyFailure == nil else { return nil }
            receivedResponse = response
            let c = responseContinuation
            responseContinuation = nil
            return c
        }
        cont?.resume(returning: response)
    }

    func yield(_ data: Data) {
        let (cont, taskToSuspend): (AsyncThrowingStream<Data, Error>.Continuation?, URLSessionDataTask?) = lock.withLock {
            guard !finished else { return (nil, nil) }
            bufferedBytes += data.count
            var suspendTask: URLSessionDataTask?
            if !isSuspended && bufferedBytes >= Self.highWaterBytes {
                isSuspended = true
                suspendTask = dataTask
            }
            return (streamContinuation, suspendTask)
        }
        cont?.yield(data)
        taskToSuspend?.suspend()
    }

    func noteConsumed(_ byteCount: Int) {
        let taskToResume: URLSessionDataTask? = lock.withLock {
            bufferedBytes = max(0, bufferedBytes - byteCount)
            guard !finished && isSuspended && bufferedBytes <= Self.lowWaterBytes else { return nil }
            isSuspended = false
            return dataTask
        }
        taskToResume?.resume()
    }

    func complete(error: Error?) {
        let (respCont, streamCont): (CheckedContinuation<URLResponse, Error>?, AsyncThrowingStream<Data, Error>.Continuation?) = lock.withLock {
            isSuspended = false
            let rc: CheckedContinuation<URLResponse, Error>?
            if receivedResponse == nil && earlyFailure == nil {
                let err = error ?? URLError(.unknown)
                earlyFailure = err
                rc = responseContinuation
                responseContinuation = nil
            } else {
                rc = nil
            }
            let sc: AsyncThrowingStream<Data, Error>.Continuation?
            if !finished {
                finished = true
                sc = streamContinuation
                streamContinuation = nil
            } else {
                sc = nil
            }
            return (rc, sc)
        }
        if let respCont {
            respCont.resume(throwing: error ?? URLError(.unknown))
        }
        if let streamCont {
            if let error {
                streamCont.finish(throwing: error)
            } else {
                streamCont.finish()
            }
        }
    }
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var rejectedRedirectTaskIDs: Set<Int> = []
    private var uploadProgressHandlers: [Int: @Sendable (UInt64, UInt64) -> Void] = [:]
    private var downloadStreams: [Int: ChunkedDownloadStream] = [:]

    func registerUploadProgress(taskID: Int, handler: @escaping @Sendable (UInt64, UInt64) -> Void) {
        lock.withLock { uploadProgressHandlers[taskID] = handler }
    }

    func registerDownloadStream(taskID: Int, stream: ChunkedDownloadStream) {
        lock.withLock { downloadStreams[taskID] = stream }
    }

    func unregister(taskID: Int) {
        let stream: ChunkedDownloadStream? = lock.withLock {
            uploadProgressHandlers.removeValue(forKey: taskID)
            rejectedRedirectTaskIDs.remove(taskID)
            return downloadStreams.removeValue(forKey: taskID)
        }
        stream?.complete(error: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.withLock { _ = rejectedRedirectTaskIDs.insert(task.taskIdentifier) }
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let stream = lock.withLock { downloadStreams[dataTask.taskIdentifier] }
        guard let stream else {
            completionHandler(.allow)
            return
        }
        stream.deliver(response: response)
        if let http = response as? HTTPURLResponse, http.statusCode == 206 {
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        let stream = lock.withLock { downloadStreams[dataTask.taskIdentifier] }
        stream?.yield(data)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let stream = lock.withLock { downloadStreams.removeValue(forKey: task.taskIdentifier) }
        stream?.complete(error: error)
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
        let uploadedBytes: UInt64?

        enum CodingKeys: String, CodingKey {
            case code
            case maxSizeBytes = "max_size_bytes"
            case retryAfterSeconds = "retry_after_seconds"
            case uploadedBytes = "uploaded_bytes"
        }
    }
    let error: Detail
    let uploadedBytes: UInt64?

    enum CodingKeys: String, CodingKey {
        case error
        case uploadedBytes = "uploaded_bytes"
    }
}

private struct CreateUploadResponse: Decodable {
    let linkID: String
    let uploadURL: String
    let uploadMethod: String
    let uploadHeaders: [String: String]?
    let uploadChunkSize: UInt64
    let uploadExpiresAt: Date
    let revokeToken: String
    let maxSizeBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case linkID = "link_id"
        case uploadURL = "upload_url"
        case uploadMethod = "upload_method"
        case uploadHeaders = "upload_headers"
        case uploadChunkSize = "upload_chunk_size"
        case uploadExpiresAt = "upload_expires_at"
        case revokeToken = "revoke_token"
        case maxSizeBytes = "max_size_bytes"
    }
}

private struct ChunkUploadOKResponse: Decodable {
    let uploadedBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case uploadedBytes = "uploaded_bytes"
    }
}

private struct UploadBreakpointResponse: Decodable {
    let uploadedBytes: UInt64
    let size: UInt64
    let uploadExpiresAt: Date

    enum CodingKeys: String, CodingKey {
        case uploadedBytes = "uploaded_bytes"
        case size
        case uploadExpiresAt = "upload_expires_at"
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

private enum ReclaimVersionSignal: Error {
    case versionChangedRestartProbe
}

// MARK: - BackupLinkClient

final class BackupLinkClient: @unchecked Sendable {
    static let productionBaseURL = URL(string: "https://backup.cchouse.app")!
    static let fixedUserAgent = "cchouse"
    static let minUploadChunkSize: UInt64 = 1_048_576
    static let maxUploadChunkSize: UInt64 = 67_108_864
    static let maxUploadFailureBudget: Int = 64
    private static let apiPrefix = "/api/v1/backup-links"
    private static let maxAllowedDownloadBytes: UInt64 = BackupContainer.defaultMaxPlaintextBytes + 64 * 1024 * 1024

    private let delegate = NoRedirectSessionDelegate()
    private let session: URLSession

    #if DEBUG
    var baseURLForTesting: URL?
    var allowsLoopbackHTTPForTesting = false
    var simulateDiskFullForTesting = false
    var uploadRetryDelayNanosecondsForTesting: UInt64?
    var nowForTesting: (@Sendable () -> Date)?
    var onBeforePreCompleteSHA256ChunkForTesting: (@Sendable () -> Void)?
    #endif

    private var currentNow: Date {
        #if DEBUG
        if let nowForTesting { return nowForTesting() }
        #endif
        return Date()
    }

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
        // P1-7: Fixed User-Agent without version, OS info, or process name.
        config.httpAdditionalHeaders = ["User-Agent": Self.fixedUserAgent]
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

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(Self.fixedUserAgent, forHTTPHeaderField: "User-Agent")
        return req
    }

    private static func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    // MARK: - Upload & Activate (P1-1, P1-2, P1-3, P2-2)

    /// Reconciles any unverified `activation_pending` record before any explicit online action
    /// (generate or revoke). Reads once and refuses if the secret file is unreadable/corrupt (P1-A).
    /// Definitive 4xx rejections clear `activation_pending` and keep `active`; network/5xx keep it.
    func reconcilePendingActivationIfNeeded(
        accountID: AccountID,
        accountMachineIDB64: String,
        store: AccountStore
    ) async throws -> BackupLinkRecord? {
        let initial: BackupLinkRecord?
        switch store.readBackupLinkRecord(for: accountID, expectedMachineIDB64: accountMachineIDB64) {
        case .unreadable:
            throw BackupLinkError.uploadInterrupted
        case .missing:
            return nil
        case .loaded(let rec):
            initial = rec
        }
        return try await reconcileLoadedRecord(initial, accountID: accountID, store: store)
    }

    private func reconcileLoadedRecord(
        _ loaded: BackupLinkRecord?,
        accountID: AccountID,
        store: AccountStore
    ) async throws -> BackupLinkRecord? {
        guard var record = loaded, let pending = record.activationPending else {
            return loaded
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
            try store.saveBackupLinkRecord(record, for: accountID)
            return record
        } catch let err as BackupLinkError where err == .uploadInterrupted {
            // Definitive 4xx rejection -> clear activationPending and keep previous active.
            record.activationPending = nil
            try store.saveBackupLinkRecord(record, for: accountID)
            return record
        } catch {
            // Network error / 5xx -> keep activationPending & block further actions.
            throw BackupLinkError.activationUnconfirmed
        }
    }

    func uploadAndActivate(
        fileURL: URL,
        accountID: AccountID,
        accountMachineIDB64: String,
        store: AccountStore,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> BackupLinkReceipt {
        // P1-A: Read once at entry. If unreadable or undecodable, abort before any network request and touch nothing.
        let initialRecord: BackupLinkRecord?
        switch store.readBackupLinkRecord(for: accountID, expectedMachineIDB64: accountMachineIDB64) {
        case .unreadable:
            throw BackupLinkError.uploadInterrupted
        case .missing:
            initialRecord = nil
        case .loaded(let rec):
            initialRecord = rec
        }

        // P1-1: Reconcile any unverified activation_pending using the single read result.
        let existingRecord = try await reconcileLoadedRecord(initialRecord, accountID: accountID, store: store)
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
        var createReq = makeRequest(url: endpointURL(""), method: "POST")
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
              created.uploadChunkSize >= Self.minUploadChunkSize,
              created.uploadChunkSize <= Self.maxUploadChunkSize,
              BackupLinkURL.isValidLinkID(created.linkID),
              let uploadURL = BackupLinkURL.validateUploadURL(created.uploadURL, allowLoopbackHTTP: allowLoopback),
              BackupLinkURL.validateUploadHeaders(created.uploadHeaders) else {
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }
        // Unified pre-complete cleanup: any exit before /complete is sent (failure, cancellation,
        // protocol error, or max_size_bytes mismatch) sends one best-effort DELETE (detached, 5s timeout).
        var completeSent = false
        var record = existingRecord ?? BackupLinkRecord(
            accountMachineIDB64: accountMachineIDB64,
            active: nil,
            activationPending: nil
        )
        do {
            // P2: Check size against server's returned max_size_bytes before PUT.
            if created.maxSizeBytes > 0 && fileSize > created.maxSizeBytes {
                throw BackupLinkError.payloadTooLarge(actualBytes: fileSize, maxBytes: created.maxSizeBytes)
            }

            // Step 2: Single-path chunked PUT upload with breakpoint query, halving on 524/5xx, and 409 handling.
            try await performChunkedFileUpload(
                fileURL: fileURL,
                fileSize: fileSize,
                sha256: sha256,
                uploadURL: uploadURL,
                headers: created.uploadHeaders,
                initialChunkSize: created.uploadChunkSize,
                uploadExpiresAt: created.uploadExpiresAt,
                onProgress: onProgress
            )

            // P1-2: Check cancellation after pre-complete SHA-256 verification and before persisting activation_pending.
            try Task.checkCancellation()

            // Step 3 (P1-D + P1-1 + P1-3): Atomically persist `activation_pending` inside AccountStore lock BEFORE complete.
            record.accountMachineIDB64 = accountMachineIDB64
            record.activationPending = .init(
                linkID: created.linkID,
                revokeToken: created.revokeToken,
                replacesRevokeToken: existingActiveToken,
                uploadExpiresAt: created.uploadExpiresAt
            )
            try store.saveBackupLinkRecord(record, for: accountID)
        } catch {
            if !completeSent {
                await bestEffortDeleteUnactivatedLink(linkID: created.linkID, revokeToken: created.revokeToken)
            }
            throw error
        }

        // P1-1 & P1-3: Unified classification across first attempt and automatic replay (max 2 attempts).
        // Definitive 4xx rejection (except 429) sends best-effort DELETE, clears activationPending, and preserves prior active.
        // Network/5xx/429 indeterminate outcomes do NOT DELETE and keep activationPending.
        completeSent = true
        var completedReceipt: BackupLinkReceipt?
        for attempt in 0..<2 {
            do {
                completedReceipt = try await sendCompleteUpload(
                    linkID: created.linkID,
                    revokeToken: created.revokeToken,
                    replacesRevokeToken: existingActiveToken
                )
                break
            } catch let err as BackupLinkError where err == .uploadInterrupted {
                await bestEffortDeleteUnactivatedLink(linkID: created.linkID, revokeToken: created.revokeToken)
                record.activationPending = nil
                try? store.saveBackupLinkRecord(record, for: accountID)
                throw err
            } catch let err as BackupLinkError where err == .activationUnconfirmed {
                if attempt == 0 { continue }
                throw err
            }
        }
        guard let receipt = completedReceipt else {
            throw BackupLinkError.activationUnconfirmed
        }

        record.active = .init(
            linkID: receipt.linkID,
            url: receipt.url,
            revokeToken: receipt.revokeToken,
            createdAt: Date(),
            expiresAt: receipt.expiresAt
        )
        record.activationPending = nil
        try store.saveBackupLinkRecord(record, for: accountID)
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

        var req = makeRequest(url: endpointURL("/\(linkID)/complete"), method: "POST")
        req.setValue("Bearer \(revokeToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData

        let (data, http) = try await performDataRequest(req, context: .completeUpload)
        guard http.statusCode == 200 else {
            // P1-1: Any 4xx (except 429 rate limit) is a definitive rejection -> clear pending & report uploadInterrupted.
            // Only network errors, 429, and 5xx are indeterminate -> keep pending & report activationUnconfirmed.
            if (400...499).contains(http.statusCode) && http.statusCode != 429 {
                throw BackupLinkError.uploadInterrupted
            }
            throw BackupLinkError.activationUnconfirmed
        }
        guard let resp = try? Self.makeDecoder().decode(CompleteUploadResponse.self, from: data),
              resp.linkID == linkID,
              resp.maxDownloads == 1,
              let parsed = BackupLinkURL.parse(resp.url, allowLoopbackHost: allowLoopback ? "127.0.0.1" : nil),
              parsed.linkID == linkID else {
            throw BackupLinkError.activationUnconfirmed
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
        var req = makeRequest(url: endpointURL("/\(linkID)"), method: "DELETE")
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
        // Bounded outer loop handles at most 1 version-change restart after 403 reclaim (P1-6).
        for attempt in 0..<2 {
            do {
                return try await runDownloadAttempt(
                    linkID: linkID,
                    passphrase: passphrase,
                    paths: paths,
                    allowReclaim: attempt == 0,
                    onPhase: onPhase
                )
            } catch ReclaimVersionSignal.versionChangedRestartProbe where attempt == 0 {
                continue
            }
        }
        throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
    }

    private func runDownloadAttempt(
        linkID: String,
        passphrase: String,
        paths: CCHPaths,
        allowReclaim: Bool,
        onPhase: @escaping @Sendable (BackupLinkDownloadPhase) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        let dlStore = BackupLinkDownloadStore(paths: paths)

        // P0-B Step 1: Check complete copy or length==size `.part` first before expiry/networking.
        let resolved = try dlStore.resolveLocalState(for: linkID)
        var state: BackupLinkDownloadStore.DownloadState
        var partURL: URL
        var currentBytes: UInt64

        switch resolved {
        case .complete(let completeURL):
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
            let claimed = try await claimSession(
                linkID: linkID,
                claimID: state.claimID,
                isCorruptRetry: state.corrupt,
                dlStore: dlStore
            )
            guard claimed.size >= BackupContainer.minContainerBytes,
                  claimed.size <= Self.maxAllowedDownloadBytes,
                  Self.isStrongETag(claimed.etag) else {
                throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
            }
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

        // Step 2: Always run early passphrase verification on chunk 0 BEFORE entering .downloading
        // (including after a corrupt retry, P1-B), while preserving corrupt error priority and any new breakpoint.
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
                allowReclaim: allowReclaim,
                onPhase: onPhase
            )
        }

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

        let prefixForHeader = try readPrefix(from: partURL, maxBytes: Int(min(currentBytes, UInt64(BackupContainer.defaultProbeByteCount))))
        let headerInfo: BackupContainer.PrefixHeaderInfo
        do {
            headerInfo = try BackupContainer.inspectPrefixHeader(prefixForHeader, totalFileSize: totalSize)
        } catch {
            state.corrupt = true
            try dlStore.saveState(state)
            try dlStore.truncatePartToZero(for: linkID)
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
                allowReclaim: allowReclaim,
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
            try dlStore.saveState(state)
            try dlStore.truncatePartToZero(for: linkID)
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
                allowReclaim: allowReclaim,
                onPhase: onPhase
            )
        }

        guard currentBytes == totalSize else {
            if Task.isCancelled { throw CancellationError() }
            throw BackupLinkError.downloadInterrupted(receivedBytes: currentBytes, totalBytes: totalSize)
        }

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
            // P1-4: First corrupt detection truncates once & sets corrupt=true; keeps download_token.
            state.corrupt = true
            try dlStore.saveState(state)
            try dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.corruptDownloadRetryable
        }
        let tokenForConfirm = state.downloadToken
        try dlStore.promotePartToComplete(dir: dlStore.directoryURL(for: linkID), state: &state)
        if let tokenForConfirm {
            await sendOptionalCompleteDownload(linkID: linkID, downloadToken: tokenForConfirm)
        }
        return dlStore.completeURL(for: linkID)
    }

    private func claimSession(
        linkID: String,
        claimID: String,
        isCorruptRetry: Bool,
        dlStore: BackupLinkDownloadStore
    ) async throws -> ClaimSessionResponse {
        let body = try JSONSerialization.data(withJSONObject: ["claim_id": claimID])
        var req = makeRequest(url: endpointURL("/\(linkID)/download-session"), method: "POST")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let (data, http) = try await performDataRequest(req, context: .claim)
        guard http.statusCode == 200 else {
            // P1-6: Clean incomplete directory on terminal 404/410 without touching any complete copy.
            if http.statusCode == 404 || http.statusCode == 410 {
                dlStore.removeIncompleteDirectory(for: linkID)
            }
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
        allowReclaim: Bool,
        onPhase: @escaping @Sendable (BackupLinkDownloadPhase) -> Void
    ) async throws -> UInt64 {
        try Task.checkCancellation()
        guard let token = state.downloadToken else {
            throw state.corrupt ? BackupLinkError.corruptDownloadUnrecoverable : BackupLinkError.linkExpiredOrUsed
        }
        var req = makeRequest(url: endpointURL("/\(linkID)/payload"), method: "GET")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let endOffset {
            req.setValue("bytes=\(startOffset)-\(endOffset)", forHTTPHeaderField: "Range")
        } else {
            req.setValue("bytes=\(startOffset)-", forHTTPHeaderField: "Range")
        }
        req.setValue(etag, forHTTPHeaderField: "If-Range")

        let stream = ChunkedDownloadStream()
        let dataTask = session.dataTask(with: req)
        stream.attach(task: dataTask)
        delegate.registerDownloadStream(taskID: dataTask.taskIdentifier, stream: stream)
        defer {
            dataTask.cancel()
            delegate.unregister(taskID: dataTask.taskIdentifier)
        }

        let response: URLResponse
        do {
            response = try await withTaskCancellationHandler {
                dataTask.resume()
                return try await stream.awaitResponse()
            } onCancel: {
                dataTask.cancel()
            }
        } catch {
            // P2-4: Check Task.isCancelled first so cancellation never surfaces as downloadInterrupted.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if reportProgress {
                let current = dlStore.fileSize(at: partURL) ?? startOffset
                throw BackupLinkError.downloadInterrupted(receivedBytes: current, totalBytes: totalSize)
            }
            throw mapTransportError(error, context: .claim)
        }

        if Task.isCancelled { throw CancellationError() }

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
            // P1-6: 403 -> re-claim at most once (no unbounded recursion).
            guard allowReclaim else {
                throw BackupLinkError.linkExpiredOrUsed
            }
            state.downloadToken = nil
            try dlStore.saveState(state)
            let reclaimed = try await claimSession(
                linkID: linkID,
                claimID: state.claimID,
                isCorruptRetry: false,
                dlStore: dlStore
            )
            guard reclaimed.size >= BackupContainer.minContainerBytes,
                  reclaimed.size <= Self.maxAllowedDownloadBytes,
                  Self.isStrongETag(reclaimed.etag) else {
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
                // P1-6: Version changed -> truncate and restart size check + early password verification.
                try dlStore.truncatePartToZero(for: linkID)
                throw ReclaimVersionSignal.versionChangedRestartProbe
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
                allowReclaim: false,
                onPhase: onPhase
            )
        }

        // P1-5: 416 range_not_satisfiable -> delete/truncate .part to 0 and report downloadInterrupted
        // so the next retry starts cleanly from bytes=0-.
        if http.statusCode == 416 {
            try dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.downloadInterrupted(receivedBytes: 0, totalBytes: totalSize)
        }

        // P1-5: 408, 429, 5xx are transient -> preserve progress!
        if http.statusCode == 408 || http.statusCode == 429 || (500...599).contains(http.statusCode) {
            if reportProgress {
                throw BackupLinkError.downloadInterrupted(receivedBytes: dlStore.fileSize(at: partURL) ?? startOffset, totalBytes: totalSize)
            }
            throw BackupLinkError.serviceUnavailable(category: "http_status_\(http.statusCode)")
        }

        // P1-5: Non-206 or missing required headers (ETag, Content-Range, Accept-Ranges: bytes)
        // are treated as invalid/transient -> preserve breakpoint, do NOT reset.
        let acceptRanges = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() ?? ""
        let hasBytesRangeSupport = acceptRanges.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespaces) == "bytes"
        }
        guard http.statusCode == 206,
              hasBytesRangeSupport,
              let respETag = http.value(forHTTPHeaderField: "ETag"),
              let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let parsedRange = Self.parseContentRange(contentRange) else {
            if reportProgress {
                throw BackupLinkError.downloadInterrupted(receivedBytes: dlStore.fileSize(at: partURL) ?? startOffset, totalBytes: totalSize)
            }
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }

        // Weak ETag is transient/malformed -> preserve progress.
        guard Self.isStrongETag(respETag) else {
            if reportProgress {
                throw BackupLinkError.downloadInterrupted(receivedBytes: dlStore.fileSize(at: partURL) ?? startOffset, totalBytes: totalSize)
            }
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }

        // P1-5: Reset offset to 0 ONLY for the 3 contract conditions:
        // (1) strong ETag changed, (2) size mismatch, (3) 206 start != requested offset.
        if respETag != etag || parsedRange.total != totalSize || parsedRange.start != startOffset {
            try dlStore.truncatePartToZero(for: linkID)
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }

        // P1-5: In probe stage, strictly verify Content-Range end <= requested endOffset.
        if let endOffset, parsedRange.end > endOffset {
            throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
        }

        let expectedBytes = parsedRange.end - parsedRange.start + 1

        #if DEBUG
        if simulateDiskFullForTesting {
            throw BackupLinkError.diskFull
        }
        #endif

        // P2-1: Single fd for fstat length check, lseek verification, write, fchmod, and fsync (no swallowed errors).
        let fd = Darwin.open(partURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == ENOSPC { throw BackupLinkError.diskFull }
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset, totalBytes: totalSize)
        }
        var closed = false
        func closeFD() {
            if !closed {
                close(fd)
                closed = true
            }
        }
        defer { closeFD() }

        guard fchmod(fd, 0o600) == 0 else {
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset, totalBytes: totalSize)
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset, totalBytes: totalSize)
        }
        let actualOffset = UInt64(max(st.st_size, 0))
        guard actualOffset == startOffset else {
            throw BackupLinkError.downloadInterrupted(receivedBytes: actualOffset, totalBytes: totalSize)
        }
        guard lseek(fd, off_t(startOffset), SEEK_SET) == off_t(startOffset) else {
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset, totalBytes: totalSize)
        }

        var written: UInt64 = 0
        var lastReportedWritten: UInt64 = 0
        var nextProgressReport = ContinuousClock.now
        let progressByteStep: UInt64 = 262_144
        let progressInterval: Duration = .milliseconds(100)

        func emitProgressIfNeeded(force: Bool = false) {
            guard reportProgress else { return }
            let now = ContinuousClock.now
            if force || (written - lastReportedWritten) >= progressByteStep || now >= nextProgressReport {
                lastReportedWritten = written
                nextProgressReport = now.advanced(by: progressInterval)
                onPhase(.downloading(receivedBytes: startOffset + written, totalBytes: totalSize))
            }
        }

        func writeChunk(_ chunk: Data) throws {
            guard !chunk.isEmpty else { return }
            try chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var off = 0
                while off < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: off), raw.count - off)
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 {
                        if errno == ENOSPC { throw BackupLinkError.diskFull }
                        throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset + written, totalBytes: totalSize)
                    }
                    off += n
                    written += UInt64(n)
                }
            }
            emitProgressIfNeeded(force: written == expectedBytes)
        }

        do {
            try await withTaskCancellationHandler {
                for try await chunk in stream.chunks {
                    defer { stream.noteConsumed(chunk.count) }
                    try Task.checkCancellation()
                    if chunk.isEmpty { continue }
                    // P1-5: Never write beyond expectedBytes.
                    guard UInt64(chunk.count) <= expectedBytes - written else {
                        throw BackupLinkError.serviceUnavailable(category: "protocol_violation")
                    }
                    try writeChunk(chunk)
                }
            } onCancel: {
                dataTask.cancel()
            }
            if written > lastReportedWritten {
                emitProgressIfNeeded(force: true)
            }
        } catch let err as BackupLinkError {
            if fsync(fd) != 0 && errno == ENOSPC { throw BackupLinkError.diskFull }
            throw err
        } catch {
            if fsync(fd) != 0 && errno == ENOSPC { throw BackupLinkError.diskFull }
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset + written, totalBytes: totalSize)
        }

        // P2-1: Propagate fsync error.
        guard fsync(fd) == 0 else {
            if errno == ENOSPC { throw BackupLinkError.diskFull }
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset + written, totalBytes: totalSize)
        }

        if written < expectedBytes {
            if Task.isCancelled { throw CancellationError() }
            throw BackupLinkError.downloadInterrupted(receivedBytes: startOffset + written, totalBytes: totalSize)
        }

        return startOffset + written
    }

    private func sendOptionalCompleteDownload(linkID: String, downloadToken: String) async {
        var req = makeRequest(url: endpointURL("/\(linkID)/complete-download"), method: "POST")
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
        try Task.checkCancellation()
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

    private enum PutChunkOutcome {
        case advanced(UInt64)
        case offsetMismatch(UInt64)
        case inProgress(retryAfterSeconds: Int?)
        case conflict
        case definitiveReject
        case redirectRejected
        case transient(retryAfterSeconds: Int?)
    }

    private enum BreakpointQueryOutcome {
        case ok(uploadedBytes: UInt64, expiresAt: Date)
        case definitiveReject
        case redirectRejected
        case transient
    }

    private func uploadRetrySleep(
        retryAfterSeconds: Int? = nil,
        attempt: Int = 1,
        deadline: Date
    ) async throws -> Bool {
        try Task.checkCancellation()
        let remaining = deadline.timeIntervalSince(currentNow)
        guard remaining > 0 else { return false }
        #if DEBUG
        if let custom = uploadRetryDelayNanosecondsForTesting {
            if let retryAfterSeconds, Double(retryAfterSeconds) >= remaining {
                return false
            }
            try await Task.sleep(nanoseconds: custom)
            return currentNow < deadline
        }
        #endif
        let secs: Double
        if let retryAfterSeconds, retryAfterSeconds > 0 {
            if Double(retryAfterSeconds) >= remaining { return false }
            secs = Double(min(retryAfterSeconds, 30))
        } else {
            secs = min(pow(2.0, Double(max(attempt - 1, 0))) * 0.5, 8.0)
        }
        let bounded = min(secs, remaining)
        guard bounded > 0 else { return false }
        try await Task.sleep(nanoseconds: UInt64(bounded * 1_000_000_000))
        return currentNow < deadline
    }

    /// Sends a detached, non-cancellable DELETE with a 5s timeout to release an unactivated link.
    /// Failures are ignored so cancellation or error reporting is never blocked.
    private func bestEffortDeleteUnactivatedLink(linkID: String, revokeToken: String) async {
        var req = makeRequest(url: endpointURL("/\(linkID)"), method: "DELETE")
        req.setValue("Bearer \(revokeToken)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 5
        let request = req
        let session = self.session
        let delegate = self.delegate
        await Task.detached(priority: .utility) {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let task = session.dataTask(with: request) { _, _, _ in
                    cont.resume()
                }
                let taskID = task.taskIdentifier
                task.resume()
                _ = (delegate, taskID)
            }
        }.value
    }

    private func performChunkedFileUpload(
        fileURL: URL,
        fileSize: UInt64,
        sha256: String,
        uploadURL: URL,
        headers: [String: String]?,
        initialChunkSize: UInt64,
        uploadExpiresAt: Date,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        try Task.checkCancellation()

        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BackupLinkError.uploadInterrupted }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              UInt64(max(st.st_size, 0)) == fileSize else {
            throw BackupLinkError.uploadInterrupted
        }

        final class MonotonicProgress: @unchecked Sendable {
            private let lock = NSLock()
            private var highWater: UInt64 = 0
            let total: UInt64
            let callback: @Sendable (UInt64, UInt64) -> Void

            init(total: UInt64, callback: @escaping @Sendable (UInt64, UInt64) -> Void) {
                self.total = total
                self.callback = callback
            }

            func report(_ bytes: UInt64) {
                let clamped = min(bytes, total)
                let reported: UInt64 = lock.withLock {
                    if clamped > highWater { highWater = clamped }
                    return highWater
                }
                callback(reported, total)
            }
        }
        let progress = MonotonicProgress(total: fileSize, callback: onProgress)
        progress.report(0)

        var uploadedBytes: UInt64 = 0
        var currentChunkSize: UInt64 = initialChunkSize
        var deadline: Date = uploadExpiresAt
        var failureCount = 0
        var failedAtMinChunk = false
        var didHalveOnCurrentOffset = false
        var consecutiveMismatchCount = 0
        var consecutiveInProgressCount = 0

        func consumeFailureBudget() -> Bool {
            failureCount += 1
            return failureCount < Self.maxUploadFailureBudget && currentNow < deadline
        }

        while uploadedBytes < fileSize {
            try Task.checkCancellation()
            guard currentNow < deadline, failureCount < Self.maxUploadFailureBudget else {
                throw BackupLinkError.uploadInterrupted
            }

            // P1-2: Verify source file size via fstat before every chunk read.
            var chunkStat = stat()
            guard fstat(fd, &chunkStat) == 0,
                  (chunkStat.st_mode & S_IFMT) == S_IFREG,
                  UInt64(max(chunkStat.st_size, 0)) == fileSize else {
                throw BackupLinkError.uploadInterrupted
            }

            let remaining = fileSize - uploadedBytes
            let chunkLen = min(currentChunkSize, remaining)
            let start = uploadedBytes
            let end = start + chunkLen - 1

            let chunkData = try readExactRange(fd: fd, offset: start, length: Int(chunkLen))

            let outcome = try await sendPutChunk(
                data: chunkData,
                start: start,
                end: end,
                totalSize: fileSize,
                to: uploadURL,
                headers: headers,
                onChunkSent: { sentInChunk in
                    progress.report(start + min(sentInChunk, chunkLen))
                }
            )

            switch outcome {
            case .advanced(let newOffset):
                // P1-1: PUT 200/204 must land exactly on end + 1 and never regress or exceed fileSize.
                guard newOffset == end + 1, newOffset >= uploadedBytes, newOffset <= fileSize else {
                    throw BackupLinkError.uploadInterrupted
                }
                uploadedBytes = newOffset
                progress.report(uploadedBytes)
                failedAtMinChunk = false
                didHalveOnCurrentOffset = false
                consecutiveMismatchCount = 0
                consecutiveInProgressCount = 0

            case .offsetMismatch(let serverOffset):
                guard consumeFailureBudget() else { throw BackupLinkError.uploadInterrupted }
                // P1-1: Never allow uploaded_bytes to regress below local confirmed offset or exceed fileSize.
                guard serverOffset >= uploadedBytes, serverOffset <= fileSize else {
                    throw BackupLinkError.uploadInterrupted
                }
                consecutiveMismatchCount += 1
                guard consecutiveMismatchCount <= 8 else {
                    throw BackupLinkError.uploadInterrupted
                }
                if serverOffset > uploadedBytes {
                    consecutiveMismatchCount = 0
                    failedAtMinChunk = false
                    didHalveOnCurrentOffset = false
                }
                uploadedBytes = serverOffset
                progress.report(uploadedBytes)

            case .inProgress(let retryAfter):
                guard consumeFailureBudget() else { throw BackupLinkError.uploadInterrupted }
                consecutiveInProgressCount += 1
                guard consecutiveInProgressCount <= 5 else {
                    throw BackupLinkError.uploadInterrupted
                }
                guard try await uploadRetrySleep(
                    retryAfterSeconds: retryAfter,
                    attempt: consecutiveInProgressCount,
                    deadline: deadline
                ) else {
                    throw BackupLinkError.uploadInterrupted
                }
                let bp = try await queryUploadBreakpointWithRetry(
                    uploadURL: uploadURL,
                    expectedSize: fileSize,
                    deadline: deadline,
                    failureCount: &failureCount
                )
                switch bp {
                case .ok(let serverOffset, let exp):
                    // P1-1: Reject regression or out-of-bounds.
                    guard serverOffset >= uploadedBytes, serverOffset <= fileSize else {
                        throw BackupLinkError.uploadInterrupted
                    }
                    deadline = min(deadline, exp)
                    if serverOffset > uploadedBytes {
                        consecutiveInProgressCount = 0
                        failedAtMinChunk = false
                        didHalveOnCurrentOffset = false
                    }
                    uploadedBytes = serverOffset
                    progress.report(uploadedBytes)
                case .definitiveReject, .transient:
                    throw BackupLinkError.uploadInterrupted
                case .redirectRejected:
                    throw BackupLinkError.serviceUnavailable(category: "redirect_rejected")
                }

            case .conflict, .definitiveReject:
                throw BackupLinkError.uploadInterrupted

            case .redirectRejected:
                throw BackupLinkError.serviceUnavailable(category: "redirect_rejected")

            case .transient(let retryAfter):
                guard consumeFailureBudget() else { throw BackupLinkError.uploadInterrupted }
                if let retryAfter, retryAfter > 0 {
                    guard try await uploadRetrySleep(retryAfterSeconds: retryAfter, deadline: deadline) else {
                        throw BackupLinkError.uploadInterrupted
                    }
                }
                let bp = try await queryUploadBreakpointWithRetry(
                    uploadURL: uploadURL,
                    expectedSize: fileSize,
                    deadline: deadline,
                    failureCount: &failureCount
                )
                switch bp {
                case .ok(let serverOffset, let exp):
                    // P1-1: Reject regression or out-of-bounds.
                    guard serverOffset >= uploadedBytes, serverOffset <= fileSize else {
                        throw BackupLinkError.uploadInterrupted
                    }
                    deadline = min(deadline, exp)
                    if serverOffset > uploadedBytes {
                        // Server already persisted bytes before the timeout/524; resume forward without halving.
                        uploadedBytes = serverOffset
                        progress.report(uploadedBytes)
                        failedAtMinChunk = false
                        didHalveOnCurrentOffset = false
                        continue
                    }
                    if chunkLen <= Self.minUploadChunkSize {
                        if didHalveOnCurrentOffset || failedAtMinChunk {
                            throw BackupLinkError.uploadInterrupted
                        }
                        failedAtMinChunk = true
                    } else {
                        currentChunkSize = max(Self.minUploadChunkSize, chunkLen / 2)
                        didHalveOnCurrentOffset = true
                    }
                    progress.report(uploadedBytes)

                case .definitiveReject, .transient:
                    throw BackupLinkError.uploadInterrupted
                case .redirectRejected:
                    throw BackupLinkError.serviceUnavailable(category: "redirect_rejected")
                }
            }
        }

        // P1-2: Recompute full-file SHA-256 on the open fd with cancellation checks before calling /complete.
        try Task.checkCancellation()
        guard currentNow < deadline else { throw BackupLinkError.uploadInterrupted }
        let shaChunkHook: (@Sendable () -> Void)? = {
            #if DEBUG
            return onBeforePreCompleteSHA256ChunkForTesting
            #else
            return nil
            #endif
        }()
        let finalSHA = try Self.sha256Hex(fd: fd, expectedSize: fileSize, onChunk: shaChunkHook)
        guard finalSHA == sha256 else {
            throw BackupLinkError.uploadInterrupted
        }

        progress.report(fileSize)
    }

    private func sendPutChunk(
        data: Data,
        start: UInt64,
        end: UInt64,
        totalSize: UInt64,
        to uploadURL: URL,
        headers: [String: String]?,
        onChunkSent: @escaping @Sendable (UInt64) -> Void
    ) async throws -> PutChunkOutcome {
        try Task.checkCancellation()
        var req = makeRequest(url: uploadURL, method: "PUT")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        if let headers {
            for (k, v) in headers {
                let lower = k.lowercased()
                if lower == "content-length" || lower == "content-range" { continue }
                req.setValue(v, forHTTPHeaderField: k)
            }
        }
        req.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
        req.setValue("bytes \(start)-\(end)/\(totalSize)", forHTTPHeaderField: "Content-Range")

        let box = UploadTaskBox()
        let result: Result<(Data, HTTPURLResponse), Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let task = session.uploadTask(with: req, from: data) { [weak self] body, response, error in
                    if let id = box.taskID { self?.delegate.unregister(taskID: id) }
                    if let error {
                        cont.resume(returning: .failure(error))
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        cont.resume(returning: .failure(URLError(.badServerResponse)))
                        return
                    }
                    cont.resume(returning: .success((body ?? Data(), http)))
                }
                box.set(task)
                delegate.registerUploadProgress(taskID: task.taskIdentifier) { sent, _ in
                    onChunkSent(sent)
                }
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }

        let respData: Data
        let http: HTTPURLResponse
        switch result {
        case .failure(let error):
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            return .transient(retryAfterSeconds: nil)
        case .success(let pair):
            (respData, http) = pair
        }
        let status = http.statusCode
        if (300...399).contains(status) {
            return .redirectRejected
        }
        if status == 204 {
            return .advanced(end + 1)
        }
        if status == 200 {
            guard let ok = try? Self.makeDecoder().decode(ChunkUploadOKResponse.self, from: respData),
                  ok.uploadedBytes == end + 1,
                  ok.uploadedBytes <= totalSize else {
                return .definitiveReject
            }
            return .advanced(ok.uploadedBytes)
        }
        let env = try? Self.makeDecoder().decode(WireErrorEnvelope.self, from: respData)
        let retryAfter = Self.parseRetryAfter(http: http, envelope: env)
        if status == 409 {
            switch env?.error.code {
            case "upload_offset_mismatch":
                if let serverOffset = env?.error.uploadedBytes ?? env?.uploadedBytes, serverOffset <= totalSize {
                    return .offsetMismatch(serverOffset)
                }
                return .definitiveReject
            case "upload_in_progress":
                return .inProgress(retryAfterSeconds: retryAfter)
            case "upload_conflict":
                return .conflict
            default:
                return .definitiveReject
            }
        }
        if status == 403 || status == 410 {
            return .definitiveReject
        }
        if status == 429 || (500...599).contains(status) {
            return .transient(retryAfterSeconds: retryAfter)
        }
        return .definitiveReject
    }

    private func queryUploadBreakpointWithRetry(
        uploadURL: URL,
        expectedSize: UInt64,
        deadline: Date,
        failureCount: inout Int
    ) async throws -> BreakpointQueryOutcome {
        for attempt in 1...3 {
            try Task.checkCancellation()
            guard currentNow < deadline, failureCount < Self.maxUploadFailureBudget else {
                return .transient
            }
            let outcome = try await queryUploadBreakpointOnce(uploadURL: uploadURL, expectedSize: expectedSize)
            switch outcome {
            case .ok, .definitiveReject, .redirectRejected:
                return outcome
            case .transient:
                failureCount += 1
                if attempt < 3 && failureCount < Self.maxUploadFailureBudget {
                    guard try await uploadRetrySleep(attempt: attempt, deadline: deadline) else {
                        return .transient
                    }
                }
            }
        }
        return .transient
    }

    private func queryUploadBreakpointOnce(
        uploadURL: URL,
        expectedSize: UInt64
    ) async throws -> BreakpointQueryOutcome {
        let req = makeRequest(url: uploadURL, method: "GET")
        let box = DataTaskBox()
        let result: Result<(Data, HTTPURLResponse), Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                let dataTask = session.dataTask(with: req) { [weak self] data, response, error in
                    if let id = box.taskID { self?.delegate.unregister(taskID: id) }
                    if let error {
                        cont.resume(returning: .failure(error))
                        return
                    }
                    guard let http = response as? HTTPURLResponse else {
                        cont.resume(returning: .failure(URLError(.badServerResponse)))
                        return
                    }
                    cont.resume(returning: .success((data ?? Data(), http)))
                }
                box.set(dataTask)
                dataTask.resume()
            }
        } onCancel: {
            box.cancel()
        }

        switch result {
        case .failure(let err):
            if Task.isCancelled || (err as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            return .transient
        case .success(let (data, http)):
            let status = http.statusCode
            if (300...399).contains(status) { return .redirectRejected }
            if status == 403 || status == 410 { return .definitiveReject }
            if status == 429 || (500...599).contains(status) { return .transient }
            guard status == 200,
                  let bp = try? Self.makeDecoder().decode(UploadBreakpointResponse.self, from: data),
                  bp.size == expectedSize,
                  bp.uploadedBytes <= expectedSize else {
                return .definitiveReject
            }
            return .ok(uploadedBytes: bp.uploadedBytes, expiresAt: bp.uploadExpiresAt)
        }
    }

    private func readExactRange(fd: Int32, offset: UInt64, length: Int) throws -> Data {
        var buf = [UInt8](repeating: 0, count: length)
        var total = 0
        while total < length {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.pread(fd, raw.baseAddress!.advanced(by: total), length - total, off_t(offset) + off_t(total))
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw BackupLinkError.uploadInterrupted }
            total += n
        }
        return Data(buf)
    }

    private static func sha256Hex(
        fd: Int32,
        expectedSize: UInt64,
        onChunk: (@Sendable () -> Void)? = nil
    ) throws -> String {
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              UInt64(max(st.st_size, 0)) == expectedSize else {
            throw BackupLinkError.uploadInterrupted
        }
        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: 65_536)
        var offset: UInt64 = 0
        var nextCheckAt: UInt64 = 0
        while offset < expectedSize {
            if offset >= nextCheckAt {
                onChunk?()
                try Task.checkCancellation()
                nextCheckAt = offset + 1_048_576
            }
            let want = Int(min(UInt64(buf.count), expectedSize - offset))
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.pread(fd, raw.baseAddress!, want, off_t(offset))
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw BackupLinkError.uploadInterrupted }
            buf.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
            }
            offset += UInt64(n)
        }
        try Task.checkCancellation()
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func parseRetryAfter(http: HTTPURLResponse, envelope: WireErrorEnvelope?) -> Int? {
        if let s = envelope?.error.retryAfterSeconds, s > 0 { return s }
        if let raw = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
           let secs = Int(raw), secs > 0 {
            return secs
        }
        return nil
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
            return .activationUnconfirmed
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
        if Task.isCancelled || error is CancellationError { return CancellationError() }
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
            case .completeUpload: return BackupLinkError.activationUnconfirmed
            case .revoke: return BackupLinkError.revokeFailed(category: cat)
            default: return BackupLinkError.serviceUnavailable(category: cat)
            }
        }
        switch context {
        case .completeUpload: return BackupLinkError.activationUnconfirmed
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
