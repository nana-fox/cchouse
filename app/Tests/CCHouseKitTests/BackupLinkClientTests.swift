import CCHCore
import CryptoKit
import Darwin
import Foundation
import Network
import XCTest
@testable import CCHouseKit

// MARK: - Local 127.0.0.1 HTTP Stub Server (implements full backup-link contract)

final class LocalBackupLinkServer: @unchecked Sendable {
    struct LinkRecord {
        let linkID: String
        let revokeToken: String
        let expectedSize: UInt64
        let expectedSHA256: String
        var payload: Data?
        var status: Status = .uploading
        var expiresAt: Date
        var activeClaimID: String?
        var activeDownloadToken: String?
        var sessionIdleTimeoutSeconds: Int = 1800
        var sessionHardExpiresAt: Date?
        var sentFinalByte: Bool = false
        var completedDownload: Bool = false
        var etag: String { "\"\(expectedSHA256)\"" }

        enum Status: String {
            case uploading, active, used, revoked, expired
        }
    }

    struct ObservedRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let bodyLength: Int
    }

    private let lock = NSLock()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "cch.test.backup-link-server")
    private(set) var port: UInt16 = 0

    // Server state
    var maxSizeBytes: UInt64 = 512 * 1024 * 1024
    var links: [String: LinkRecord] = [:]
    var observedRequests: [ObservedRequest] = []
    var totalPayloadBytesSent: Int = 0
    var payloadRequestCount: Int = 0
    var claimRequestCount: Int = 0

    // Fault injection knobs
    var redirectNextPath: String?
    var extraUploadHeader: (String, String)?
    var forceWeakETag = false
    var dropPayloadAfterBytes: Int?
    var corruptDownloadedPayload = false
    var forceWrongRangeStart = false
    var forceStatusOnComplete: Int?
    var dropResponseOnFirstComplete = false
    private var droppedFirstComplete = false
    var forceStatusOnRevoke: Int?

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    func start() throws {
        let params = NWParameters.tcp
        let l = try NWListener(using: params, on: .any)
        let ready = DispatchSemaphore(value: 0)
        var startError: Error?
        l.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = l.port?.rawValue ?? 0
                ready.signal()
            case .failed(let err):
                startError = err
                ready.signal()
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener = l
        l.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        if let startError { throw startError }
        guard port > 0 else { throw NSError(domain: "LocalBackupLinkServer", code: 1) }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    func seedActiveLink(
        linkID: String = "AbCdEfGhIjKlMnOpQrStUv",
        revokeToken: String = "revtok_seed_1234567890",
        payload: Data,
        expiresAt: Date = Date().addingTimeInterval(7 * 86400),
        status: LinkRecord.Status = .active
    ) {
        let sha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        lock.withLock {
            links[linkID] = LinkRecord(
                linkID: linkID,
                revokeToken: revokeToken,
                expectedSize: UInt64(payload.count),
                expectedSHA256: sha,
                payload: payload,
                status: status,
                expiresAt: expiresAt
            )
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTP(on: conn, buffer: Data())
    }

    private func receiveHTTP(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }

            let sep = Data("\r\n\r\n".utf8)
            if let headerRange = buf.range(of: sep) {
                let headerData = buf[..<headerRange.lowerBound]
                let bodyStart = headerRange.upperBound
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    conn.cancel()
                    return
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else { conn.cancel(); return }
                let parts = requestLine.split(separator: " ", maxSplits: 2)
                guard parts.count >= 2 else { conn.cancel(); return }
                let method = String(parts[0])
                let path = String(parts[1])
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let idx = line.firstIndex(of: ":") {
                        let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let availableBody = buf.count - bodyStart
                if availableBody < contentLength && !isComplete {
                    self.receiveHTTP(on: conn, buffer: buf)
                    return
                }
                let body = Data(buf[bodyStart..<min(buf.count, bodyStart + contentLength)])
                self.dispatch(conn: conn, method: method, path: path, headers: headers, body: body)
                return
            }
            if isComplete { conn.cancel(); return }
            self.receiveHTTP(on: conn, buffer: buf)
        }
    }

    private func dispatch(conn: NWConnection, method: String, path: String, headers: [String: String], body: Data) {
        lock.withLock {
            observedRequests.append(ObservedRequest(method: method, path: path, headers: headers, bodyLength: body.count))
        }

        if let redirectTarget = lock.withLock({ redirectNextPath }) {
            let resp = "HTTP/1.1 302 Found\r\nLocation: \(redirectTarget)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAndClose(conn, Data(resp.utf8))
            return
        }

        // POST /api/v1/backup-links
        if method == "POST", path == "/api/v1/backup-links" {
            handleCreateUpload(conn: conn, body: body)
            return
        }

        // PUT /upload/<id>
        if method == "PUT", path.hasPrefix("/upload/") {
            let id = String(path.dropFirst("/upload/".count))
            handlePutUpload(conn: conn, linkID: id, body: body)
            return
        }

        // POST /api/v1/backup-links/<id>/complete
        if method == "POST", path.hasPrefix("/api/v1/backup-links/"), path.hasSuffix("/complete") {
            let id = String(path.dropFirst("/api/v1/backup-links/".count).dropLast("/complete".count))
            handleCompleteUpload(conn: conn, linkID: id, headers: headers, body: body)
            return
        }

        // POST /api/v1/backup-links/<id>/download-session
        if method == "POST", path.hasPrefix("/api/v1/backup-links/"), path.hasSuffix("/download-session") {
            let id = String(path.dropFirst("/api/v1/backup-links/".count).dropLast("/download-session".count))
            handleClaimDownload(conn: conn, linkID: id, body: body)
            return
        }

        // GET /api/v1/backup-links/<id>/payload
        if method == "GET", path.hasPrefix("/api/v1/backup-links/"), path.hasSuffix("/payload") {
            let id = String(path.dropFirst("/api/v1/backup-links/".count).dropLast("/payload".count))
            handleGetPayload(conn: conn, linkID: id, headers: headers)
            return
        }

        // POST /api/v1/backup-links/<id>/complete-download
        if method == "POST", path.hasPrefix("/api/v1/backup-links/"), path.hasSuffix("/complete-download") {
            let id = String(path.dropFirst("/api/v1/backup-links/".count).dropLast("/complete-download".count))
            handleCompleteDownload(conn: conn, linkID: id, headers: headers)
            return
        }

        // DELETE /api/v1/backup-links/<id>
        if method == "DELETE", path.hasPrefix("/api/v1/backup-links/") {
            let id = String(path.dropFirst("/api/v1/backup-links/".count))
            handleRevoke(conn: conn, linkID: id, headers: headers)
            return
        }

        sendJSON(conn, status: 404, object: ["error": ["code": "link_not_found", "message": "not found"]])
    }

    private func handleCreateUpload(conn: NWConnection, body: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let sizeNum = obj["size"] as? NSNumber,
              let sha = obj["sha256"] as? String else {
            sendJSON(conn, status: 400, object: ["error": ["code": "invalid_request", "message": "bad json"]])
            return
        }
        let size = sizeNum.uint64Value
        let maxBytes = lock.withLock { maxSizeBytes }
        if size > maxBytes {
            sendJSON(conn, status: 413, object: [
                "error": [
                    "code": "payload_too_large",
                    "message": "too large",
                    "max_size_bytes": maxBytes
                ]
            ])
            return
        }
        let id = "Link" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(18)
        let revokeToken = "rev_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let expires = Date().addingTimeInterval(7 * 86400)
        lock.withLock {
            links[id] = LinkRecord(
                linkID: id,
                revokeToken: revokeToken,
                expectedSize: size,
                expectedSHA256: sha,
                payload: nil,
                status: .uploading,
                expiresAt: expires
            )
        }
        var uploadHeaders: [String: String] = ["Content-Type": "application/octet-stream"]
        if let extra = lock.withLock({ extraUploadHeader }) {
            uploadHeaders[extra.0] = extra.1
        }
        let iso = ISO8601DateFormatter()
        sendJSON(conn, status: 201, object: [
            "link_id": id,
            "upload_url": "http://127.0.0.1:\(port)/upload/\(id)",
            "upload_method": "PUT",
            "upload_headers": uploadHeaders,
            "upload_expires_at": iso.string(from: Date().addingTimeInterval(3600)),
            "revoke_token": revokeToken,
            "max_size_bytes": maxBytes
        ])
    }

    private func handlePutUpload(conn: NWConnection, linkID: String, body: Data) {
        let ok: Bool = lock.withLock {
            guard var rec = links[linkID], rec.status == .uploading else { return false }
            rec.payload = body
            links[linkID] = rec
            return true
        }
        if !ok {
            sendJSON(conn, status: 404, object: ["error": ["code": "link_not_found", "message": "missing"]])
            return
        }
        let resp = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        sendAndClose(conn, Data(resp.utf8))
    }

    private func handleCompleteUpload(conn: NWConnection, linkID: String, headers: [String: String], body: Data) {
        if let forced = lock.withLock({ forceStatusOnComplete }) {
            sendJSON(conn, status: forced, object: ["error": ["code": "service_unavailable", "message": "forced"]])
            return
        }
        let bearer = extractBearer(headers)
        let replaces = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["replaces_revoke_token"] as? String

        let shouldDrop: Bool = lock.withLock {
            if dropResponseOnFirstComplete && !droppedFirstComplete {
                droppedFirstComplete = true
                return true
            }
            return false
        }

        let result: (Int, [String: Any]) = lock.withLock {
            guard var rec = links[linkID] else {
                return (404, ["error": ["code": "link_not_found", "message": "not found"]])
            }
            guard bearer == rec.revokeToken else {
                return (403, ["error": ["code": "invalid_revoke_token", "message": "bad token"]])
            }
            if rec.status == .uploading {
                guard let payload = rec.payload, UInt64(payload.count) == rec.expectedSize else {
                    return (400, ["error": ["code": "upload_incomplete", "message": "incomplete"]])
                }
                let actualSHA = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
                guard actualSHA == rec.expectedSHA256 else {
                    return (400, ["error": ["code": "checksum_mismatch", "message": "bad sha"]])
                }
                rec.status = .active
                links[linkID] = rec
                if let replaces {
                    for (k, var old) in links where k != linkID && old.revokeToken == replaces && old.status == .active {
                        old.status = .revoked
                        links[k] = old
                    }
                }
            }
            let iso = ISO8601DateFormatter()
            return (200, [
                "link_id": rec.linkID,
                "url": "http://127.0.0.1:\(port)/b/\(rec.linkID)",
                "size": rec.expectedSize,
                "expires_at": iso.string(from: rec.expiresAt),
                "max_downloads": 1
            ])
        }

        if shouldDrop {
            // Simulate lost response after server already activated!
            conn.cancel()
            return
        }
        sendJSON(conn, status: result.0, object: result.1)
    }

    private func handleClaimDownload(conn: NWConnection, linkID: String, body: Data) {
        lock.withLock { claimRequestCount += 1 }
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let claimID = obj["claim_id"] as? String, !claimID.isEmpty else {
            sendJSON(conn, status: 400, object: ["error": ["code": "invalid_request", "message": "missing claim_id"]])
            return
        }
        let iso = ISO8601DateFormatter()
        let result: (Int, [String: Any]) = lock.withLock {
            guard var rec = links[linkID] else {
                return (404, ["error": ["code": "link_not_found", "message": "not found"]])
            }
            if rec.status == .revoked {
                return (410, ["error": ["code": "link_revoked", "message": "revoked"]])
            }
            if rec.status == .expired || Date() >= rec.expiresAt {
                return (410, ["error": ["code": "link_expired", "message": "expired"]])
            }
            // Same claim_id within valid active/grace session is idempotent.
            if let existingClaim = rec.activeClaimID,
               existingClaim == claimID,
               let tok = rec.activeDownloadToken,
               !rec.completedDownload,
               rec.status != .revoked {
                let etag = forceWeakETag ? "W/\(rec.etag)" : rec.etag
                return (200, [
                    "download_token": tok,
                    "size": rec.expectedSize,
                    "etag": etag,
                    "sha256": rec.expectedSHA256,
                    "expires_at": iso.string(from: rec.expiresAt),
                    "session_idle_timeout_seconds": rec.sessionIdleTimeoutSeconds,
                    "session_hard_expires_at": iso.string(from: rec.sessionHardExpiresAt ?? rec.expiresAt)
                ])
            }
            // P2: used takes priority over 409 for any new claim_id.
            if rec.status == .used || rec.sentFinalByte || rec.completedDownload {
                return (410, ["error": ["code": "link_used", "message": "used"]])
            }
            if rec.activeClaimID != nil {
                return (409, ["error": ["code": "link_in_use", "message": "in use"]])
            }
            let tok = "dltok_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            rec.activeClaimID = claimID
            rec.activeDownloadToken = tok
            rec.sessionHardExpiresAt = min(rec.expiresAt, Date().addingTimeInterval(3600))
            links[linkID] = rec
            let etag = forceWeakETag ? "W/\(rec.etag)" : rec.etag
            return (200, [
                "download_token": tok,
                "size": rec.expectedSize,
                "etag": etag,
                "sha256": rec.expectedSHA256,
                "expires_at": iso.string(from: rec.expiresAt),
                "session_idle_timeout_seconds": rec.sessionIdleTimeoutSeconds,
                "session_hard_expires_at": iso.string(from: rec.sessionHardExpiresAt!)
            ])
        }
        sendJSON(conn, status: result.0, object: result.1)
    }

    private func handleGetPayload(conn: NWConnection, linkID: String, headers: [String: String]) {
        lock.withLock { payloadRequestCount += 1 }
        let bearer = extractBearer(headers)
        let rangeHeader = headers["range"] ?? ""

        enum Action {
            case jsonError(Int, String)
            case sendSlice(start: Int, end: Int, total: Int, etag: String, data: Data, dropAfter: Int?)
        }

        let action: Action = lock.withLock {
            guard var rec = links[linkID], let rawPayload = rec.payload else {
                return .jsonError(404, "link_not_found")
            }
            if rec.status == .revoked { return .jsonError(410, "link_revoked") }
            if rec.status == .expired || Date() >= rec.expiresAt { return .jsonError(410, "link_expired") }
            if rec.completedDownload { return .jsonError(410, "link_used") }
            guard let tok = rec.activeDownloadToken, bearer == tok else {
                return .jsonError(403, "invalid_download_token")
            }
            let payload = corruptDownloadedPayload ? {
                var copy = rawPayload
                if !copy.isEmpty { copy[copy.count - 1] ^= 0xFF }
                return copy
            }() : rawPayload

            let total = payload.count
            guard rangeHeader.hasPrefix("bytes=") else {
                return .jsonError(416, "range_not_satisfiable")
            }
            let spec = String(rangeHeader.dropFirst("bytes=".count))
            let comps = spec.split(separator: "-", omittingEmptySubsequences: false)
            guard comps.count == 2, let start = Int(comps[0]), start >= 0, start < total else {
                return .jsonError(416, "range_not_satisfiable")
            }
            let requestedEnd = comps[1].isEmpty ? (total - 1) : (Int(comps[1]) ?? (total - 1))
            let end = min(total - 1, requestedEnd)
            guard start <= end else { return .jsonError(416, "range_not_satisfiable") }

            let slice = Data(payload[start...end])
            let dropAfter = dropPayloadAfterBytes
            if dropAfter == nil && end == total - 1 {
                rec.sentFinalByte = true
                rec.status = .used
                links[linkID] = rec
            }
            let actualSent = dropAfter.map { min($0, slice.count) } ?? slice.count
            totalPayloadBytesSent += actualSent
            let reportedStart = forceWrongRangeStart ? max(0, start + 1) : start
            let etag = forceWeakETag ? "W/\(rec.etag)" : rec.etag
            return .sendSlice(start: reportedStart, end: end, total: total, etag: etag, data: slice, dropAfter: dropAfter)
        }

        switch action {
        case .jsonError(let status, let code):
            sendJSON(conn, status: status, object: ["error": ["code": code, "message": code]])
        case .sendSlice(let start, let end, let total, let etag, let data, let dropAfter):
            let header = """
            HTTP/1.1 206 Partial Content\r
            Content-Type: application/octet-stream\r
            Accept-Ranges: bytes\r
            ETag: \(etag)\r
            Content-Range: bytes \(start)-\(end)/\(total)\r
            Content-Length: \(data.count)\r
            Connection: close\r
            \r\n
            """
            var out = Data(header.utf8)
            if let dropAfter {
                out.append(data.prefix(dropAfter))
                // Reset one-shot drop so resume succeeds.
                lock.withLock { dropPayloadAfterBytes = nil }
                conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
            } else {
                out.append(data)
                sendAndClose(conn, out)
            }
        }
    }

    private func handleCompleteDownload(conn: NWConnection, linkID: String, headers: [String: String]) {
        let bearer = extractBearer(headers)
        let status: (Int, String?) = lock.withLock {
            guard var rec = links[linkID] else { return (404, "link_not_found") }
            if rec.status == .revoked { return (410, "link_revoked") }
            if rec.completedDownload { return (204, nil) }
            guard let tok = rec.activeDownloadToken, bearer == tok else {
                return (403, "invalid_download_token")
            }
            rec.status = .used
            rec.completedDownload = true
            links[linkID] = rec
            return (204, nil)
        }
        if status.0 == 204 {
            let resp = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAndClose(conn, Data(resp.utf8))
        } else {
            sendJSON(conn, status: status.0, object: ["error": ["code": status.1 ?? "error", "message": "err"]])
        }
    }

    private func handleRevoke(conn: NWConnection, linkID: String, headers: [String: String]) {
        if let forced = lock.withLock({ forceStatusOnRevoke }) {
            sendJSON(conn, status: forced, object: ["error": ["code": "service_unavailable", "message": "forced"]])
            return
        }
        let bearer = extractBearer(headers)
        let result: (Int, String?) = lock.withLock {
            guard var rec = links[linkID] else { return (404, "link_not_found") }
            guard bearer == rec.revokeToken else { return (403, "invalid_revoke_token") }
            if rec.status == .used || rec.sentFinalByte || rec.completedDownload {
                return (410, "link_used")
            }
            if rec.status == .revoked { return (410, "link_revoked") }
            if rec.status == .expired || Date() >= rec.expiresAt { return (410, "link_expired") }
            rec.status = .revoked
            rec.activeDownloadToken = nil
            links[linkID] = rec
            return (204, nil)
        }
        if result.0 == 204 {
            let resp = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAndClose(conn, Data(resp.utf8))
        } else {
            sendJSON(conn, status: result.0, object: ["error": ["code": result.1 ?? "error", "message": "err"]])
        }
    }

    private func extractBearer(_ headers: [String: String]) -> String? {
        guard let auth = headers["authorization"], auth.hasPrefix("Bearer ") else { return nil }
        return String(auth.dropFirst("Bearer ".count))
    }

    private func sendJSON(_ conn: NWConnection, status: Int, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status) Status\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(data)
        sendAndClose(conn, out)
    }

    private func sendAndClose(_ conn: NWConnection, _ data: Data) {
        conn.send(content: data, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

// MARK: - Tests

final class BackupLinkClientTests: XCTestCase {
    private var tmpRoot: URL!
    private var server: LocalBackupLinkServer!
    private var paths: CCHPaths!
    private var store: AccountStore!

    override func setUpWithError() throws {
        tmpRoot = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("cch-blink-\(UUID().uuidString.prefix(8))", isDirectory: true)
        paths = CCHPaths(root: tmpRoot)
        store = AccountStore(paths: paths)
        try store.prepareDirectories()
        server = LocalBackupLinkServer()
        try server.start()
    }

    override func tearDownWithError() throws {
        server?.stop()
        if let tmpRoot { try? FileManager.default.removeItem(at: tmpRoot) }
    }

    private func makeClient() -> BackupLinkClient {
        let client = BackupLinkClient()
        client.baseURLForTesting = server.baseURL
        client.allowsLoopbackHTTPForTesting = true
        return client
    }

    private func makeBackupData(payloadSize: Int, passphrase: String = "correct-horse-1", chunkSize: Int = BackupContainer.defaultChunkSize) throws -> Data {
        let manifest = BackupManifest(
            source: .init(appVersion: "0.1.27"),
            account: .init(
                suggestedID: AccountID("work")!,
                displayName: "Work",
                cpus: 2,
                memoryMiB: 2048,
                network: .offline,
                fixedNodeLocked: false,
                clipboardSync: true
            ),
            contents: .init(hasProxySecret: false, hasClaudeState: payloadSize > 0, hasBrowserState: false)
        )
        var claudeURL: URL?
        if payloadSize > 0 {
            let url = tmpRoot.appendingPathComponent("claude-\(UUID().uuidString).tgz")
            try Data((0..<payloadSize).map { UInt8(($0 * 31) & 0xFF) }).write(to: url)
            claudeURL = url
        }
        let outURL = tmpRoot.appendingPathComponent("out-\(UUID().uuidString).cchbackup")
        try BackupContainer.seal(
            manifest: manifest,
            secret: nil,
            claudeArchiveURL: claudeURL,
            browserArchiveURL: nil,
            passphrase: passphrase,
            to: outURL,
            chunkSize: chunkSize
        )
        return try Data(contentsOf: outURL)
    }

    func testLinkURLValidationStrictness() {
        XCTAssertTrue(BackupLinkURL.isLinkCandidate("https://cchouse.app/b/AbCdEfGhIjKlMnOp"))
        XCTAssertTrue(BackupLinkURL.isLinkCandidate("  HTTP://cchouse.app/b/AbCdEfGhIjKlMnOp  "))
        XCTAssertFalse(BackupLinkURL.isLinkCandidate("/tmp/work.cchbackup"))

        let ok = BackupLinkURL.parse("  https://cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv \n")
        XCTAssertEqual(ok?.linkID, "AbCdEfGhIjKlMnOpQrStUv")

        // Reject http, /m/, wrong host, query, fragment, userinfo, port, short ID, traversal.
        for bad in [
            "http://cchouse.app/b/AbCdEfGhIjKlMnOp",
            "https://cchouse.app/m/AbCdEfGhIjKlMnOp",
            "https://evil.example/b/AbCdEfGhIjKlMnOp",
            "https://cchouse.app/b/AbCdEfGhIjKlMnOp?x=1",
            "https://cchouse.app/b/AbCdEfGhIjKlMnOp#frag",
            "https://u" + "@cchouse.app/b/AbCdEfGhIjKlMnOp",
            "https://cchouse.app:443/b/AbCdEfGhIjKlMnOp",
            "https://cchouse.app/b/short",
            "https://cchouse.app/b/../AbCdEfGhIjKlMnOp",
            "https://cchouse.app/b/AbCdEfGhIjKlMnOp/",
        ] {
            XCTAssertNil(BackupLinkURL.parse(bad), "should reject: \(bad)")
        }
    }

    func testUploadActivateAtomicReplaceAndIdempotentRetry() async throws {
        let client = makeClient()
        let accountID = AccountID("work")!
        let backup1 = try makeBackupData(payloadSize: 4096, passphrase: "pass-one-1234")
        let file1 = tmpRoot.appendingPathComponent("b1.cchbackup")
        try backup1.write(to: file1)

        let receipt1 = try await client.uploadAndActivate(
            fileURL: file1,
            accountID: accountID,
            accountGeneration: 1,
            accountMachineIDB64: "MACH1",
            store: store,
            onProgress: { _, _ in }
        )
        XCTAssertTrue(receipt1.url.contains("/b/\(receipt1.linkID)"))

        // Verify stored secret file mode 0600 and no passphrase leaked.
        let secretURL = paths.backupLinkSecret(accountID)
        var st = stat()
        XCTAssertEqual(lstat(secretURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o600)
        let secretText = try String(contentsOf: secretURL, encoding: .utf8)
        XCTAssertFalse(secretText.contains("pass-one-1234"))

        // Second upload with lost first complete response -> idempotent replay succeeds & atomically revokes old link.
        let backup2 = try makeBackupData(payloadSize: 4096, passphrase: "pass-two-1234")
        let file2 = tmpRoot.appendingPathComponent("b2.cchbackup")
        try backup2.write(to: file2)
        server.dropResponseOnFirstComplete = true

        let receipt2 = try await client.uploadAndActivate(
            fileURL: file2,
            accountID: accountID,
            accountGeneration: 1,
            accountMachineIDB64: "MACH1",
            store: store,
            onProgress: { _, _ in }
        )
        XCTAssertNotEqual(receipt1.linkID, receipt2.linkID)
        XCTAssertEqual(server.links[receipt1.linkID]?.status, .revoked)
        XCTAssertEqual(server.links[receipt2.linkID]?.status, .active)

        // Verify no Cookie header was sent on any request.
        for req in server.observedRequests {
            XCTAssertNil(req.headers["cookie"])
        }
    }

    func testUploadRejects413RedirectAndNonWhitelistHeader() async throws {
        let client = makeClient()
        let accountID = AccountID("work")!
        let backup = try makeBackupData(payloadSize: 2048)
        let file = tmpRoot.appendingPathComponent("over.cchbackup")
        try backup.write(to: file)

        // 413
        server.maxSizeBytes = 100
        do {
            _ = try await client.uploadAndActivate(
                fileURL: file,
                accountID: accountID,
                accountGeneration: 1,
                accountMachineIDB64: "M1",
                store: store,
                onProgress: { _, _ in }
            )
            XCTFail("expected 413")
        } catch let err as BackupLinkError {
            if case .payloadTooLarge(_, let max) = err {
                XCTAssertEqual(max, 100)
            } else {
                XCTFail("unexpected error: \(err)")
            }
        }
        server.maxSizeBytes = 512 * 1024 * 1024

        // Non-whitelist upload header
        server.extraUploadHeader = ("X-Custom-Track", "1")
        do {
            _ = try await client.uploadAndActivate(
                fileURL: file,
                accountID: accountID,
                accountGeneration: 1,
                accountMachineIDB64: "M1",
                store: store,
                onProgress: { _, _ in }
            )
            XCTFail("expected protocol violation")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err.categoryCode, "protocol_violation")
        }
        server.extraUploadHeader = nil

        // Redirect rejected
        server.redirectNextPath = "http://127.0.0.1:\(server.port)/other"
        do {
            _ = try await client.uploadAndActivate(
                fileURL: file,
                accountID: accountID,
                accountGeneration: 1,
                accountMachineIDB64: "M1",
                store: store,
                onProgress: { _, _ in }
            )
            XCTFail("expected redirect rejected")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err.categoryCode, "redirect_rejected")
            XCTAssertEqual(err.userMessage, "暂时连不上备份服务，请稍后再试。")
        }
    }

    func testEarlyPassphraseCheckUnder2MiBAndResumeAcrossRestart() async throws {
        let client = makeClient()
        let bigBackup = try makeBackupData(payloadSize: 2_600_000, passphrase: "real-password-99")
        XCTAssertGreaterThan(bigBackup.count, 2 * 1024 * 1024)
        let linkID = "BigLink1234567890abcd"
        server.seedActiveLink(linkID: linkID, payload: bigBackup)

        // 1. Wrong password -> fails under 2 MiB, keeps .part and download_token.
        do {
            _ = try await client.downloadAndVerify(
                linkID: linkID,
                passphrase: "wrong-password-00",
                paths: paths,
                onPhase: { _ in }
            )
            XCTFail("expected wrong password")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .wrongPassword)
            XCTAssertEqual(err.userMessage, "密码不正确")
        }
        XCTAssertLessThan(server.totalPayloadBytesSent, 2 * 1024 * 1024)
        let claimsAfterWrongPw = server.claimRequestCount
        let payloadReqsAfterWrongPw = server.payloadRequestCount

        // 2. Concurrent second client gets 409 while first session holds the link.
        let otherRoot = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-blink-other-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: otherRoot) }
        let otherPaths = CCHPaths(root: otherRoot)
        try AccountStore(paths: otherPaths).prepareDirectories()
        do {
            _ = try await client.downloadAndVerify(
                linkID: linkID,
                passphrase: "real-password-99",
                paths: otherPaths,
                onPhase: { _ in }
            )
            XCTFail("expected 409 link_in_use")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .linkInUse)
            XCTAssertEqual(err.userMessage, "这个链接正在其他设备上下载，请稍后再试。")
        }

        // 3. Correct password on first device -> reuses cached chunk 0 without re-claiming, then drops mid-download.
        server.dropPayloadAfterBytes = 300_000
        do {
            _ = try await client.downloadAndVerify(
                linkID: linkID,
                passphrase: "real-password-99",
                paths: paths,
                onPhase: { _ in }
            )
            XCTFail("expected downloadInterrupted")
        } catch let err as BackupLinkError {
            if case .downloadInterrupted(let received, let total) = err {
                XCTAssertGreaterThan(received, UInt64(BackupContainer.defaultProbeByteCount))
                XCTAssertEqual(total, UInt64(bigBackup.count))
            } else {
                XCTFail("unexpected error: \(err)")
            }
        }
        // Did not re-claim on retry.
        XCTAssertEqual(server.claimRequestCount, claimsAfterWrongPw + 1) // +1 was the other device
        XCTAssertEqual(server.payloadRequestCount, payloadReqsAfterWrongPw + 1)

        // 4. Simulate App restart (brand new client instance) -> resumes from .part fstat length without 409.
        let freshClient = makeClient()
        let completeURL = try await freshClient.downloadAndVerify(
            linkID: linkID,
            passphrase: "real-password-99",
            paths: paths,
            onPhase: { _ in }
        )
        XCTAssertEqual(try Data(contentsOf: completeURL), bigBackup)

        // Complete copy has download_token stripped from state.json.
        let dlStore = BackupLinkDownloadStore(paths: paths)
        let st = dlStore.loadState(linkID: linkID)
        XCTAssertNil(st?.downloadToken)

        // 5. P2: Once used, a new claim gets 410 (priority over 409).
        do {
            _ = try await freshClient.downloadAndVerify(
                linkID: linkID,
                passphrase: "real-password-99",
                paths: otherPaths,
                onPhase: { _ in }
            )
            XCTFail("expected 410 link_used")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .linkExpiredOrUsed)
        }

        // 6. P0-1: Re-pasting same link on first device uses local complete copy with ZERO network requests.
        let reqCountBefore = server.observedRequests.count
        let reusedURL = try await freshClient.downloadAndVerify(
            linkID: linkID,
            passphrase: "real-password-99",
            paths: paths,
            onPhase: { _ in }
        )
        XCTAssertEqual(reusedURL, completeURL)
        XCTAssertEqual(server.observedRequests.count, reqCountBefore)
    }

    func testRevoke204AndRevoke410LinkUsedSeparately() async throws {
        let client = makeClient()
        let small = try makeBackupData(payloadSize: 0, passphrase: "small-pass-1234")

        // Case A: DELETE returns 204
        let idA = "RevokeOk1234567890ab"
        server.seedActiveLink(linkID: idA, revokeToken: "tokA", payload: small, status: .active)
        let outcomeA = try await client.revokeLink(linkID: idA, revokeToken: "tokA")
        XCTAssertEqual(outcomeA, .revoked)

        // Case B: DELETE returns 410 link_used (after final byte sent)
        let idB = "RevokeUsed1234567890"
        server.seedActiveLink(linkID: idB, revokeToken: "tokB", payload: small, status: .active)
        _ = try await client.downloadAndVerify(linkID: idB, passphrase: "small-pass-1234", paths: paths, onPhase: { _ in })
        do {
            _ = try await client.revokeLink(linkID: idB, revokeToken: "tokB")
            XCTFail("expected revokeUsed")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .revokeUsed)
            XCTAssertEqual(err.userMessage, "这个链接已经被使用，无法撤销。")
        }
    }

    func testCorruptDownloadSetsCorruptFlagAndOverrides410() async throws {
        let client = makeClient()
        let small = try makeBackupData(payloadSize: 1024, passphrase: "corrupt-pass-123")
        let linkID = "CorruptLink1234567890"
        server.seedActiveLink(linkID: linkID, payload: small)
        server.corruptDownloadedPayload = true

        // First attempt: receives all bytes, SHA256 mismatch -> sets corrupt=true, truncates .part, reports corruptDownloadRetryable.
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "corrupt-pass-123", paths: paths, onPhase: { _ in })
            XCTFail("expected corruptDownloadRetryable")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .corruptDownloadRetryable)
            XCTAssertEqual(err.userMessage, "下载的备份已损坏，请重新下载。")
        }

        // Now revoke link so token/link becomes unreadable (410) -> corrupt: true takes priority over 410!
        server.links[linkID]?.status = .revoked
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "corrupt-pass-123", paths: paths, onPhase: { _ in })
            XCTFail("expected corruptDownloadUnrecoverable")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .corruptDownloadUnrecoverable)
            XCTAssertEqual(err.userMessage, "下载的备份已损坏，请在原设备上重新生成链接。")
        }
    }

    func testExactChunkMultipleEmptyFinalFrameArrivesInFirstProbeAndLocalCopySurvivesStartup() async throws {
        // Compute exact claude archive length so plaintext == minChunkSize (65536) + 20-byte empty final frame.
        let dummy = try makeBackupData(payloadSize: 16, passphrase: "exact-link-pass-1", chunkSize: BackupContainer.minChunkSize)
        let probeURL = tmpRoot.appendingPathComponent("probe-exact.cchbackup")
        try dummy.write(to: probeURL)
        let opened = try BackupContainer.open(
            at: probeURL,
            passphrase: "exact-link-pass-1",
            stagingDirectory: tmpRoot.appendingPathComponent("stage-exact", isDirectory: true)
        )
        let manifestBytes = try JSONEncoder().encode(opened.manifest).count
        let exactPayloadLen = BackupContainer.minChunkSize - (5 + manifestBytes + 5)
        let exactBackup = try makeBackupData(payloadSize: exactPayloadLen, passphrase: "exact-link-pass-1", chunkSize: BackupContainer.minChunkSize)
        XCTAssertLessThan(exactBackup.count, BackupContainer.defaultProbeByteCount)

        let linkID = "ExactFrame1234567890"
        server.seedActiveLink(linkID: linkID, payload: exactBackup)
        let client = makeClient()

        // Wrong password on first probe: file already arrived in full and promoted to complete copy ->
        // wrongPassword returned locally, no out-of-range follow-up requests!
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "wrong-exact-pass", paths: paths, onPhase: { _ in })
            XCTFail("expected wrongPassword")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .wrongPassword)
        }
        let reqsAfterFirstProbe = server.observedRequests.count

        // Startup cleanup must NOT delete the complete copy (P0-A).
        store.cleanBackupStaging()

        // Retry with right password uses local complete copy with ZERO network calls.
        let completeURL = try await client.downloadAndVerify(linkID: linkID, passphrase: "exact-link-pass-1", paths: paths, onPhase: { _ in })
        XCTAssertEqual(server.observedRequests.count, reqsAfterFirstProbe)
        XCTAssertEqual(try Data(contentsOf: completeURL), exactBackup)

        // Complete copy is deleted only after removeAllCompleteCopies (restore success).
        BackupLinkDownloadStore(paths: paths).removeAllCompleteCopies()
        XCTAssertFalse(FileManager.default.fileExists(atPath: completeURL.path))
    }

    func testDownloadStoreResolutionOrderAndErrorSplit() async throws {
        let dlStore = BackupLinkDownloadStore(paths: paths)
        let data = try makeBackupData(payloadSize: 1024, passphrase: "order-pass-1234")
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let linkID = "ResolveOrder12345678"

        // 1. State without .part -> rebuilds zero-byte .part (P0-B).
        let stateOnly = BackupLinkDownloadStore.DownloadState(
            linkID: linkID,
            claimID: "claim1",
            downloadToken: "tok1",
            size: UInt64(data.count),
            sha256: sha,
            etag: "\"\(sha)\"",
            expiresAt: Date().addingTimeInterval(3600)
        )
        try dlStore.saveState(stateOnly)
        if case .incomplete(_, let pURL, let bytes) = try dlStore.resolveLocalState(for: linkID) {
            XCTAssertEqual(bytes, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: pURL.path))
        } else {
            XCTFail("expected incomplete zero-byte part")
        }

        // 2. Full-length .part with expired session -> startup cleanOnStartup promotes to complete BEFORE checking expiry (P0-B).
        try data.write(to: dlStore.partURL(for: linkID))
        var expiredState = stateOnly
        expiredState.expiresAt = Date().addingTimeInterval(-3600)
        try dlStore.saveState(expiredState)
        dlStore.cleanOnStartup()
        if case .complete(let completeURL) = try dlStore.resolveLocalState(for: linkID) {
            XCTAssertEqual(try Data(contentsOf: completeURL), data)
            XCTAssertNil(dlStore.loadState(linkID: linkID)?.downloadToken)
        } else {
            XCTFail("expected complete promotion before expiry")
        }

        // 3. .part length > size -> marked corrupt and truncated to 0.
        let oversizeID = "OversizeLink12345678"
        var overState = stateOnly
        overState.linkID = oversizeID
        try dlStore.saveState(overState)
        var tooBig = data
        tooBig.append(0xFF)
        try tooBig.write(to: dlStore.partURL(for: oversizeID))
        if case .incomplete(let st, _, let bytes) = try dlStore.resolveLocalState(for: oversizeID) {
            XCTAssertTrue(st.corrupt)
            XCTAssertEqual(bytes, 0)
        } else {
            XCTFail("expected corrupt truncation")
        }

        // 4. Wrong 206 start offset resets .part to 0 (P1-C①).
        let badRangeID = "BadRangeLink12345678"
        server.seedActiveLink(linkID: badRangeID, payload: data)
        server.forceWrongRangeStart = true
        let client = makeClient()
        do {
            _ = try await client.downloadAndVerify(linkID: badRangeID, passphrase: "order-pass-1234", paths: paths, onPhase: { _ in })
            XCTFail("expected protocol violation")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err.categoryCode, "protocol_violation")
        }
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: badRangeID)), 0)
    }

    func testActivationPendingProtectedFromExpirySweepAndDeleteMatchesInstance() throws {
        let linkStore = BackupLinkStore(paths: paths)
        let id = AccountID("work")!
        let expiredPending = BackupLinkRecord(
            accountGeneration: 3,
            accountMachineIDB64: "MACH-3",
            active: .init(
                linkID: "ExpiredAct1234567890",
                url: "https://cchouse.app/b/ExpiredAct1234567890",
                revokeToken: "rev_old",
                createdAt: Date().addingTimeInterval(-10000),
                expiresAt: Date().addingTimeInterval(-10)
            ),
            activationPending: .init(
                linkID: "PendingAct1234567890",
                revokeToken: "rev_new",
                replacesRevokeToken: "rev_old",
                uploadExpiresAt: Date().addingTimeInterval(-10)
            )
        )
        try linkStore.save(expiredPending, for: id, store: store)

        // P1-D: sweepExpired clears expired active, MUST NOT clear activationPending.
        linkStore.sweepExpired()
        let afterSweep = try XCTUnwrap(linkStore.load(id))
        XCTAssertNil(afterSweep.active)
        XCTAssertEqual(afterSweep.activationPending?.linkID, "PendingAct1234567890")

        // P2: deleteIfMatches must NOT delete when generation or machineIdB64 differs.
        try linkStore.deleteIfMatches(id, generation: 2, machineIdB64: "MACH-3")
        XCTAssertNotNil(linkStore.load(id))
        try linkStore.deleteIfMatches(id, generation: 3, machineIdB64: "MACH-OTHER")
        XCTAssertNotNil(linkStore.load(id))
        try linkStore.deleteIfMatches(id, generation: 3, machineIdB64: "MACH-3")
        XCTAssertNil(linkStore.load(id))
    }
}
