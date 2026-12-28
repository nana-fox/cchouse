import CCHCore
import Combine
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
        var lastActivityAt: Date?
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
    var now: () -> Date = { Date() }
    var maxSizeBytes: UInt64 = 512 * 1024 * 1024
    var uploadChunkSize: UInt64? = 8 * 1024 * 1024
    var uploadReturn204OnEvenChunks = false
    var links: [String: LinkRecord] = [:]
    var observedRequests: [ObservedRequest] = []
    var totalPayloadBytesSent: Int = 0
    var payloadRequestCount: Int = 0
    var claimRequestCount: Int = 0
    private var putChunkSuccessCount: Int = 0

    // Fault injection knobs
    var redirectNextPath: String?
    var extraUploadHeader: (String, String)?
    var forceWeakETag = false
    var dropPayloadAfterBytes: Int?
    /// Leaves the connection open after `dropPayloadAfterBytes`, so only the client can end the download.
    var stallInsteadOfDropping = false
    private var stalledConnections: [NWConnection] = []
    var corruptDownloadedPayload = false
    var forceWrongRangeStart = false
    var forceContentRangeExceedsEnd = false
    var forceStatusOnPayload: Int?
    var payloadStatusQueue: [Int] = []
    var forceMissingPayloadHeaders = false
    var forceMissingAcceptRanges = false
    var forceStatusOnComplete: Int?
    var completeStatusQueue: [(Int, String)] = []
    var forceCompleteErrorCode: String?
    var requireValidReplacesToken = false
    var dropResponseOnFirstComplete = false
    private var droppedFirstComplete = false
    var forceStatusOnRevoke: Int?
    /// Runs after a revoke request arrives and before it is answered.
    var revokeHook: (() -> Void)?
    var force403OnPayloadCount = 0
    /// Runs when a payload request arrives. The response waits until the hook calls its argument.
    var payloadHook: ((@escaping () -> Void) -> Void)?
    var putUploadActions: [(status: Int, code: String?, uploadedBytes: UInt64?, retryAfter: Int?, location: String?, advanceChunk: Bool)] = []
    var getUploadActions: [(status: Int, code: String?, location: String?)] = []
    var getUploadOverrideUploadedBytes: [UInt64] = []
    var putUploadHook: ((Int) -> Void)?
    var delayPutMs: Int = 0
    var forceCreateMaxSizeBytes: UInt64?
    var uploadExpiresInSeconds: TimeInterval = 3600
    var fakeProgressPlusOneOn524 = false
    private var fakeProgressBytes: UInt64 = 0
    private var putCallCount: Int = 0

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

        let pathOnly = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path

        // PUT /upload/<id>?token=...
        if method == "PUT", pathOnly.hasPrefix("/upload/") {
            let id = String(pathOnly.dropFirst("/upload/".count))
            handlePutUpload(conn: conn, linkID: id, headers: headers, body: body)
            return
        }

        // GET /upload/<id>?token=... (breakpoint query)
        if method == "GET", pathOnly.hasPrefix("/upload/") {
            let id = String(pathOnly.dropFirst("/upload/".count))
            handleGetUpload(conn: conn, linkID: id)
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
        let uploadExp = lock.withLock { now().addingTimeInterval(uploadExpiresInSeconds) }
        let reportedMaxBytes = lock.withLock { forceCreateMaxSizeBytes ?? maxBytes }
        var responseObj: [String: Any] = [
            "link_id": id,
            "upload_url": "http://127.0.0.1:\(port)/upload/\(id)?token=uptok_\(id)",
            "upload_method": "PUT",
            "upload_headers": uploadHeaders,
            "upload_expires_at": iso.string(from: uploadExp),
            "revoke_token": revokeToken,
            "max_size_bytes": reportedMaxBytes
        ]
        if let chunkSize = lock.withLock({ uploadChunkSize }) {
            responseObj["upload_chunk_size"] = chunkSize
        }
        sendJSON(conn, status: 201, object: responseObj)
    }

    private func handlePutUpload(conn: NWConnection, linkID: String, headers: [String: String], body: Data) {
        let (callIndex, hook, fakePlusOne, delayMs) = lock.withLock { () -> (Int, ((Int) -> Void)?, Bool, Int) in
            putCallCount += 1
            return (putCallCount, putUploadHook, fakeProgressPlusOneOn524, delayPutMs)
        }
        hook?(callIndex)
        if delayMs > 0 {
            queue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                self?.continueHandlePutUpload(conn: conn, linkID: linkID, headers: headers, body: body, fakePlusOne: fakePlusOne)
            }
            return
        }
        continueHandlePutUpload(conn: conn, linkID: linkID, headers: headers, body: body, fakePlusOne: fakePlusOne)
    }

    private func continueHandlePutUpload(conn: NWConnection, linkID: String, headers: [String: String], body: Data, fakePlusOne: Bool) {
        if fakePlusOne {
            sendJSON(conn, status: 524, object: ["error": ["code": "service_unavailable", "message": "524"]])
            return
        }
        if let injected = lock.withLock({ () -> (status: Int, code: String?, uploadedBytes: UInt64?, retryAfter: Int?, location: String?, advanceChunk: Bool)? in
            guard !putUploadActions.isEmpty else { return nil }
            return putUploadActions.removeFirst()
        }) {
            if injected.advanceChunk {
                lock.withLock {
                    if var rec = links[linkID], rec.status == .uploading {
                        var current = rec.payload ?? Data()
                        current.append(body)
                        rec.payload = current
                        links[linkID] = rec
                    }
                }
            }
            if injected.status == 200 {
                sendJSON(conn, status: 200, object: ["uploaded_bytes": injected.uploadedBytes ?? 0])
                return
            }
            if (300...399).contains(injected.status) {
                let loc = injected.location ?? "https://backup.cchouse.app/redirected"
                let resp = "HTTP/1.1 \(injected.status) Found\r\nLocation: \(loc)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                sendAndClose(conn, Data(resp.utf8))
                return
            }
            var errObj: [String: Any] = ["code": injected.code ?? "service_unavailable", "message": "injected"]
            if let ub = injected.uploadedBytes { errObj["uploaded_bytes"] = ub }
            if let ra = injected.retryAfter { errObj["retry_after_seconds"] = ra }
            let json = (try? JSONSerialization.data(withJSONObject: ["error": errObj])) ?? Data()
            var head = "HTTP/1.1 \(injected.status) Error\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(json.count)\r\n"
            if let ra = injected.retryAfter { head += "Retry-After: \(ra)\r\n" }
            head += "Connection: close\r\n\r\n"
            var out = Data(head.utf8)
            out.append(json)
            sendAndClose(conn, out)
            return
        }

        guard let rangeHeader = headers["content-range"],
              rangeHeader.hasPrefix("bytes ") else {
            sendJSON(conn, status: 400, object: ["error": ["code": "invalid_request", "message": "missing Content-Range"]])
            return
        }
        let spec = rangeHeader.dropFirst("bytes ".count)
        let parts = spec.split(separator: "/")
        guard parts.count == 2,
              let total = UInt64(parts[1]),
              case let bounds = parts[0].split(separator: "-"),
              bounds.count == 2,
              let start = UInt64(bounds[0]),
              let end = UInt64(bounds[1]),
              start <= end,
              end < total,
              UInt64(body.count) == (end - start + 1) else {
            sendJSON(conn, status: 400, object: ["error": ["code": "invalid_request", "message": "bad Content-Range"]])
            return
        }

        enum PutResult {
            case ok(UInt64, Bool)
            case mismatch(UInt64)
            case missing
        }
        let result: PutResult = lock.withLock {
            guard var rec = links[linkID], rec.status == .uploading, rec.expectedSize == total else {
                return .missing
            }
            var current = rec.payload ?? Data()
            let currentLen = UInt64(current.count)
            if start != currentLen {
                return .mismatch(currentLen)
            }
            current.append(body)
            rec.payload = current
            links[linkID] = rec
            putChunkSuccessCount += 1
            let use204 = uploadReturn204OnEvenChunks && (putChunkSuccessCount % 2 == 0)
            return .ok(UInt64(current.count), use204)
        }
        switch result {
        case .missing:
            sendJSON(conn, status: 404, object: ["error": ["code": "link_not_found", "message": "missing"]])
        case .mismatch(let uploaded):
            sendJSON(conn, status: 409, object: [
                "error": [
                    "code": "upload_offset_mismatch",
                    "message": "offset mismatch",
                    "uploaded_bytes": uploaded
                ]
            ])
        case .ok(let uploaded, let use204):
            if use204 {
                let resp = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                sendAndClose(conn, Data(resp.utf8))
            } else {
                sendJSON(conn, status: 200, object: ["uploaded_bytes": uploaded])
            }
        }
    }

    private func handleGetUpload(conn: NWConnection, linkID: String) {
        if let injected = lock.withLock({ () -> (status: Int, code: String?, location: String?)? in
            guard !getUploadActions.isEmpty else { return nil }
            return getUploadActions.removeFirst()
        }) {
            if (300...399).contains(injected.status) {
                let loc = injected.location ?? "https://backup.cchouse.app/redirected"
                let resp = "HTTP/1.1 \(injected.status) Found\r\nLocation: \(loc)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                sendAndClose(conn, Data(resp.utf8))
                return
            }
            sendJSON(conn, status: injected.status, object: ["error": ["code": injected.code ?? "service_unavailable", "message": "injected"]])
            return
        }
        let info: (UInt64, UInt64, Date)? = lock.withLock {
            guard let rec = links[linkID], rec.status == .uploading else { return nil }
            let uploaded: UInt64
            if fakeProgressPlusOneOn524 {
                fakeProgressBytes = min(fakeProgressBytes + 1, rec.expectedSize > 0 ? rec.expectedSize - 1 : 0)
                uploaded = fakeProgressBytes
            } else if !getUploadOverrideUploadedBytes.isEmpty {
                uploaded = getUploadOverrideUploadedBytes.removeFirst()
            } else {
                uploaded = UInt64(rec.payload?.count ?? 0)
            }
            return (uploaded, rec.expectedSize, now().addingTimeInterval(uploadExpiresInSeconds))
        }
        guard let (uploaded, size, expiresAt) = info else {
            sendJSON(conn, status: 410, object: ["error": ["code": "upload_expired", "message": "gone"]])
            return
        }
        let iso = ISO8601DateFormatter()
        sendJSON(conn, status: 200, object: [
            "uploaded_bytes": uploaded,
            "size": size,
            "upload_expires_at": iso.string(from: expiresAt)
        ])
    }

    private func handleCompleteUpload(conn: NWConnection, linkID: String, headers: [String: String], body: Data) {
        if let queued = lock.withLock({ () -> (Int, String)? in
            guard !completeStatusQueue.isEmpty else { return nil }
            return completeStatusQueue.removeFirst()
        }) {
            sendJSON(conn, status: queued.0, object: ["error": ["code": queued.1, "message": "queued"]])
            return
        }
        if let forced = lock.withLock({ forceStatusOnComplete }) {
            let code = lock.withLock({ forceCompleteErrorCode }) ?? "service_unavailable"
            sendJSON(conn, status: forced, object: ["error": ["code": code, "message": "forced"]])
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
                if let replaces, requireValidReplacesToken {
                    let matched = links.values.contains(where: { $0.linkID != linkID && $0.revokeToken == replaces })
                    if !matched {
                        return (403, ["error": ["code": "invalid_revoke_token", "message": "replaces mismatch"]])
                    }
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
            guard var rec = links[linkID], rec.status != .uploading else {
                return (404, ["error": ["code": "link_not_found", "message": "not found"]])
            }
            let currentNow = now()
            if rec.status == .revoked {
                return (410, ["error": ["code": "link_revoked", "message": "revoked"]])
            }
            if rec.status == .expired || currentNow >= rec.expiresAt {
                return (410, ["error": ["code": "link_expired", "message": "expired"]])
            }
            // Expire idle/hard timed-out active session if not yet used.
            if let last = rec.lastActivityAt,
               currentNow.timeIntervalSince(last) >= Double(rec.sessionIdleTimeoutSeconds) {
                if !rec.sentFinalByte && !rec.completedDownload {
                    rec.activeClaimID = nil
                    rec.activeDownloadToken = nil
                    rec.lastActivityAt = nil
                    rec.sessionHardExpiresAt = nil
                    links[linkID] = rec
                }
            }
            if let hard = rec.sessionHardExpiresAt, currentNow >= hard {
                if !rec.sentFinalByte && !rec.completedDownload {
                    rec.activeClaimID = nil
                    rec.activeDownloadToken = nil
                    rec.lastActivityAt = nil
                    rec.sessionHardExpiresAt = nil
                    links[linkID] = rec
                } else {
                    return (410, ["error": ["code": "link_used", "message": "used"]])
                }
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
            rec.lastActivityAt = currentNow
            rec.sessionHardExpiresAt = min(rec.expiresAt, currentNow.addingTimeInterval(3600))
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
        if let hook = lock.withLock({ payloadHook }) {
            hook { [self] in
                queue.async { self.sendPayloadResponse(conn: conn, linkID: linkID, headers: headers) }
            }
            return
        }
        sendPayloadResponse(conn: conn, linkID: linkID, headers: headers)
    }

    private func sendPayloadResponse(conn: NWConnection, linkID: String, headers: [String: String]) {
        let bearer = extractBearer(headers)
        let rangeHeader = headers["range"] ?? ""

        enum Action {
            case jsonError(Int, String)
            case sendSlice(start: Int, end: Int, total: Int, etag: String, data: Data, dropAfter: Int?, missingHeaders: Bool, missingAcceptRanges: Bool)
        }

        let action: Action = lock.withLock {
            if !payloadStatusQueue.isEmpty {
                let st = payloadStatusQueue.removeFirst()
                let code = st == 416 ? "range_not_satisfiable" : "forced_\(st)"
                return .jsonError(st, code)
            }
            if let forcedStatus = forceStatusOnPayload {
                forceStatusOnPayload = nil
                return .jsonError(forcedStatus, "forced_\(forcedStatus)")
            }
            if force403OnPayloadCount > 0 {
                force403OnPayloadCount -= 1
                return .jsonError(403, "invalid_download_token")
            }
            guard var rec = links[linkID], rec.status != .uploading, let rawPayload = rec.payload else {
                return .jsonError(404, "link_not_found")
            }
            let currentNow = now()
            if rec.status == .revoked { return .jsonError(410, "link_revoked") }
            if rec.status == .expired || currentNow >= rec.expiresAt { return .jsonError(410, "link_expired") }
            if rec.completedDownload { return .jsonError(410, "link_used") }
            guard let tok = rec.activeDownloadToken, bearer == tok else {
                return .jsonError(403, "invalid_download_token")
            }
            if let last = rec.lastActivityAt,
               currentNow.timeIntervalSince(last) >= Double(rec.sessionIdleTimeoutSeconds) {
                return .jsonError(403, "invalid_download_token")
            }
            if let hard = rec.sessionHardExpiresAt, currentNow >= hard {
                return .jsonError(403, "invalid_download_token")
            }
            rec.lastActivityAt = currentNow
            links[linkID] = rec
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
            var end = min(total - 1, requestedEnd)
            if forceContentRangeExceedsEnd && end < total - 1 {
                end = min(total - 1, end + 64)
            }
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
            let missing = forceMissingPayloadHeaders
            forceMissingPayloadHeaders = false
            let missingAR = forceMissingAcceptRanges
            forceMissingAcceptRanges = false
            return .sendSlice(start: reportedStart, end: end, total: total, etag: etag, data: slice, dropAfter: dropAfter, missingHeaders: missing, missingAcceptRanges: missingAR)
        }

        switch action {
        case .jsonError(let status, let code):
            sendJSON(conn, status: status, object: ["error": ["code": code, "message": code]])
        case .sendSlice(let start, let end, let total, let etag, let data, let dropAfter, let missingHeaders, let missingAcceptRanges):
            let header: String
            if missingHeaders {
                header = """
                HTTP/1.1 206 Partial Content\r
                Content-Type: application/octet-stream\r
                Content-Length: \(data.count)\r
                Connection: close\r
                \r\n
                """
            } else if missingAcceptRanges {
                header = """
                HTTP/1.1 206 Partial Content\r
                Content-Type: application/octet-stream\r
                ETag: \(etag)\r
                Content-Range: bytes \(start)-\(end)/\(total)\r
                Content-Length: \(data.count)\r
                Connection: close\r
                \r\n
                """
            } else {
                header = """
                HTTP/1.1 206 Partial Content\r
                Content-Type: application/octet-stream\r
                Accept-Ranges: bytes\r
                ETag: \(etag)\r
                Content-Range: bytes \(start)-\(end)/\(total)\r
                Content-Length: \(data.count)\r
                Connection: close\r
                \r\n
                """
            }
            var out = Data(header.utf8)
            if let dropAfter {
                out.append(data.prefix(dropAfter))
                let stall = lock.withLock {
                    dropPayloadAfterBytes = nil
                    if stallInsteadOfDropping { stalledConnections.append(conn) }
                    return stallInsteadOfDropping
                }
                // Send headers + partial payload first with isComplete: false so CFNetwork delivers
                // didReceive response -> didReceive data before observing the premature FIN;
                // sending FIN/RST in the same packet burst can cause URLSession to abort with
                // NSURLErrorNetworkConnectionLost before delivering any body chunks.
                conn.send(content: out, contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { [weak self] _ in
                    guard !stall else { return }
                    self?.queue.asyncAfter(deadline: .now() + .milliseconds(150)) {
                        conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                            conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                                conn.cancel()
                            }
                        })
                    }
                })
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
        let hook = lock.withLock { revokeHook }
        hook?()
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
        // Send with .finalMessage + isComplete: true to emit a clean TCP FIN so the peer
        // deterministically reads all queued bytes on loopback before observing EOF, instead of
        // calling conn.cancel() immediately (which sends TCP RST and drops unread kernel bytes).
        conn.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
                conn.cancel()
            }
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
        let acc = AccountConfig(id: accountID, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH1")
        try store.save(acc)
        let backup1 = try makeBackupData(payloadSize: 4096, passphrase: "pass-one-1234")
        let file1 = tmpRoot.appendingPathComponent("b1.cchbackup")
        try backup1.write(to: file1)

        let receipt1 = try await client.uploadAndActivate(
            fileURL: file1,
            accountID: accountID,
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
        let acc = AccountConfig(id: accountID, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "M1")
        try store.save(acc)
        let backup = try makeBackupData(payloadSize: 2048)
        let file = tmpRoot.appendingPathComponent("over.cchbackup")
        try backup.write(to: file)

        // 413
        server.maxSizeBytes = 100
        do {
            _ = try await client.uploadAndActivate(
                fileURL: file,
                accountID: accountID,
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
                accountMachineIDB64: "M1",
                store: store,
                onProgress: { _, _ in }
            )
            XCTFail("expected protocol violation")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .serviceUnavailable(category: "protocol_violation"))
        }
        server.extraUploadHeader = nil

        // Redirect rejected
        server.redirectNextPath = "http://127.0.0.1:\(server.port)/other"
        do {
            _ = try await client.uploadAndActivate(
                fileURL: file,
                accountID: accountID,
                accountMachineIDB64: "M1",
                store: store,
                onProgress: { _, _ in }
            )
            XCTFail("expected redirect rejected")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .serviceUnavailable(category: "redirect_rejected"))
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
            XCTAssertEqual(err.userMessage, "密码错误或备份文件已损坏。请核对密码，仍打不开时换一份备份。")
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

        // Complete copy is deleted only by an explicit remove (restore success or the user's choice).
        let dlStore = BackupLinkDownloadStore(paths: paths)
        try dlStore.remove(XCTUnwrap(dlStore.localCopy(for: linkID)))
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
            XCTAssertEqual(err, .serviceUnavailable(category: "protocol_violation"))
        }
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: badRangeID)), 0)
    }

    func testActivationPendingProtectedFromExpirySweepAndDeleteMatchesInstance() throws {
        let linkStore = BackupLinkStore(paths: paths)
        let id = AccountID("work")!
        let acc = AccountConfig(id: id, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH-3")
        try store.save(acc)
        let expiredPending = BackupLinkRecord(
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
        try store.saveBackupLinkRecord(expiredPending, for: id)

        // P1-D: sweepExpired clears expired active, MUST NOT clear activationPending.
        linkStore.sweepExpired()
        let afterSweep = try XCTUnwrap(linkStore.load(id))
        XCTAssertNil(afterSweep.active)
        XCTAssertEqual(afterSweep.activationPending?.linkID, "PendingAct1234567890")

        // P2: deleteIfMatches must NOT delete when machineIdB64 differs.
        try linkStore.deleteIfMatches(id, machineIdB64: "MACH-OTHER")
        XCTAssertNotNil(linkStore.load(id, expectedMachineIDB64: "MACH-3"))
        try linkStore.deleteIfMatches(id, machineIdB64: "MACH-3")
        XCTAssertNil(linkStore.load(id, expectedMachineIDB64: "MACH-3"))
    }

    // MARK: - Codex Review Regression Tests (P0 / P1 / P2)

    /// A model whose components are ready, so a restore can create environments. Its backups hold
    /// configuration only and never start a VM.
    @MainActor
    private func makeReadyModel() throws -> AppModel {
        let media = Data("fixture".utf8)
        let hash = SHA256.hash(data: media).map { String(format: "%02x", $0) }.joined()
        try media.write(to: paths.baseDisk)
        try media.write(to: paths.baseEFI)
        try BaseManifest(version: "13.20261204.1", diskID: hash, diskSHA256: hash,
                         diskSize: UInt64(media.count), efiSHA256: hash).encoded().write(to: paths.baseManifest)
        let version = "2.1.1"
        let directory = paths.claudeVersionsDir.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileOps.writeAtomically(media, to: directory.appendingPathComponent("claude"), mode: 0o700)
        try Data((version + "\n").utf8).write(to: paths.claudeCurrentFile)
        let model = try AppModel(paths: paths, secrets: nil)
        XCTAssertTrue(model.canCreateAccount)
        return model
    }

    @MainActor
    private func waitForPhase(_ flow: RestoreFlow, line: UInt = #line, _ matches: (RestoreFlow.Phase) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !matches(flow.phase), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard matches(flow.phase) else {
            XCTFail("restore flow stuck at \(flow.phase)", line: line)
            throw CancellationError()
        }
    }

    @MainActor
    private func openPreview(_ flow: RestoreFlow, link linkID: String, passphrase: String,
                             line: UInt = #line) async throws -> RestoreFlow.InspectedBackup {
        flow.setSourceInput(server.baseURL.appendingPathComponent("b/\(linkID)").absoluteString)
        return try await openPreview(flow, passphrase: passphrase, line: line)
    }

    @MainActor
    private func openPreview(_ flow: RestoreFlow, passphrase: String, line: UInt = #line) async throws -> RestoreFlow.InspectedBackup {
        flow.passphrase = passphrase
        flow.inspectSelected()
        try await waitForPhase(flow, line: line) { if case .preview = $0 { true } else { false } }
        guard case .preview(let inspected) = flow.phase else { throw CancellationError() }
        return inspected
    }

    @MainActor
    private func restore(_ flow: RestoreFlow, _ inspected: RestoreFlow.InspectedBackup, name: String, line: UInt = #line) async throws {
        flow.displayName = name
        flow.startRestore(inspected)
        try await waitForPhase(flow, line: line) { if case .ready = $0 { true } else { false } }
    }

    /// The user picks one copy; only that one goes, and only while it is exactly what was listed.
    @MainActor
    func testDeletingAPickedCopyLeavesEverythingElse() throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let dlStore = BackupLinkDownloadStore(paths: paths), files = FileManager.default
        let backup = try makeBackupData(payloadSize: 1024)
        func seed(_ id: String, _ name: String, bytes: Int, size: UInt64) throws {
            try dlStore.saveState(.init(linkID: id, claimID: "claim", size: size))
            let url = dlStore.directoryURL(for: id).appendingPathComponent(name)
            try backup.prefix(bytes).write(to: url)
            XCTAssertEqual(chmod(url.path, 0o600), 0)
        }
        func copy(_ id: String) throws -> BackupLinkDownloadStore.LocalCopy {
            try XCTUnwrap(dlStore.localCopies().first { $0.linkTail == String(id.suffix(6)) })
        }
        let complete = BackupLinkDownloadStore.completeFileName, part = BackupLinkDownloadStore.partFileName
        let a = "PickedCopy1234aaaaaa", b = "PickedCopy1234bbbbbb", c = "PickedCopy1234cccccc", d = "PickedCopy1234dddddd"
        try seed(a, complete, bytes: 100, size: 100)
        try seed(b, complete, bytes: 100, size: 100)
        try seed(c, part, bytes: 40, size: 100)
        try seed(d, part, bytes: 100, size: 100)
        XCTAssertEqual(try copy(a).progress, .downloaded)
        XCTAssertEqual(try copy(c).progress, .partial(total: 100))
        XCTAssertEqual(try copy(d).progress, .unchecked)
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: d)), 100, "listing changes nothing")

        // Never listed: a renamed directory, one holding something else, and a link to a directory.
        try files.copyItem(at: dlStore.directoryURL(for: a), to: paths.runDir.appendingPathComponent("backup-link-dl-renamed"))
        let outside = tmpRoot.appendingPathComponent("outside")
        try files.copyItem(at: dlStore.directoryURL(for: a), to: outside)
        let linked = "PickedCopy1234eeeeee"
        try files.createSymbolicLink(at: dlStore.directoryURL(for: linked), withDestinationURL: outside)
        XCTAssertEqual(dlStore.localCopies().count, 4)
        let picked = try copy(b)
        let extra = dlStore.directoryURL(for: b).appendingPathComponent("mine.cchbackup")
        try Data("mine".utf8).write(to: extra)
        XCTAssertThrowsError(try model.deleteLinkCopy(picked))
        XCTAssertTrue(files.fileExists(atPath: extra.path) && files.fileExists(atPath: dlStore.completeURL(for: b).path))
        try files.removeItem(at: extra)

        // Two backups in one directory before it is listed: one row must not stand for both.
        let second = dlStore.partURL(for: a)
        try Data("other backup".utf8).write(to: second)
        XCTAssertNil(dlStore.localCopies().first { $0.linkTail == "aaaaaa" })
        try files.removeItem(at: second)

        // Shorter or longer than the link announced: never promised as restorable.
        for (id, name, bytes) in [(a, complete, 60), (c, part, 140)] {
            let url = dlStore.directoryURL(for: id).appendingPathComponent(name), original = try Data(contentsOf: url)
            try Data(count: bytes).write(to: url)
            let damaged = try copy(id)
            XCTAssertEqual(damaged.progress, .mismatched)
            XCTAssertTrue(PreferencesSheet.linkCopyDetail(damaged).contains("可能已损坏"))
            XCTAssertFalse(PreferencesSheet.linkCopyDetail(damaged).contains("恢复"))
            try original.write(to: url)
        }

        // The download finished after the list was shown.
        let stale = try copy(d)
        try files.moveItem(at: dlStore.partURL(for: d), to: dlStore.completeURL(for: d))
        XCTAssertThrowsError(try model.deleteLinkCopy(stale))
        XCTAssertTrue(files.fileExists(atPath: dlStore.completeURL(for: d).path))

        // Reading any backup blocks it, whether or not the source was a link.
        model.beginBackupRead()
        XCTAssertThrowsError(try model.deleteLinkCopy(picked)) { XCTAssertEqual("\($0)", AppModel.backupCopiesBusy) }
        model.endBackupRead()
        let transfer = model.beginBackupTransfer(.downloading)
        XCTAssertThrowsError(try model.deleteLinkCopy(picked))
        model.endBackupTransfer(transfer)
        XCTAssertEqual(dlStore.localCopies().count, 4)

        try model.deleteLinkCopy(picked)
        XCTAssertFalse(files.fileExists(atPath: dlStore.directoryURL(for: b).path))
        XCTAssertEqual(Set(dlStore.localCopies().map(\.linkTail)), ["aaaaaa", "cccccc", "dddddd"])
        XCTAssertThrowsError(try model.deleteLinkCopy(picked))
        XCTAssertTrue(files.fileExists(atPath: outside.appendingPathComponent(complete).path))
    }

    private func contents(_ dir: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: dir.path).map {
            ($0, try Data(contentsOf: dir.appendingPathComponent($0)))
        })
    }

    /// The copy goes after a full restore only while its directory holds nothing but what was restored.
    @MainActor
    func testFinishedRestoreKeepsADirectoryThatHoldsAnythingElse() async throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let dlStore = BackupLinkDownloadStore(paths: paths)
        let backup = try makeBackupData(payloadSize: 0, passphrase: "link-pass-x")
        let names = [BackupLinkDownloadStore.partFileName, "mine.cchbackup", BackupLinkDownloadStore.completeFileName]
        for (index, name) in names.enumerated() {
            let linkID = "Extra\(index)23456789012345", dir = dlStore.directoryURL(for: linkID)
            server.seedActiveLink(linkID: linkID, payload: backup)
            let flow = RestoreFlow(model: model, linkClient: makeClient())
            let inspected = try await openPreview(flow, link: linkID, passphrase: "link-pass-x")
            // The last round replaces the copy after it was read.
            let extra = dir.appendingPathComponent(name)
            try Data("another backup".utf8).write(to: extra)
            XCTAssertEqual(chmod(extra.path, 0o600), 0)
            let before = try contents(dir)
            try await restore(flow, inspected, name: "Extra \(index)")
            XCTAssertEqual(try contents(dir), before, name)
            dlStore.cleanOnStartup(now: .distantFuture)
            XCTAssertEqual(try contents(dir), before, "startup: \(name)")
        }
    }

    /// Expired or dead downloads are cleaned up, but never together with a file that is not known to be theirs.
    func testDownloadCleanupKeepsWhatItCannotAttribute() throws {
        let dlStore = BackupLinkDownloadStore(paths: paths), files = FileManager.default
        let backup = try makeBackupData(payloadSize: 200_000, chunkSize: BackupContainer.minChunkSize), size = UInt64(backup.count)
        let sha = String(repeating: "0", count: 64), expired = Date().addingTimeInterval(-3600)
        func seed(_ id: String, part: Data?, extra: String? = nil, expiresAt: Date? = nil) throws -> URL {
            try dlStore.saveState(.init(linkID: id, claimID: "claim", size: size, sha256: sha, expiresAt: expiresAt ?? expired))
            let dir = dlStore.directoryURL(for: id)
            if let part { try part.write(to: dlStore.partURL(for: id)) }
            if let extra { try Data("mine".utf8).write(to: dir.appendingPathComponent(extra)) }
            return dir
        }
        let sweeps: [(String, (String) -> Void)] = [
            ("Startup", { _ in dlStore.cleanOnStartup() }), ("DeadLink", { dlStore.removeIncompleteDirectory(for: $0) }),
        ]
        for (label, sweep) in sweeps {
            for part in [0, 5, 40, 70_000, backup.count - 1, nil] {
                let id = "\(label)Clean\(part ?? 9)234567890", dir = try seed(id, part: part.map { backup.prefix($0) })
                XCTAssertEqual(dlStore.localCopy(for: id)?.progress, part.map { _ in .partial(total: size) }, id)
                sweep(id)
                XCTAssertFalse(files.fileExists(atPath: dir.path), id)
            }
            // Beside another file, or in place of the download: other whole backups, or no backup at all.
            let others = try [40, 70_000].map { try makeBackupData(payloadSize: $0, chunkSize: BackupContainer.minChunkSize) }
            for (index, part) in ([backup.prefix(40)] + others + [Data("mine".utf8), backup + backup]).enumerated() {
                let id = "\(label)Other\(index)234567890"
                let dir = try seed(id, part: part, extra: index == 0 ? "mine.cchbackup" : nil), before = try contents(dir)
                // Settings must not offer it as the unfinished download of this link. The last one is listed as damaged.
                XCTAssertEqual(dlStore.localCopy(for: id)?.progress, index == 4 ? .mismatched : nil, id)
                sweep(id)
                XCTAssertEqual(try contents(dir), before, id)
            }
        }

        // Longer than announced, or complete with another checksum: not this download as far as startup can tell.
        for part in [backup + backup, backup] {
            let id = "Mismatched\(part.count)234567890", dir = try seed(id, part: part), before = try contents(dir)
            dlStore.cleanOnStartup()
            XCTAssertEqual(try contents(dir), before, id)
        }

        // A renamed directory names another link in its state. Neither of the two is touched.
        let original = try seed("Renamed12345678901234", part: backup.prefix(40), expiresAt: .distantFuture)
        let renamed = paths.runDir.appendingPathComponent("backup-link-dl-renamed")
        try files.copyItem(at: original, to: renamed)
        try (backup + backup).write(to: renamed.appendingPathComponent(BackupLinkDownloadStore.partFileName))
        let before = try (contents(original), contents(renamed))
        dlStore.cleanOnStartup()
        XCTAssertEqual(try contents(original), before.0)
        XCTAssertEqual(try contents(renamed), before.1)

        // A copy that appeared while the finished download was being checked is not overwritten.
        let raced = "Raced1234567890123456", dir = try seed(raced, part: backup)
        try Data("mine".utf8).write(to: dlStore.completeURL(for: raced))
        let both = try contents(dir)
        var state = try XCTUnwrap(dlStore.loadState(linkID: raced))
        XCTAssertThrowsError(try dlStore.promotePartToComplete(dir: dir, state: &state))
        XCTAssertEqual(try contents(dir), both)
    }

    /// Files of another link, or without a record, in the directory of a dead link are not taken over by it.
    @MainActor
    func testDeadLinkKeepsFilesItDidNotDownload() async throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let dlStore = BackupLinkDownloadStore(paths: paths), files = FileManager.default
        let backup = try makeBackupData(payloadSize: 1024)
        for recorded in [true, false] {
            let other = "OtherLink\(recorded)1234567", dead = "DeadLink\(recorded)12345678"
            try dlStore.saveState(.init(linkID: other, claimID: "claim", size: UInt64(backup.count)))
            try backup.write(to: dlStore.partURL(for: other))
            if !recorded { try files.removeItem(at: dlStore.stateURL(for: other)) }
            let dir = dlStore.directoryURL(for: dead)
            try files.moveItem(at: dlStore.directoryURL(for: other), to: dir)
            let before = try contents(dir)
            server.seedActiveLink(linkID: dead, payload: backup, status: .expired)
            let flow = RestoreFlow(model: model, linkClient: makeClient())
            flow.setSourceInput(server.baseURL.appendingPathComponent("b/\(dead)").absoluteString)
            flow.passphrase = "correct-horse-1"
            flow.inspectSelected()
            try await waitForPhase(flow) { if case .failed = $0 { true } else if case .pickFile = $0 { true } else { false } }
            XCTAssertEqual(try contents(dir), before)
            guard case .failed(let message, _) = flow.phase else { return XCTFail("\(flow.phase)") }
            XCTAssertTrue(message.contains(dir.lastPathComponent) && message.contains("移到别处"), message)
        }
    }

    /// Cancelled once the environment is being created: it is complete, but the copy stays.
    @MainActor
    func testCancelDuringCreationKeepsTheCopy() async throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let linkID = "CancelCreate12345678"
        server.seedActiveLink(linkID: linkID, payload: try makeBackupData(payloadSize: 0))
        let flow = RestoreFlow(model: model, linkClient: makeClient())
        let inspected = try await openPreview(flow, link: linkID, passphrase: "correct-horse-1")
        flow.displayName = "Cancelled"
        let added = model.$selectedID.dropFirst().sink { _ in flow.cancelActive() }
        defer { added.cancel() }
        flow.startRestore(inspected)
        try await waitForPhase(flow) { if case .ready = $0 { true } else { false } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: BackupLinkDownloadStore(paths: paths).completeURL(for: linkID).path))
    }

    /// Closing the sheet only cancels: the copy stays protected until the task has really ended.
    @MainActor
    func testCopiesStayProtectedUntilTheRestoreTaskEnds() async throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let url = tmpRoot.appendingPathComponent("local-read.cchbackup")
        try makeBackupData(payloadSize: 0, passphrase: "local-pass-r").write(to: url)
        let flow = RestoreFlow(model: model, linkClient: makeClient())
        flow.selectedURL = url
        flow.passphrase = "local-pass-r"
        XCTAssertFalse(model.backupCopiesInUse)
        flow.inspectSelected()
        XCTAssertTrue(model.backupCopiesInUse)
        flow.dismiss()
        XCTAssertTrue(model.backupCopiesInUse)
        let deadline = ContinuousClock.now + .seconds(20)
        while model.backupCopiesInUse, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.backupCopiesInUse)
    }

    /// A link works once, so a downloaded copy may be the only one left. Restoring something else,
    /// cancelling or failing keeps it, and it still restores without the service.
    @MainActor
    func testOnlyTheRestoredLinkCopyIsRemoved() async throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let dlStore = BackupLinkDownloadStore(paths: paths)
        func hasCopy(_ id: String) -> Bool { FileManager.default.fileExists(atPath: dlStore.completeURL(for: id).path) }
        let localB = tmpRoot.appendingPathComponent("local-b.cchbackup")
        try makeBackupData(payloadSize: 0, passphrase: "local-pass-b").write(to: localB)
        let backupA = try makeBackupData(payloadSize: 0, passphrase: "link-pass-a")

        enum Other: String, CaseIterable { case localFile, otherLink, cancelled, failed }
        for (index, other) in Other.allCases.enumerated() {
            let linkA = "LinkA\(index)23456789012345", linkB = "LinkB\(index)23456789012345"
            server.seedActiveLink(linkID: linkA, payload: backupA)
            let flow = RestoreFlow(model: model, linkClient: makeClient())
            let inspectedA = try await openPreview(flow, link: linkA, passphrase: "link-pass-a")
            XCTAssertTrue(hasCopy(linkA))

            switch other {
            case .localFile:
                flow.reselectFile(inspectedA)
                flow.selectedURL = localB
                try await restore(flow, openPreview(flow, passphrase: "local-pass-b"), name: "Local B")
            case .otherLink:
                server.seedActiveLink(linkID: linkB, payload: try makeBackupData(payloadSize: 0, passphrase: "link-pass-b"))
                flow.reselectFile(inspectedA)
                try await restore(flow, openPreview(flow, link: linkB, passphrase: "link-pass-b"), name: "Link B")
                XCTAssertFalse(hasCopy(linkB), "the restored copy is no longer needed")
            case .cancelled:
                flow.displayName = "Cancelled A"
                flow.startRestore(inspectedA)
                flow.cancelActive()
                try await waitForPhase(flow) { if case .preview = $0 { true } else { false } }
            case .failed:
                let baseDisk = try Data(contentsOf: paths.baseDisk)
                try FileManager.default.removeItem(at: paths.baseDisk)
                flow.displayName = "Failed A"
                flow.startRestore(inspectedA)
                try await waitForPhase(flow) { if case .failed = $0 { true } else { false } }
                try baseDisk.write(to: paths.baseDisk)
            }
            flow.dismiss()
            XCTAssertTrue(hasCopy(linkA), other.rawValue)

            // A later session restores A from the copy alone.
            let requests = server.observedRequests.count
            let later = RestoreFlow(model: model, linkClient: makeClient())
            try await restore(later, openPreview(later, link: linkA, passphrase: "link-pass-a"), name: "Later A \(index)")
            XCTAssertEqual(server.observedRequests.count, requests, other.rawValue)
            XCTAssertFalse(hasCopy(linkA), other.rawValue)
        }
    }

    /// Cancelling with part of the body on disk keeps the breakpoint and creates nothing.
    @MainActor
    func testCancelAfterBodyArrivedResumesWithoutCreatingAnEnvironment() async throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let linkID = "CancelBody1234567890"
        server.seedActiveLink(linkID: linkID, payload: try makeBackupData(payloadSize: 3_000_000, passphrase: "cancel-body-1"))
        server.stallInsteadOfDropping = true
        var requests = 0
        server.payloadHook = { [server] answer in
            requests += 1
            if requests == 2 { server?.dropPayloadAfterBytes = 700_000 }
            answer()
        }
        let dlStore = BackupLinkDownloadStore(paths: paths)
        let part = dlStore.partURL(for: linkID)
        let flow = RestoreFlow(model: model, linkClient: makeClient())
        flow.setSourceInput(server.baseURL.appendingPathComponent("b/\(linkID)").absoluteString)
        flow.passphrase = "cancel-body-1"
        flow.inspectSelected()
        let deadline = ContinuousClock.now + .seconds(20)
        while dlStore.fileSize(at: part) ?? 0 <= UInt64(BackupContainer.defaultProbeByteCount), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        flow.cancelActive()
        try await waitForPhase(flow) { if case .pickFile = $0 { true } else { false } }
        XCTAssertNil(flow.sourceError)
        XCTAssertNil(flow.passphraseError)
        let kept = try XCTUnwrap(dlStore.fileSize(at: part))
        XCTAssertGreaterThan(kept, UInt64(BackupContainer.defaultProbeByteCount))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dlStore.completeURL(for: linkID).path))
        XCTAssertTrue(store.loadAll().isEmpty)

        server.payloadHook = nil
        let before = server.observedRequests.count
        let inspected = try await openPreview(flow, link: linkID, passphrase: "cancel-body-1")
        let ranges = server.observedRequests.dropFirst(before).compactMap { $0.headers["range"] }
        XCTAssertTrue(ranges.first?.hasPrefix("bytes=\(kept)-") == true, "\(ranges)")
        XCTAssertNotNil(inspected.claudeArchiveURL)
        XCTAssertTrue(store.loadAll().isEmpty)
        flow.dismiss()
    }

    /// The first chunk cannot tell a wrong password from damage. A later one can.
    @MainActor
    func testDamagedBackupsAreNotBlamedOnThePasswordAlone() async throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let good = try makeBackupData(payloadSize: 200_000, passphrase: "damage-pass-1", chunkSize: BackupContainer.minChunkSize)
        let header = good[8..<12].reduce(0) { $0 << 8 | Int($1) }
        var linkFlow: RestoreFlow!
        for (index, offset) in [12 + header + 100, good.count - 1].enumerated() {
            var bad = good
            bad[offset] ^= 1
            let file = tmpRoot.appendingPathComponent("damaged-\(index).cchbackup")
            try bad.write(to: file)
            let linkID = "Damaged\(index)234567890123"
            server.seedActiveLink(linkID: linkID, payload: bad)
            for viaLink in [false, true] {
                let flow = RestoreFlow(model: model, linkClient: makeClient())
                if viaLink {
                    flow.setSourceInput(server.baseURL.appendingPathComponent("b/\(linkID)").absoluteString)
                } else {
                    flow.selectedURL = file
                }
                flow.passphrase = "damage-pass-1"
                flow.inspectSelected()
                if index == 0 {
                    try await waitForPhase(flow) { if case .pickFile = $0 { true } else { false } }
                    let message = try XCTUnwrap(flow.passphraseError)
                    XCTAssertTrue(message.contains("密码错误或备份文件已损坏"), message)
                } else {
                    try await waitForPhase(flow) { if case .failed = $0 { true } else { false } }
                    guard case .failed(let message, _) = flow.phase else { return }
                    XCTAssertTrue(message.contains("备份文件已损坏") && !message.contains("密码"), message)
                }
                linkFlow = flow
            }
        }
        linkFlow.dismiss()

        // A finished download that went bad on the Mac's disk names the backup, not a system error.
        let linkID = "LocalCopyDamaged1234"
        server.seedActiveLink(linkID: linkID, payload: good)
        let first = RestoreFlow(model: model, linkClient: makeClient())
        _ = try await openPreview(first, link: linkID, passphrase: "damage-pass-1")
        first.dismiss()
        let copy = BackupLinkDownloadStore(paths: paths).completeURL(for: linkID)
        var bytes = try Data(contentsOf: copy)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: copy)
        let second = RestoreFlow(model: model, linkClient: makeClient())
        second.setSourceInput(server.baseURL.appendingPathComponent("b/\(linkID)").absoluteString)
        second.passphrase = "damage-pass-1"
        second.inspectSelected()
        try await waitForPhase(second) { if case .pickFile = $0 { true } else { false } }
        XCTAssertEqual(second.sourceError, BackupLinkError.corruptDownloadUnrecoverable.userMessage)
    }

    /// The network that failed its check is left out of the new environment, so the copy still holds
    /// something the user may want back.
    @MainActor
    func testCopyStaysWhenTheBackupNodeWasSkipped() async throws {
        let model = try makeReadyModel()
        defer { model.shutdownControl() }
        let url = tmpRoot.appendingPathComponent("node.cchbackup")
        try BackupContainer.seal(
            manifest: .init(source: .init(appVersion: "0.1.27"),
                            account: .init(suggestedID: AccountID("node")!, displayName: "Node", cpus: 2, memoryMiB: 2048,
                                           network: .fixedNode, fixedNodeLocked: true, clipboardSync: true),
                            contents: .init(hasProxySecret: true, hasClaudeState: false, hasBrowserState: false)),
            secret: .init(exit: "socks5://fixture-user:fixture-password@192.0.2.40:1080"),
            claudeArchiveURL: nil, browserArchiveURL: nil, passphrase: "node-pass-1", to: url)
        let linkID = "NodeLink123456789012"
        server.seedActiveLink(linkID: linkID, payload: try Data(contentsOf: url))
        let copy = BackupLinkDownloadStore(paths: paths).completeURL(for: linkID)
        for passes in [false, true] {
            let flow = RestoreFlow(model: model, probeNode: { _, _ in
                if passes { return BackupUXFixture.probe }
                throw NodeProbeRunner.Failure(step: .connectivity, label: "失败", message: "fixture")
            }, linkClient: makeClient())
            let inspected = try await openPreview(flow, link: linkID, passphrase: "node-pass-1")
            let deadline = ContinuousClock.now + .seconds(5)
            while !flow.canRestore(inspected), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try await restore(flow, inspected, name: passes ? "Whole" : "Without Node")
            XCTAssertEqual(FileManager.default.fileExists(atPath: copy.path), !passes)
        }
    }

    func testCleanOnStartupPreservesDirectoryOnReadOrRenameFailure() throws {
        // P0-2: Unreadable state.json or rename failure must NEVER delete the directory.
        let dlStore = BackupLinkDownloadStore(paths: paths)
        let data = try makeBackupData(payloadSize: 1024, passphrase: "p02-pass-1234")
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        // Case 1: Unreadable state.json (chmod 0000)
        let idRead = "UnreadableState12345"
        let stRead = BackupLinkDownloadStore.DownloadState(
            linkID: idRead, claimID: "c1", downloadToken: "t1",
            size: UInt64(data.count), sha256: sha, etag: "\"\(sha)\"",
            expiresAt: Date().addingTimeInterval(-3600)
        )
        try dlStore.saveState(stRead)
        try data.write(to: dlStore.partURL(for: idRead))
        let stateFile = dlStore.stateURL(for: idRead)
        chmod(stateFile.path, 0o000)
        defer { chmod(stateFile.path, 0o600) }
        dlStore.cleanOnStartup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: dlStore.directoryURL(for: idRead).path))

        // Case 2: Rename failure (read-only parent dir 0500)
        let idRename = "RenameFailLink123456"
        let stRename = BackupLinkDownloadStore.DownloadState(
            linkID: idRename, claimID: "c2", downloadToken: "t2",
            size: UInt64(data.count), sha256: sha, etag: "\"\(sha)\"",
            expiresAt: Date().addingTimeInterval(-3600)
        )
        try dlStore.saveState(stRename)
        try data.write(to: dlStore.partURL(for: idRename))
        let renameDir = dlStore.directoryURL(for: idRename)
        chmod(renameDir.path, 0o500)
        defer { chmod(renameDir.path, 0o700) }
        dlStore.cleanOnStartup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: dlStore.partURL(for: idRename).path))
    }

    func testActivationPendingPreservedOn5xxAndBlocksNewUploadOrRevoke() async throws {
        // P1-1: 5xx on complete keeps activation_pending and blocks subsequent uploads/revokes with activationUnconfirmed.
        let client = makeClient()
        let acc = AccountConfig(id: AccountID("work")!, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH-P11")
        try store.save(acc)
        let backup = try makeBackupData(payloadSize: 1024)
        let file = tmpRoot.appendingPathComponent("p11.cchbackup")
        try backup.write(to: file)

        server.forceStatusOnComplete = 503
        do {
            _ = try await client.uploadAndActivate(
                fileURL: file, accountID: acc.id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in }
            )
            XCTFail("expected activationUnconfirmed")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .activationUnconfirmed)
            XCTAssertEqual(err.userMessage, "上一次生成的链接还没确认，请连上网后再试。")
        }
        XCTAssertNotNil(store.loadBackupLinkRecord(for: acc.id, expectedMachineIDB64: acc.machineIdB64)?.activationPending)

        // While still 503, reconciliation blocks any new upload or revoke.
        do {
            _ = try await client.reconcilePendingActivationIfNeeded(accountID: acc.id, accountMachineIDB64: acc.machineIdB64, store: store)
            XCTFail("expected activationUnconfirmed")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .activationUnconfirmed)
        }
        XCTAssertNotNil(store.loadBackupLinkRecord(for: acc.id, expectedMachineIDB64: acc.machineIdB64)?.activationPending)

        // Definitive rejection (400 upload_incomplete) clears activationPending.
        server.forceStatusOnComplete = 400
        server.forceCompleteErrorCode = "upload_incomplete"
        let reconciled = try await client.reconcilePendingActivationIfNeeded(accountID: acc.id, accountMachineIDB64: acc.machineIdB64, store: store)
        XCTAssertNil(reconciled?.activationPending)
    }

    func testConfigBumpThenDeleteAndRecreateSameIDDoesNotLeakOldLinkRecord() throws {
        // P1-2: Mutate samePath (bumps config.generation), delete account, recreate same ID -> old record gone & unreadable.
        let id = AccountID("work")!
        var acc = AccountConfig(id: id, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH-OLD")
        try store.save(acc)
        let rec = BackupLinkRecord(
            accountMachineIDB64: acc.machineIdB64,
            active: .init(linkID: "OldLink1234567890123", url: "https://cchouse.app/b/OldLink1234567890123",
                          revokeToken: "rev_old", createdAt: Date(), expiresAt: Date().addingTimeInterval(3600)),
            activationPending: nil
        )
        try store.saveBackupLinkRecord(rec, for: id)

        // Mutate samePath via store.save (bumps config.generation automatically).
        acc.samePath.toggle()
        try store.save(acc)

        // Delete via real AccountStore delete transaction (cleans backup link secret by machineIdB64).
        try store.delete(id)
        XCTAssertNil(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: "MACH-OLD"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupLinkSecret(id).path))

        // Recreate same ID with new machineIdB64 -> even if stale file existed, load rejects mismatched machineIdB64.
        let recreated = AccountConfig(id: id, displayName: "Work", macAddress: "02:11:22:33:44:66",
                                      cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH-NEW")
        try store.save(recreated)
        XCTAssertNil(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: recreated.machineIdB64))
    }

    func testCloseAccountWritesBlocksAsyncBackupLinkStoreWrite() throws {
        // P1-3: After closeAccountWrites(), saving or deleting backup link record must throw and write nothing.
        let id = AccountID("work")!
        let acc = AccountConfig(id: id, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH-GATE")
        try store.save(acc)
        store.closeAccountWrites()

        let rec = BackupLinkRecord(
            accountMachineIDB64: acc.machineIdB64,
            active: .init(linkID: "GateLink123456789012", url: "https://cchouse.app/b/GateLink123456789012",
                          revokeToken: "rev_gate", createdAt: Date(), expiresAt: Date().addingTimeInterval(3600)),
            activationPending: nil
        )
        XCTAssertThrowsError(try store.saveBackupLinkRecord(rec, for: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.backupLinkSecret(id).path))
    }

    func testCorruptDownloadResumesFromNewBreakpointInsteadOfRestartingFromZero() async throws {
        // P1-4: First corrupt detection truncates once; subsequent retry mid-download resumes from new breakpoint without resetting to 0.
        let client = makeClient()
        let big = try makeBackupData(payloadSize: 1_500_000, passphrase: "corrupt-resume-1")
        let linkID = "CorruptResume1234567"
        server.seedActiveLink(linkID: linkID, payload: big)
        server.corruptDownloadedPayload = true

        // First run finishes download -> SHA mismatch -> corrupt=true, truncated once to 0.
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "corrupt-resume-1", paths: paths, onPhase: { _ in })
            XCTFail("expected corruptDownloadRetryable")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .corruptDownloadRetryable)
        }
        let dlStore = BackupLinkDownloadStore(paths: paths)
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: linkID)), 0)

        // Fix server payload, drop mid-download on retry -> .part has non-zero progress, corrupt stays true.
        server.corruptDownloadedPayload = false
        server.dropPayloadAfterBytes = 400_000
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "corrupt-resume-1", paths: paths, onPhase: { _ in })
            XCTFail("expected downloadInterrupted")
        } catch let err as BackupLinkError {
            if case .downloadInterrupted(let received, _) = err {
                XCTAssertGreaterThan(received, 0)
            } else {
                XCTFail("unexpected error: \(err)")
            }
        }
        let midLen = dlStore.fileSize(at: dlStore.partURL(for: linkID)) ?? 0
        XCTAssertGreaterThan(midLen, 0)
        XCTAssertTrue(dlStore.loadState(linkID: linkID)?.corrupt == true)

        // Next resume must start from midLen (not 0!) and complete cleanly.
        let reqsBefore = server.observedRequests.count
        let completeURL = try await client.downloadAndVerify(linkID: linkID, passphrase: "corrupt-resume-1", paths: paths, onPhase: { _ in })
        XCTAssertEqual(try Data(contentsOf: completeURL), big)
        let resumeRange = server.observedRequests.dropFirst(reqsBefore).first(where: { $0.path.hasSuffix("/payload") })?.headers["range"]
        XCTAssertTrue(resumeRange?.hasPrefix("bytes=\(midLen)-") == true, "expected resume from \(midLen), got \(String(describing: resumeRange))")
        XCTAssertEqual(dlStore.loadState(linkID: linkID)?.corrupt, false)
    }

    func testTransient408MissingHeadersPreserveProgressAndBadStartFromNonZeroResets() async throws {
        // P1-5 & P2-3: 408 and missing headers preserve non-zero .part; bad start from non-zero resets to 0; probe rejects oversized Content-Range.
        let client = makeClient()
        let big = try makeBackupData(payloadSize: 2_600_000, passphrase: "p15-pass-12345")
        let linkID = "TransientP15Link1234"
        server.seedActiveLink(linkID: linkID, payload: big)

        // Complete initial probe with wrong password so chunk 0 is cached, then drop mid-download with right password.
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "wrong-p15-pass", paths: paths, onPhase: { _ in })
        } catch {}
        server.dropPayloadAfterBytes = 300_000
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "p15-pass-12345", paths: paths, onPhase: { _ in })
            XCTFail("expected drop")
        } catch {}
        let dlStore = BackupLinkDownloadStore(paths: paths)
        let savedLen = dlStore.fileSize(at: dlStore.partURL(for: linkID)) ?? 0
        XCTAssertGreaterThan(savedLen, UInt64(BackupContainer.defaultProbeByteCount))

        // 408 preserves progress.
        server.forceStatusOnPayload = 408
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "p15-pass-12345", paths: paths, onPhase: { _ in })
            XCTFail("expected interrupted")
        } catch let err as BackupLinkError {
            if case .downloadInterrupted(let r, _) = err { XCTAssertEqual(r, savedLen) }
            else { XCTFail("expected downloadInterrupted, got \(err)") }
        }
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: linkID)), savedLen)

        // Missing ETag/Content-Range headers on 206 preserve progress.
        server.forceMissingPayloadHeaders = true
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "p15-pass-12345", paths: paths, onPhase: { _ in })
            XCTFail("expected interrupted")
        } catch let err as BackupLinkError {
            if case .downloadInterrupted(let r, _) = err { XCTAssertEqual(r, savedLen) }
            else { XCTFail("expected downloadInterrupted, got \(err)") }
        }
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: linkID)), savedLen)

        // Bad start from non-zero resets .part to 0.
        server.forceWrongRangeStart = true
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "p15-pass-12345", paths: paths, onPhase: { _ in })
            XCTFail("expected reset")
        } catch {}
        server.forceWrongRangeStart = false
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: linkID)), 0)

        // Probe Content-Range exceeding requested end is cancelled immediately.
        let exceedID = "ExceedProbeLink12345"
        server.seedActiveLink(linkID: exceedID, payload: big)
        server.forceContentRangeExceedsEnd = true
        do {
            _ = try await client.downloadAndVerify(linkID: exceedID, passphrase: "p15-pass-12345", paths: paths, onPhase: { _ in })
            XCTFail("expected failure on oversized Content-Range")
        } catch {}
        server.forceContentRangeExceedsEnd = false
    }

    func testFixedUserAgentAndStrictHeaderAllowlistAndBounded403Reclaim() async throws {
        // P1-7 & P1-6 & P2-3 (uploading rejected, idle timeout, cancellation, diskFull)
        let client = makeClient()
        let data = try makeBackupData(payloadSize: 2048, passphrase: "ua-pass-12345")

        // Uploading (not yet activated) link must be rejected with 404.
        let uploadingID = "UploadingOnly1234567"
        server.seedActiveLink(linkID: uploadingID, payload: data, status: .uploading)
        do {
            _ = try await client.downloadAndVerify(linkID: uploadingID, passphrase: "ua-pass-12345", paths: paths, onPhase: { _ in })
            XCTFail("expected 404 for uploading link")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .invalidLink)
        }
        // Incomplete directory cleaned on terminal 404.
        XCTAssertFalse(FileManager.default.fileExists(atPath: BackupLinkDownloadStore(paths: paths).directoryURL(for: uploadingID).path))

        // Bounded 403 reclaim: at most 1 reclaim retry (never infinite recursion).
        let id403 = "Bounded403Link123456"
        server.seedActiveLink(linkID: id403, payload: data)
        server.force403OnPayloadCount = 5
        let claimsBefore = server.claimRequestCount
        do {
            _ = try await client.downloadAndVerify(linkID: id403, passphrase: "ua-pass-12345", paths: paths, onPhase: { _ in })
            XCTFail("expected failure after bounded reclaim")
        } catch {}
        XCTAssertLessThanOrEqual(server.claimRequestCount - claimsBefore, 2)
        server.force403OnPayloadCount = 0

        // Idle timeout & hard deadline via controllable clock: advance past hard deadline and request again to confirm grace ended.
        var clock = Date()
        server.now = { clock }
        let idIdle = "IdleTimeoutLink12345"
        server.seedActiveLink(linkID: idIdle, payload: data, expiresAt: clock.addingTimeInterval(7 * 86400))
        _ = try await client.downloadAndVerify(linkID: idIdle, passphrase: "ua-pass-12345", paths: paths, onPhase: { _ in })
        clock = clock.addingTimeInterval(3700)
        // Request again from another device after advancing past hard deadline -> confirms grace period ended (410).
        let otherRoot = URL(fileURLWithPath: "/tmp").appendingPathComponent("cch-idle-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: otherRoot) }
        let otherPaths = CCHPaths(root: otherRoot)
        try AccountStore(paths: otherPaths).prepareDirectories()
        do {
            _ = try await client.downloadAndVerify(linkID: idIdle, passphrase: "ua-pass-12345", paths: otherPaths, onPhase: { _ in })
            XCTFail("expected 410 after grace period expired")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .linkExpiredOrUsed)
        }

        // Check EVERY observed request's full header set & fixed User-Agent.
        let allowedHeaderKeys: Set<String> = [
            "host", "user-agent", "accept", "accept-encoding", "accept-language",
            "connection", "content-type", "content-length", "authorization",
            "range", "if-range", "content-md5", "cache-control", "pragma",
        ]
        XCTAssertFalse(server.observedRequests.isEmpty)
        for req in server.observedRequests {
            XCTAssertEqual(req.headers["user-agent"], "cchouse", "unexpected User-Agent on \(req.method) \(req.path)")
            for key in req.headers.keys {
                XCTAssertTrue(allowedHeaderKeys.contains(key), "disallowed header '\(key)' on \(req.method) \(req.path)")
            }
        }

        // P2-4: Cancellation returns CancellationError, never downloadInterrupted.
        let idCancel = "CancelLink1234567890"
        server.seedActiveLink(linkID: idCancel, payload: data)
        let payloadRequested = DispatchSemaphore(value: 0)
        var answerPayload: (() -> Void)?
        server.payloadHook = { answer in
            answerPayload = answer
            payloadRequested.signal()
        }
        let task = Task {
            try await client.downloadAndVerify(linkID: idCancel, passphrase: "ua-pass-12345", paths: paths, onPhase: { _ in })
        }
        XCTAssertEqual(payloadRequested.wait(timeout: .now() + 5), .success)
        task.cancel()
        // Answer only after the cancel: a client that ignores it completes the download and fails here.
        answerPayload?()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        server.payloadHook = nil

        // P2-3: Disk full hook preserves breakpoint and reports .diskFull.
        let idDisk = "DiskFullLink12345678"
        server.seedActiveLink(linkID: idDisk, payload: data)
        client.simulateDiskFullForTesting = true
        do {
            _ = try await client.downloadAndVerify(linkID: idDisk, passphrase: "ua-pass-12345", paths: paths, onPhase: { _ in })
            XCTFail("expected diskFull")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .diskFull)
        }
        client.simulateDiskFullForTesting = false
    }

    func testExportToLinkProgressIsMonotonic() {
        // P1-9: Packing/encrypting maps to 0...0.50, uploading maps to 0.50...1.00, never goes backwards.
        let stages: [AccountBackupCoordinator.ExportProgress] = [
            .init(stage: .preparingVM, isLinkExport: true),
            .init(stage: .quiescingBrowser, isLinkExport: true),
            .init(stage: .extractingState, isLinkExport: true),
            .init(stage: .resumingBrowser, isLinkExport: true),
            .init(stage: .stoppingTempVM, isLinkExport: true),
            .init(stage: .encrypting(completedBytes: 50, totalBytes: 100), isLinkExport: true),
            .init(stage: .encrypting(completedBytes: 100, totalBytes: 100), isLinkExport: true),
            .init(stage: .uploading(completedBytes: 0, totalBytes: 100), isLinkExport: true),
            .init(stage: .uploading(completedBytes: 50, totalBytes: 100), isLinkExport: true),
            .init(stage: .uploading(completedBytes: 100, totalBytes: 100), isLinkExport: true),
        ]
        var prev = -1.0
        for s in stages {
            XCTAssertGreaterThanOrEqual(s.fraction, prev, "progress went backwards at \(s.stage)")
            prev = s.fraction
        }
        XCTAssertEqual(stages.last?.fraction, 1.0)
    }

    @MainActor
    func testRestoreFlowPreservesManualInputAndMapsPickedFilenameToFullURL() throws {
        // P1-8: Typing manually keeps verbatim text; picking a file displays filename and maps back to full URL.
        let model = try AppModel(paths: paths, secrets: nil)
        defer { model.shutdownControl() }
        let flow = RestoreFlow(model: model)

        // Manual typed path is preserved verbatim.
        flow.setSourceInput("/tmp/custom-dir/my-backup.cchbackup")
        XCTAssertEqual(flow.sourceInput, "/tmp/custom-dir/my-backup.cchbackup")
        XCTAssertNil(flow.selectedURL)

        // Picked file shows only filename while retaining full URL.
        let picked = URL(fileURLWithPath: "/tmp/some-folder/work-20261212.cchbackup")
        flow.selectedURL = picked
        XCTAssertEqual(flow.sourceInput, "work-20261212.cchbackup")
        XCTAssertEqual(flow.selectedURL, picked)

        // Editing text after picking clears selectedURL and keeps manual text verbatim.
        flow.setSourceInput("https://cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv")
        XCTAssertEqual(flow.sourceInput, "https://cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv")
        XCTAssertNil(flow.selectedURL)
    }

    // MARK: - Final Review Targeted Regression Tests (4 P1s)

    func testCompleteReplay503Then410ClearsPendingAnd503Then503KeepsPending() async throws {
        // P1-1: 503 -> automatic replay gets 410 upload_expired -> pending MUST be cleared, prior active kept, next upload succeeds.
        let client = makeClient()
        let id = AccountID("work")!
        let acc = AccountConfig(id: id, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH-R1")
        try store.save(acc)
        let data = try makeBackupData(payloadSize: 1024)
        let file = tmpRoot.appendingPathComponent("replay.cchbackup")
        try data.write(to: file)

        // Seed an initial active link.
        let initial = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })

        // First complete -> 503, automatic replay -> 410 upload_expired.
        server.completeStatusQueue = [(503, "service_unavailable"), (410, "upload_expired")]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        let recAfter410 = store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)
        XCTAssertNil(recAfter410?.activationPending)
        XCTAssertEqual(recAfter410?.active?.linkID, initial.linkID)

        // Next upload succeeds cleanly without being blocked.
        let nextReceipt = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
        XCTAssertNotEqual(nextReceipt.linkID, initial.linkID)

        // 503 -> automatic replay -> 503: pending MUST stay intact.
        server.completeStatusQueue = [(503, "service_unavailable"), (503, "service_unavailable")]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected activationUnconfirmed")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .activationUnconfirmed)
        }
        XCTAssertNotNil(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)?.activationPending)
    }

    func test416ResetsPartToZeroAndMissingAcceptRangesPreservesBreakpoint() async throws {
        // P1-2: Two consecutive 416s -> second request starts from bytes=0-; missing Accept-Ranges preserves breakpoint length.
        let client = makeClient()
        let big = try makeBackupData(payloadSize: 2_600_000, passphrase: "p15-416-pass-1")
        let linkID = "Link416AndAR12345678"
        server.seedActiveLink(linkID: linkID, payload: big)

        // Establish deterministic non-zero breakpoint (1,114,144 bytes) via initial probe.
        do { _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "wrong-pass", paths: paths, onPhase: { _ in }) } catch {}
        let dlStore = BackupLinkDownloadStore(paths: paths)
        let savedLen = dlStore.fileSize(at: dlStore.partURL(for: linkID)) ?? 0
        XCTAssertEqual(savedLen, UInt64(BackupContainer.defaultProbeByteCount))

        // Missing Accept-Ranges -> preserves breakpoint length unchanged, reports downloadInterrupted.
        server.forceMissingAcceptRanges = true
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "p15-416-pass-1", paths: paths, onPhase: { _ in })
            XCTFail("expected downloadInterrupted")
        } catch let err as BackupLinkError {
            if case .downloadInterrupted(let r, _) = err { XCTAssertEqual(r, savedLen) }
            else { XCTFail("unexpected error: \(err)") }
        }
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: linkID)), savedLen)

        // Two consecutive 416s -> first resets .part to 0, second request MUST ask for bytes=0-... (not bytes=savedLen-).
        server.payloadStatusQueue = [416, 416]
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "p15-416-pass-1", paths: paths, onPhase: { _ in })
            XCTFail("expected downloadInterrupted on first 416")
        } catch let err as BackupLinkError {
            if case .downloadInterrupted(let r, _) = err { XCTAssertEqual(r, 0) }
            else { XCTFail("expected downloadInterrupted(0), got \(err)") }
        }
        XCTAssertEqual(dlStore.fileSize(at: dlStore.partURL(for: linkID)), 0)

        let reqsBeforeSecond = server.observedRequests.count
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "p15-416-pass-1", paths: paths, onPhase: { _ in })
            XCTFail("expected downloadInterrupted on second 416")
        } catch let err as BackupLinkError {
            if case .downloadInterrupted(let r, _) = err { XCTAssertEqual(r, 0) }
            else { XCTFail("expected downloadInterrupted(0), got \(err)") }
        }
        let secondRange = server.observedRequests.dropFirst(reqsBeforeSecond).first(where: { $0.path.hasSuffix("/payload") })?.headers["range"]
        XCTAssertTrue(secondRange?.hasPrefix("bytes=0-") == true, "expected second request from bytes=0-, got \(secondRange ?? "nil")")
    }

    func testUnreadableLinkSecretBlocksUploadWithZeroNetworkRequestsAndKeepsFileIntact() async throws {
        // P1-A: Secret file unreadable (0000) while parent dir is writable -> zero network requests, file untouched.
        let client = makeClient()
        let id = AccountID("work")!
        let acc = AccountConfig(id: id, displayName: "Work", macAddress: "02:11:22:33:44:55",
                                cpus: 2, memoryMiB: 2048, network: .offline, proxy: nil, machineIdB64: "MACH-UNREAD")
        try store.save(acc)
        let rec = BackupLinkRecord(
            accountMachineIDB64: acc.machineIdB64,
            active: .init(linkID: "KeepMeIntact12345678", url: "https://cchouse.app/b/KeepMeIntact12345678",
                          revokeToken: "rev_keep", createdAt: Date(), expiresAt: Date().addingTimeInterval(3600)),
            activationPending: nil
        )
        try store.saveBackupLinkRecord(rec, for: id)
        let secretURL = paths.backupLinkSecret(id)
        let originalBytes = try Data(contentsOf: secretURL)

        chmod(secretURL.path, 0o000)
        defer { chmod(secretURL.path, 0o600) }

        let backup = try makeBackupData(payloadSize: 1024)
        let file = tmpRoot.appendingPathComponent("blocked.cchbackup")
        try backup.write(to: file)
        let reqsBefore = server.observedRequests.count

        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected upload blocked when secret file unreadable")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        XCTAssertEqual(server.observedRequests.count, reqsBefore, "must make zero network requests when secret unreadable")

        chmod(secretURL.path, 0o600)
        XCTAssertEqual(try Data(contentsOf: secretURL), originalBytes, "original secret file must remain byte-for-byte intact")
    }

    func testCorruptRetryWithWrongPasswordStopsUnderProbeLimitAndNeverEntersDownloading() async throws {
        // P1-B: After corrupt detection, entering wrong password stops at <= 1,114,144 bytes,
        // reports wrongPassword, and NEVER emits .downloading phase (so UI never shows "密码正确").
        let client = makeClient()
        let big = try makeBackupData(payloadSize: 2_600_000, passphrase: "corrupt-real-pass")
        let linkID = "CorruptWrongPw123456"
        server.seedActiveLink(linkID: linkID, payload: big)
        server.corruptDownloadedPayload = true

        // First attempt hits corrupt on full SHA-256 check -> sets corrupt=true and truncates .part to 0.
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "corrupt-real-pass", paths: paths, onPhase: { _ in })
            XCTFail("expected corruptDownloadRetryable")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .corruptDownloadRetryable)
        }

        // Now fix payload on server, but user retries with WRONG password.
        server.corruptDownloadedPayload = false
        let bytesBefore = server.totalPayloadBytesSent
        final class PhaseRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _sawDownloading = false
            func markDownloading() { lock.withLock { _sawDownloading = true } }
            var sawDownloading: Bool { lock.withLock { _sawDownloading } }
        }
        let recorder = PhaseRecorder()
        do {
            _ = try await client.downloadAndVerify(linkID: linkID, passphrase: "wrong-after-corrupt", paths: paths) { phase in
                if case .downloading = phase {
                    recorder.markDownloading()
                }
            }
            XCTFail("expected wrongPassword")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .wrongPassword)
        }
        let bytesDownloaded = server.totalPayloadBytesSent - bytesBefore
        XCTAssertLessThanOrEqual(bytesDownloaded, BackupContainer.defaultProbeByteCount)
        XCTAssertFalse(recorder.sawDownloading, "must never enter .downloading phase on wrong password")
    }

    // MARK: - Chunked Upload & Backup Subdomain Contract Tests

    private func makeTestAccount(rawID: String, machineID: String) throws -> (AccountID, AccountConfig) {
        let id = AccountID(rawID)!
        let acc = AccountConfig(
            id: id,
            displayName: rawID,
            macAddress: "02:11:22:33:44:55",
            cpus: 2,
            memoryMiB: 2048,
            network: .offline,
            proxy: nil,
            machineIdB64: machineID
        )
        try store.save(acc)
        return (id, acc)
    }

    private func makeRandomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    func testProductionBaseURLUsesBackupSubdomainWhileShareLinkStaysApex() {
        XCTAssertEqual(BackupLinkClient.productionBaseURL.absoluteString, "https://backup.cchouse.app")
        XCTAssertEqual(BackupLinkClient.productionBaseURL.host, "backup.cchouse.app")
        XCTAssertEqual(BackupLinkClient.productionBaseURL.scheme, "https")
        XCTAssertEqual(BackupLinkURL.productionHost, "cchouse.app")

        // Share link must stay https://cchouse.app/b/<id> and reject backup.cchouse.app/b/<id>.
        XCTAssertEqual(
            BackupLinkURL.parse("https://cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv")?.canonicalURL,
            "https://cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv"
        )
        XCTAssertNil(BackupLinkURL.parse("https://backup.cchouse.app/b/AbCdEfGhIjKlMnOpQrStUv"))
    }

    func testCreateUploadRejectsMissingOrOutOfRangeUploadChunkSize() async throws {
        let (id, acc) = try makeTestAccount(rawID: "chunksize1", machineID: "MACH-CS1")
        let file = tmpRoot.appendingPathComponent("chunk-size-check.cchbackup")
        try makeRandomBytes(16_384).write(to: file)
        let client = makeClient()

        for badSize in [nil, UInt64(512 * 1024), UInt64(64 * 1024 * 1024 + 1)] as [UInt64?] {
            server.uploadChunkSize = badSize
            do {
                _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
                XCTFail("expected protocol_violation for upload_chunk_size=\(String(describing: badSize))")
            } catch let err as BackupLinkError {
                XCTAssertEqual(err, .serviceUnavailable(category: "protocol_violation"))
            }
        }
    }

    func testChunkedUploadMultiChunkSuccessAndMonotonicProgress() async throws {
        let (id, acc) = try makeTestAccount(rawID: "multichunk1", machineID: "MACH-MC1")
        let uploadDir = tmpRoot.appendingPathComponent("up-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = uploadDir.appendingPathComponent("archive.cchbackup")
        let data = makeRandomBytes(2_600_000)
        try data.write(to: file)

        server.uploadChunkSize = 1_048_576 // 1 MiB -> 3 chunks
        server.uploadReturn204OnEvenChunks = true // verify both 200 {"uploaded_bytes": N} and 204
        let client = makeClient()

        final class ProgressTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [(UInt64, UInt64)] = []
            func append(_ done: UInt64, _ total: UInt64) { lock.withLock { values.append((done, total)) } }
            var snapshot: [(UInt64, UInt64)] { lock.withLock { values } }
        }
        let tracker = ProgressTracker()
        let receipt = try await client.uploadAndActivate(
            fileURL: file,
            accountID: id,
            accountMachineIDB64: acc.machineIdB64,
            store: store,
            onProgress: { done, total in tracker.append(done, total) }
        )

        let putReqs = server.observedRequests.filter { $0.method == "PUT" && $0.path.hasPrefix("/upload/") }
        XCTAssertEqual(putReqs.count, 3)
        XCTAssertEqual(putReqs[0].headers["content-range"], "bytes 0-1048575/\(data.count)")
        XCTAssertEqual(putReqs[1].headers["content-range"], "bytes 1048576-2097151/\(data.count)")
        XCTAssertEqual(putReqs[2].headers["content-range"], "bytes 2097152-\(data.count - 1)/\(data.count)")
        XCTAssertEqual(server.links[receipt.linkID]?.payload, data)

        // Progress must be monotonic in 50%..100% and end at 100%.
        let pts = tracker.snapshot
        XCTAssertFalse(pts.isEmpty)
        var lastFraction = 0.50
        for (done, total) in pts {
            let f = AccountBackupCoordinator.ExportProgress(stage: .uploading(completedBytes: done, totalBytes: total), isLinkExport: true).fraction
            XCTAssertGreaterThanOrEqual(f, lastFraction)
            XCTAssertLessThanOrEqual(f, 1.0)
            lastFraction = f
        }
        XCTAssertEqual(lastFraction, 1.0, accuracy: 0.0001)
        // Upload state file must be cleared after completion.
        XCTAssertFalse(FileManager.default.fileExists(atPath: uploadDir.appendingPathComponent("upload-state.json").path))
    }

    func testChunkedUploadBreakpointResumeOn503And524HalvingDownTo1MiB() async throws {
        let (id, acc) = try makeTestAccount(rawID: "halving524", machineID: "MACH-524")
        let uploadDir = tmpRoot.appendingPathComponent("up-524-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = uploadDir.appendingPathComponent("archive.cchbackup")
        // > 4 MiB so initial 4 MiB chunk halves 4 MiB -> 2 MiB -> 1 MiB.
        let data = makeRandomBytes(4_300_000)
        try data.write(to: file)

        server.uploadChunkSize = 4 * 1_048_576 // 4 MiB
        // 1st PUT (4 MiB) -> 524, client GETs breakpoint (0) and halves to 2 MiB.
        // 2nd PUT (2 MiB) -> 503 with Retry-After, client GETs breakpoint (0) and halves to 1 MiB.
        // 3rd PUT (1 MiB) -> succeeds! Subsequent 1 MiB chunks succeed!
        server.putUploadActions = [
            (status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false),
            (status: 503, code: "service_unavailable", uploadedBytes: nil, retryAfter: 1, location: nil, advanceChunk: false),
        ]
        let client = makeClient()
        client.uploadRetryDelayNanosecondsForTesting = 1_000_000 // 1 ms

        let receipt = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
        XCTAssertEqual(server.links[receipt.linkID]?.payload, data)

        let putSizes = server.observedRequests.filter { $0.method == "PUT" && $0.path.hasPrefix("/upload/") }.map(\.bodyLength)
        XCTAssertGreaterThanOrEqual(putSizes.count, 5)
        XCTAssertEqual(putSizes[0], 4 * 1_048_576)
        XCTAssertEqual(putSizes[1], 2 * 1_048_576)
        XCTAssertEqual(putSizes[2], 1 * 1_048_576)
        let getCount = server.observedRequests.filter { $0.method == "GET" && $0.path.hasPrefix("/upload/") }.count
        XCTAssertGreaterThanOrEqual(getCount, 2)

        // Now verify: if 1 MiB ALSO fails with 524, upload fails with .uploadInterrupted.
        server.observedRequests.removeAll()
        server.putUploadActions = [
            (status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false), // 4 MiB fails
            (status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false), // 2 MiB fails
            (status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false), // 1 MiB fails -> stop
        ]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted when 1 MiB chunk fails")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
    }

    func testChunkedUploadThree409VariantsOffsetMismatchInProgressAndConflict() async throws {
        let (id, acc) = try makeTestAccount(rawID: "three409", machineID: "MACH-409")
        let uploadDir = tmpRoot.appendingPathComponent("up-409-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = uploadDir.appendingPathComponent("archive.cchbackup")
        let data = makeRandomBytes(2_300_000)
        try data.write(to: file)

        server.uploadChunkSize = 1_048_576 // 1 MiB
        let client = makeClient()
        client.uploadRetryDelayNanosecondsForTesting = 1_000_000

        // Case 1 & 2: First PUT receives 409 upload_offset_mismatch (server already stored chunk 0 -> uploaded_bytes = 1 MiB),
        // second PUT receives 409 upload_in_progress -> backoff + GET breakpoint -> resume and succeed!
        server.putUploadActions = [
            (status: 409, code: "upload_offset_mismatch", uploadedBytes: 1_048_576, retryAfter: nil, location: nil, advanceChunk: true),
            (status: 409, code: "upload_in_progress", uploadedBytes: nil, retryAfter: 1, location: nil, advanceChunk: false),
        ]
        let receipt = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
        XCTAssertEqual(server.links[receipt.linkID]?.payload, data)
        XCTAssertTrue(server.observedRequests.contains(where: { $0.method == "GET" && $0.path.hasPrefix("/upload/") }))

        // Case 3: 409 upload_conflict -> stop, send DELETE with this session's revoke_token, clear upload-state.json, throw uploadInterrupted.
        server.observedRequests.removeAll()
        server.putUploadActions = [
            (status: 409, code: "upload_conflict", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false),
        ]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted on upload_conflict")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        let deleteReqs = server.observedRequests.filter { $0.method == "DELETE" && $0.path.hasPrefix("/api/v1/backup-links/") }
        XCTAssertEqual(deleteReqs.count, 1, "upload_conflict must DELETE unactivated link with session revoke_token")
        XCTAssertFalse(FileManager.default.fileExists(atPath: uploadDir.appendingPathComponent("upload-state.json").path))
        // Previous active link must remain intact.
        XCTAssertEqual(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)?.active?.linkID, receipt.linkID)
    }

    func testChunkedUploadGetBreakpoint403And410ClearState3xxFailsAnd5xxPreservesState() async throws {
        let (id, acc) = try makeTestAccount(rawID: "getbp1", machineID: "MACH-GBP")
        let uploadDir = tmpRoot.appendingPathComponent("up-get-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = uploadDir.appendingPathComponent("archive.cchbackup")
        let data = makeRandomBytes(1_200_000)
        try data.write(to: file)

        server.uploadChunkSize = 1_048_576
        let client = makeClient()
        client.uploadRetryDelayNanosecondsForTesting = 1_000_000

        // Seed an active link first so we verify 403/410 leave active untouched.
        let initialReceipt = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })

        // GET returns 403 and 410 after PUT 524 -> clears upload-state.json, throws .uploadInterrupted, keeps active.
        for status in [403, 410] {
            server.putUploadActions = [(status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false)]
            server.getUploadActions = [(status: status, code: status == 403 ? "invalid_revoke_token" : "upload_expired", location: nil)]
            do {
                _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
                XCTFail("expected uploadInterrupted on GET \(status)")
            } catch let err as BackupLinkError {
                XCTAssertEqual(err, .uploadInterrupted)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: uploadDir.appendingPathComponent("upload-state.json").path))
            XCTAssertEqual(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)?.active?.linkID, initialReceipt.linkID)
        }

        // GET returns 5xx repeatedly after PUT 524 -> final failure sends DELETE, leaves no upload-state.json, keeps active.
        server.observedRequests.removeAll()
        server.putUploadActions = [(status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false)]
        server.getUploadActions = [
            (status: 503, code: "service_unavailable", location: nil),
            (status: 503, code: "service_unavailable", location: nil),
            (status: 503, code: "service_unavailable", location: nil),
        ]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted on GET 503")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: uploadDir.appendingPathComponent("upload-state.json").path))
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" && $0.path.hasPrefix("/api/v1/backup-links/") }.count, 1)
        XCTAssertEqual(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)?.active?.linkID, initialReceipt.linkID)
    }

    func testChunkedUploadRejects3xxRedirectOnPutAndGet() async throws {
        let (id, acc) = try makeTestAccount(rawID: "redirchunk", machineID: "MACH-RC")
        let file = tmpRoot.appendingPathComponent("redirect-chunk.cchbackup")
        try makeRandomBytes(16_384).write(to: file)

        server.uploadChunkSize = 1_048_576
        let client = makeClient()
        client.uploadRetryDelayNanosecondsForTesting = 1_000_000

        // PUT 302 -> fail immediately with redirect_rejected, do not follow.
        server.putUploadActions = [(status: 302, code: nil, uploadedBytes: nil, retryAfter: nil, location: "https://example.invalid/evil", advanceChunk: false)]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected redirect_rejected on PUT 302")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .serviceUnavailable(category: "redirect_rejected"))
        }

        // PUT 524 -> GET 302 -> fail immediately with redirect_rejected, do not follow.
        server.putUploadActions = [(status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false)]
        server.getUploadActions = [(status: 302, code: nil, location: "https://example.invalid/evil")]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected redirect_rejected on GET 302")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .serviceUnavailable(category: "redirect_rejected"))
        }
    }

    func testCompleteUpload403InvalidRevokeTokenClearsPendingAndPreservesActive() async throws {
        let (id, acc) = try makeTestAccount(rawID: "replaces403", machineID: "MACH-R403")
        let file = tmpRoot.appendingPathComponent("replaces-403.cchbackup")
        try makeRandomBytes(16_384).write(to: file)
        let client = makeClient()

        // Seed an active link in store with a mismatched revoke_token so /complete gets 403 invalid_revoke_token.
        let seededActive = BackupLinkRecord.ActiveLink(
            linkID: "SeededActive12345678",
            url: "https://cchouse.app/b/SeededActive12345678",
            revokeToken: "rev_stale_mismatched_token",
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(86400)
        )
        try store.saveBackupLinkRecord(
            BackupLinkRecord(accountMachineIDB64: acc.machineIdB64, active: seededActive, activationPending: nil),
            for: id
        )

        server.requireValidReplacesToken = true
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted on 403 invalid_revoke_token")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }

        let after = store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)
        XCTAssertNil(after?.activationPending, "403 invalid_revoke_token must clear activation_pending")
        XCTAssertEqual(after?.active?.linkID, seededActive.linkID, "403 invalid_revoke_token must preserve prior active")
    }

    // MARK: - Review Round 1 P1 Fixes (P1-1, P1-2, P1-3, P1-4)

    func testChunkedUploadRejectsRegressingOutOfBoundsAndMismatchedPutUploadedBytes() async throws {
        let (id, acc) = try makeTestAccount(rawID: "p11bounds", machineID: "MACH-P11")
        let file = tmpRoot.appendingPathComponent("p11-bounds.cchbackup")
        let data = makeRandomBytes(2_300_000)
        try data.write(to: file)
        let total = UInt64(data.count)

        server.uploadChunkSize = 1_048_576
        let client = makeClient()
        client.uploadRetryDelayNanosecondsForTesting = 1_000_000

        // Case 1: GET returns regressing value (< 1 MiB after chunk 0 succeeded).
        server.observedRequests.removeAll()
        server.putUploadActions = [
            (status: 200, code: nil, uploadedBytes: 1_048_576, retryAfter: nil, location: nil, advanceChunk: true),
            (status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false),
        ]
        server.getUploadOverrideUploadedBytes = [512_000]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted on GET regressing uploaded_bytes")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)
        XCTAssertEqual(server.observedRequests.filter { $0.path.hasSuffix("/complete") }.count, 0)

        // Case 2: GET returns out-of-bounds value (> fileSize).
        server.observedRequests.removeAll()
        server.putUploadActions = [
            (status: 524, code: "service_unavailable", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false),
        ]
        server.getUploadOverrideUploadedBytes = [total + 1]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted on GET out-of-bounds uploaded_bytes")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)

        // Case 3: 409 upload_offset_mismatch returns regressing value (< 1 MiB).
        server.observedRequests.removeAll()
        server.putUploadActions = [
            (status: 200, code: nil, uploadedBytes: 1_048_576, retryAfter: nil, location: nil, advanceChunk: true),
            (status: 409, code: "upload_offset_mismatch", uploadedBytes: 100, retryAfter: nil, location: nil, advanceChunk: false),
        ]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted on 409 regressing uploaded_bytes")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)

        // Case 4: 409 upload_offset_mismatch returns out-of-bounds value (> fileSize).
        server.observedRequests.removeAll()
        server.putUploadActions = [
            (status: 409, code: "upload_offset_mismatch", uploadedBytes: total + 10, retryAfter: nil, location: nil, advanceChunk: false),
        ]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted on 409 out-of-bounds uploaded_bytes")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)

        // Case 5: PUT 200 returns uploaded_bytes != end + 1 (e.g. end + 2 or end).
        for badPutOffset in [UInt64(1_048_575), UInt64(1_048_577)] {
            server.observedRequests.removeAll()
            server.putUploadActions = [
                (status: 200, code: nil, uploadedBytes: badPutOffset, retryAfter: nil, location: nil, advanceChunk: false),
            ]
            do {
                _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
                XCTFail("expected uploadInterrupted on PUT 200 mismatch \(badPutOffset)")
            } catch let err as BackupLinkError {
                XCTAssertEqual(err, .uploadInterrupted)
            }
            XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)
            XCTAssertEqual(server.observedRequests.filter { $0.path.hasSuffix("/complete") }.count, 0)
        }
    }

    func testChunkedUploadAbortsBeforeCompleteWhenSourceFileContentChangesSameSize() async throws {
        let (id, acc) = try makeTestAccount(rawID: "p12tamper", machineID: "MACH-P12")
        let file = tmpRoot.appendingPathComponent("p12-tamper.cchbackup")
        let data = makeRandomBytes(2_200_000)
        try data.write(to: file)

        server.uploadChunkSize = 1_048_576
        // Mutate byte 0 in place (same file size!) when chunk 1 arrives.
        server.putUploadHook = { callIdx in
            guard callIdx == 1 else { return }
            let fd = Darwin.open(file.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var byte: UInt8 = data[0] ^ 0xFF
            _ = Darwin.pwrite(fd, &byte, 1, 0)
        }
        let client = makeClient()
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted when source file is modified mid-upload")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        XCTAssertEqual(server.observedRequests.filter { $0.path.hasSuffix("/complete") }.count, 0, "must abort before /complete")
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1, "must DELETE unactivated link")
    }

    func testChunkedUploadStopsAtDeadlineOrBudgetUnderFakeProgress524() async throws {
        let (id, acc) = try makeTestAccount(rawID: "p14budget", machineID: "MACH-P14")
        let file = tmpRoot.appendingPathComponent("p14-budget.cchbackup")
        let data = makeRandomBytes(2_200_000)
        try data.write(to: file)

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ d: Date) { self.current = d }
            var now: Date { lock.withLock { current } }
            func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
        }

        // Part A: Fake +1 byte progress + 524 on every PUT -> terminates at failure budget (64) and sends DELETE.
        let clockA = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        server.now = { clockA.now }
        server.uploadExpiresInSeconds = 3600
        server.uploadChunkSize = 1_048_576
        server.fakeProgressPlusOneOn524 = true

        let client = makeClient()
        client.uploadRetryDelayNanosecondsForTesting = 100_000 // 0.1 ms
        client.nowForTesting = { clockA.now }

        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted at failure budget")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        let putCountA = server.observedRequests.filter { $0.method == "PUT" && $0.path.hasPrefix("/upload/") }.count
        XCTAssertLessThanOrEqual(putCountA, BackupLinkClient.maxUploadFailureBudget)
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)

        // Part B: Controllable clock reaches upload_expires_at on 3rd PUT -> stops immediately at deadline without real wait.
        server.observedRequests.removeAll()
        let clockB = ClockBox(Date(timeIntervalSince1970: 1_800_010_000))
        server.now = { clockB.now }
        server.uploadExpiresInSeconds = 60
        client.nowForTesting = { clockB.now }
        var hooksSeen = 0
        server.putUploadHook = { _ in
            hooksSeen += 1
            if hooksSeen >= 3 {
                clockB.advance(by: 120) // jump past upload_expires_at
            }
        }
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected uploadInterrupted at upload_expires_at deadline")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }
        let putCountB = server.observedRequests.filter { $0.method == "PUT" && $0.path.hasPrefix("/upload/") }.count
        XCTAssertLessThanOrEqual(putCountB, 4, "must stop promptly once clock passes upload_expires_at")
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)
    }

    @MainActor
    func testExportAccountToLinkFinalFailureCleansStagingDirAndSendsDelete() async throws {
        @MainActor
        final class MinimalLinkExportHost: BackupAccountHost {
            let id: AccountID
            var config: AccountConfig
            var vmState: AccountRuntime.VMState = .running
            var lifecycleRefusal: String? { currentPermit?.kind.status }
            private var currentPermit: AccountTxn.Permit?
            private var currentShare: URL?

            init(config: AccountConfig) {
                self.id = config.id
                self.config = config
            }

            func beginOperation(_ kind: AccountTxn.Kind) -> AccountTxn.Permit? {
                guard currentPermit == nil else { return nil }
                let p = AccountTxn.Permit(account: id, kind: kind)
                currentPermit = p
                return p
            }
            func finishOperation(_ permit: AccountTxn.Permit) {
                if currentPermit == permit { currentPermit = nil }
            }
            func registerOperationCancel(_ cancel: (() -> Void)?) {}
            func refreshRestoreMarkers() {}
            func ensureRunningForBackup(owner: AccountTxn.Permit, bootNetworkOverride: NetworkMode?, bootText: String?) async throws { vmState = .running }
            func stopForBackup(owner: AccountTxn.Permit) async { vmState = .stopped }
            func ensureGuestBuild() async throws -> String? { "testbuild" }
            func attachTransferShare(_ dir: URL?, readOnly: Bool) async throws { currentShare = dir }
            func provePluginsQuiescentForExport(owner: AccountTxn.Permit) async throws {}
            func freezeDesktopForExport(owner: AccountTxn.Permit) async throws {}
            func revalidateDesktopForExport(owner: AccountTxn.Permit) async throws {}
            func releaseDesktopForExport(owner: AccountTxn.Permit) async throws {}
            func chromiumPause(ttlSecs: Int) async throws -> ChromiumPauseLease {
                ChromiumPauseLease(token: "lease-test", chromiumVersion: "156.0.8078.114-1~deb13u1", chromiumMajor: 156)
            }
            func chromiumResume(leaseToken: String) async throws {}
            func execGuest(_ cmd: [String], timeout: TimeInterval) async throws -> Int32 {
                if let share = currentShare {
                    let payload = Data("claude-state".utf8)
                    let claude = share.appendingPathComponent(LogicalStateScripts.claudeArchiveName)
                    try payload.write(to: claude)
                    let sha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
                    let manifest = "\(payload.count) \(sha)\n-\n"
                    try Data(manifest.utf8).write(to: share.appendingPathComponent(LogicalStateScripts.archiveManifestName))
                }
                return 0
            }
        }

        let (_, acc) = try makeTestAccount(rawID: "p13stage", machineID: "MACH-P13")
        let host = MinimalLinkExportHost(config: acc)
        let client = makeClient()
        client.uploadRetryDelayNanosecondsForTesting = 1_000_000
        server.uploadChunkSize = 1_048_576
        server.putUploadActions = [
            (status: 409, code: "upload_conflict", uploadedBytes: nil, retryAfter: nil, location: nil, advanceChunk: false),
        ]

        do {
            _ = try await AccountBackupCoordinator.exportAccountToLink(
                host: host,
                store: store,
                passphrase: "export-staging-pass",
                includeProxySecret: false,
                client: client,
                appVersion: "0.1.27",
                expectedGuestBuild: "testbuild"
            )
            XCTFail("expected uploadInterrupted")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .uploadInterrupted)
        }

        // Verify no backup-link-up-* staging directory remains under runDir.
        let runEntries = (try? FileManager.default.contentsOfDirectory(atPath: paths.runDir.path)) ?? []
        XCTAssertTrue(runEntries.filter { $0.hasPrefix("backup-link-up-") }.isEmpty, "staging dir must be deleted after final failure")
        // Verify exactly one DELETE was sent with the session's revoke_token.
        let deletes = server.observedRequests.filter { $0.method == "DELETE" && $0.path.hasPrefix("/api/v1/backup-links/") }
        XCTAssertEqual(deletes.count, 1)
    }

    // MARK: - Review Round 2 P1 & P2 Fixes (Unified Pre-Complete & Post-Complete DELETE)

    func testChunkedUploadCancelDuringPutAndBackoffSendsDeleteAndLeavesNoPending() async throws {
        let (id, acc) = try makeTestAccount(rawID: "r2cancel1", machineID: "MACH-R2C1")
        let file = tmpRoot.appendingPathComponent("r2-cancel.cchbackup")
        try makeRandomBytes(1_200_000).write(to: file)
        server.uploadChunkSize = 1_048_576

        // Case 1: Cancel while PUT is in flight.
        server.observedRequests.removeAll()
        server.delayPutMs = 400
        let putStarted = DispatchSemaphore(value: 0)
        server.putUploadHook = { _ in putStarted.signal() }
        let client1 = makeClient()
        let task1 = Task {
            try await client1.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
        }
        XCTAssertEqual(putStarted.wait(timeout: .now() + 5), .success)
        task1.cancel()
        do {
            _ = try await task1.value
            XCTFail("expected CancellationError during PUT")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1, "cancel during PUT must send DELETE")
        XCTAssertEqual(server.observedRequests.filter { $0.path.hasSuffix("/complete") }.count, 0)
        XCTAssertNil(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)?.activationPending)

        // Case 2: Cancel while sleeping in retry backoff (503 + Retry-After).
        server.observedRequests.removeAll()
        server.delayPutMs = 0
        server.putUploadHook = nil
        server.putUploadActions = [
            (status: 503, code: "service_unavailable", uploadedBytes: nil, retryAfter: 10, location: nil, advanceChunk: false),
        ]
        let put503Seen = DispatchSemaphore(value: 0)
        server.putUploadHook = { _ in put503Seen.signal() }
        let client2 = makeClient()
        let task2 = Task {
            try await client2.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
        }
        XCTAssertEqual(put503Seen.wait(timeout: .now() + 5), .success)
        try await Task.sleep(nanoseconds: 50_000_000) // 50ms -> inside Retry-After sleep
        task2.cancel()
        do {
            _ = try await task2.value
            XCTFail("expected CancellationError during retry backoff")
        } catch is CancellationError {
            // expected
        }
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1, "cancel during backoff must send DELETE")
        XCTAssertEqual(server.observedRequests.filter { $0.path.hasSuffix("/complete") }.count, 0)
        XCTAssertNil(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)?.activationPending)
    }

    func testChunkedUploadCancelDuringPreCompleteSHA256SendsDeleteWithoutPendingOrComplete() async throws {
        let (id, acc) = try makeTestAccount(rawID: "r2sha", machineID: "MACH-R2SHA")
        let file = tmpRoot.appendingPathComponent("r2-sha.cchbackup")
        try makeRandomBytes(2_200_000).write(to: file)
        server.uploadChunkSize = 1_048_576

        let client = makeClient()
        final class TaskHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var t: Task<BackupLinkReceipt, Error>?
            func set(_ task: Task<BackupLinkReceipt, Error>) { lock.withLock { t = task } }
            func cancel() { lock.withLock { t?.cancel() } }
        }
        let holder = TaskHolder()
        client.onBeforePreCompleteSHA256ChunkForTesting = {
            holder.cancel()
        }

        let task = Task {
            try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
        }
        holder.set(task)

        do {
            _ = try await task.value
            XCTFail("expected CancellationError during pre-complete SHA-256")
        } catch is CancellationError {
            // expected
        }
        XCTAssertNil(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)?.activationPending)
        XCTAssertEqual(server.observedRequests.filter { $0.path.hasSuffix("/complete") }.count, 0)
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)
    }

    func testCompleteDefinitive4xxSendsDeleteAndClearsPendingWhile503DoesNotDelete() async throws {
        let (id, acc) = try makeTestAccount(rawID: "r2comp", machineID: "MACH-R2C")
        let file = tmpRoot.appendingPathComponent("r2-comp.cchbackup")
        try makeRandomBytes(16_384).write(to: file)
        server.uploadChunkSize = 1_048_576
        let client = makeClient()

        // Seed an active link first.
        let activeReceipt = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })

        // Case 1 & 2: complete returns 400 checksum_mismatch and 410 upload_expired -> each sends 1 DELETE, clears pending, keeps active.
        for (status, code) in [(400, "checksum_mismatch"), (410, "upload_expired")] {
            server.observedRequests.removeAll()
            server.completeStatusQueue = [(status, code)]
            do {
                _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
                XCTFail("expected uploadInterrupted on complete \(status) \(code)")
            } catch let err as BackupLinkError {
                XCTAssertEqual(err, .uploadInterrupted)
            }
            XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1, "complete \(status) \(code) must send DELETE")
            let rec = store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)
            XCTAssertNil(rec?.activationPending)
            XCTAssertEqual(rec?.active?.linkID, activeReceipt.linkID)
        }

        // Case 3: complete returns 503 on both attempts -> 0 DELETEs sent, pending preserved.
        server.observedRequests.removeAll()
        server.completeStatusQueue = [(503, "service_unavailable"), (503, "service_unavailable")]
        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected activationUnconfirmed on complete 503")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .activationUnconfirmed)
        }
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 0, "complete 503 must NOT send DELETE")
        XCTAssertNotNil(store.loadBackupLinkRecord(for: id, expectedMachineIDB64: acc.machineIdB64)?.activationPending)
    }

    func testCreate201WithSmallerMaxSizeBytesSendsDeleteAndThrowsPayloadTooLarge() async throws {
        let (id, acc) = try makeTestAccount(rawID: "r2maxsize", machineID: "MACH-R2MS")
        let file = tmpRoot.appendingPathComponent("r2-maxsize.cchbackup")
        try makeRandomBytes(16_384).write(to: file)
        server.uploadChunkSize = 1_048_576
        server.forceCreateMaxSizeBytes = 4096
        let client = makeClient()

        do {
            _ = try await client.uploadAndActivate(fileURL: file, accountID: id, accountMachineIDB64: acc.machineIdB64, store: store, onProgress: { _, _ in })
            XCTFail("expected payloadTooLarge")
        } catch let err as BackupLinkError {
            XCTAssertEqual(err, .payloadTooLarge(actualBytes: 16_384, maxBytes: 4096))
        }
        XCTAssertEqual(server.observedRequests.filter { $0.method == "PUT" }.count, 0)
        XCTAssertEqual(server.observedRequests.filter { $0.method == "DELETE" }.count, 1)
    }
}
