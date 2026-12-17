import Foundation

/// Xray's stdout/stderr never reaches disk. Each line is reduced to one of a fixed set of
/// diagnostic categories and only that label is logged (Codex P1, rounds 1–2: Xray echoes config
/// fragments on errors, and no redactor reliably covers every JSON-escaped / URL-encoded spelling of
/// a node credential). The raw text is dropped in memory; the log contains only strings from this file.
public enum XrayDiagnostics {
    /// Persisted/exported diagnostic label for confirmed REALITY real-certificate validation failure.
    public static let realityValidationFailureLabel = "REALITY 校验失败（收到真实证书：pbk/sni/sid 不匹配或被重定向）"

    /// Failure causes, checked in order on error / warning lines; the first match wins.
    /// The supervised child runs at `info` (XrayConfig.withDiagnosticsLogging): Xray reports outbound
    /// dial / handshake failures at that level, so they are classified here instead of vanishing.
    /// Routine Info lines (dialing, detours) carry no error marker and are dropped.
    static let causes: [(needles: [String], label: String)] = [
        (["failed to parse", "failed to load config", "invalid config", "unknown field", "failed to build"], "配置被拒绝"),
        (["received real certificate", "processed invalid connection"], realityValidationFailureLabel),
        (["auth method not supported"], "代理认证方式不受支持"),
        (["authenticat", "invalid user", "unauthorized", "bad password", "auth failed", "server rejects account"], "上游认证失败"),
        (["reality", "tls", "handshake", "certificate", "x509"], "TLS/REALITY 握手失败"),
        (["connection refused", "i/o timeout", "timed out", "timeout", "no route", "network is unreachable",
          "failed to dial", "failed to open connection", "connection reset", "eof"], "连接上游失败"),
        (["dns", "lookup"], "域名解析失败"),
    ]
    static let errorMarkers = ["error", "failed", "panic", "fatal"]

    /// Every label this type can ever write (tests assert the log contains nothing else).
    public static var allLabels: Set<String> { Set(causes.map(\.label)).union(["其他错误", "警告", "已启动", "已退出"]) }
    /// Labels that describe a failure (shown in the wizard's error bar).
    public static var failureLabels: Set<String> { Set(causes.map(\.label)).union(["其他错误"]) }

    /// Failure categories representing upstream connection / DNS errors in the in-memory sliding window.
    /// Kept for categorized diagnostics export (`byCategory` / `upstreamConnectCount`); does not trigger degraded alerts.
    public static let upstreamConnectFailureLabels: Set<String> = [
        "连接上游失败",
        "域名解析失败",
    ]

    /// Failure categories representing confirmed node config, REALITY validation, or auth errors
    /// that can arm the degraded latch window. Broad `TLS/REALITY 握手失败` is intentionally excluded.
    public static let tlsOrAuthFailureLabels: Set<String> = [
        realityValidationFailureLabel,
        "上游认证失败",
        "配置被拒绝",
    ]

    /// Maps diagnostic labels for wizard error display without changing persisted or exported keys.
    public static func wizardDisplayReason(for label: String) -> String {
        label == realityValidationFailureLabel ? "REALITY 校验失败（收到真实证书）" : label
    }

    /// In-memory sliding-window snapshot of recent categorized Xray failures (labels + counts only).
    public struct RecentFailureSummary: Equatable, Sendable {
        public static let defaultWindowSeconds = 60
        public static let defaultLatchSeconds = 180
        public static let tlsOrAuthThreshold = 2

        public let windowSeconds: Int
        public let upstreamConnectCount: Int
        public let tlsOrAuthCount: Int
        public let byCategory: [String: Int]
        public let isHighFrequencyDegraded: Bool

        public static let empty = RecentFailureSummary(
            windowSeconds: defaultWindowSeconds,
            upstreamConnectCount: 0,
            tlsOrAuthCount: 0,
            byCategory: [:],
            isHighFrequencyDegraded: false
        )

        public init(windowSeconds: Int = defaultWindowSeconds,
                    upstreamConnectCount: Int,
                    tlsOrAuthCount: Int,
                    byCategory: [String: Int],
                    isHighFrequencyDegraded: Bool? = nil) {
            self.windowSeconds = windowSeconds
            self.upstreamConnectCount = upstreamConnectCount
            self.tlsOrAuthCount = tlsOrAuthCount
            self.byCategory = byCategory
            self.isHighFrequencyDegraded = isHighFrequencyDegraded ?? (tlsOrAuthCount >= Self.tlsOrAuthThreshold)
        }
    }

    /// In-memory-only high-precision outbound SOCKS5 evidence extracted from Xray's exact
    /// client-side error lines. Never written to disk and never inferred from broad auth labels.
    public enum StrongEvidence: String, Hashable, Equatable, Sendable {
        case socksAccountRejected
        case socksAuthMethodUnsupported
    }

    /// Thread-safe, per-child diagnostic snapshot (memory only).
    public struct DiagnosticSnapshot: Equatable, Sendable {
        public let sessionID: UUID
        public let failures: [String]
        public let strongEvidence: Set<StrongEvidence>

        public init(sessionID: UUID = UUID(), failures: [String] = [], strongEvidence: Set<StrongEvidence> = []) {
            self.sessionID = sessionID
            self.failures = failures
            self.strongEvidence = strongEvidence
        }
    }

    private static let tlsOrRealityNeedles = [
        "received real certificate", "processed invalid connection",
        "reality", "tls", "handshake", "certificate", "x509",
    ]

    /// The category of one output line, or nil for routine lines (info, access logs).
    public static func category(of line: String) -> String? {
        let l = line.lowercased()
        let cause = causes.first { $0.needles.contains(where: l.contains) }?.label
        if hasErrorMarker(in: l) { return cause ?? "其他错误" }
        if l.contains(" started") { return "已启动" }
        if l.contains("[warning]") { return cause ?? "警告" }
        return nil
    }

    /// Extracts strong outbound SOCKS5 evidence from a single Xray output line, or `nil`.
    /// Requires outbound context (`app/proxyman/outbound`), `proxy/socks`, an error marker,
    /// no mixed TLS/REALITY markers, and an exact trailing SOCKS5 error phrase.
    public static func strongEvidence(of line: String) -> StrongEvidence? {
        let l = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !l.isEmpty,
              hasErrorMarker(in: l),
              !l.contains("app/proxyman/inbound"),
              !tlsOrRealityNeedles.contains(where: l.contains),
              let outRange = l.range(of: "app/proxyman/outbound"),
              let socksRange = l.range(of: "proxy/socks", range: outRange.upperBound..<l.endIndex) else {
            return nil
        }
        let afterSocks = socksRange.upperBound..<l.endIndex
        let accountPrefix = "server rejects account: "
        if let range = l.range(of: accountPrefix, options: .backwards, range: afterSocks) {
            let boundaryOK = range.lowerBound == socksRange.upperBound
                || l[l.index(before: range.lowerBound)] == " "
                || l[l.index(before: range.lowerBound)] == ":"
            let statusText = l[range.upperBound...]
            if boundaryOK,
               !statusText.isEmpty,
               statusText.allSatisfy({ $0.isASCII && $0.isNumber }),
               let status = UInt64(statusText),
               status > 0 {
                return .socksAccountRejected
            }
        }
        let methodSuffix = "auth method not supported."
        if l.hasSuffix(methodSuffix),
           let suffixStart = l.index(l.endIndex, offsetBy: -methodSuffix.count, limitedBy: socksRange.upperBound) {
            let boundaryOK = suffixStart == socksRange.upperBound
                || l[l.index(before: suffixStart)] == " "
                || l[l.index(before: suffixStart)] == ":"
            if boundaryOK {
                return .socksAuthMethodUnsupported
            }
        }
        return nil
    }

    /// True when `l` contains an explicit `[error]` tag or a standalone error/failure/panic/fatal
    /// token (excluding package paths like `common/errors:` or compound identifiers).
    private static func hasErrorMarker(in l: String) -> Bool {
        if l.contains("[error]") { return true }
        return errorMarkers.contains { containsStandaloneToken($0, in: l) }
    }

    private static func containsStandaloneToken(_ token: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: token, range: searchStart..<text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex
                || !isTokenOrPathCharacter(text[text.index(before: range.lowerBound)])
            let afterOK = range.upperBound == text.endIndex
                || !isTokenOrPathCharacter(text[range.upperBound])
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isTokenOrPathCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "/"
    }
}

/// Category-only, size-capped, 0600 log for an Xray child. Thread-safe.
public final class XrayDiagnosticLog: @unchecked Sendable {
    /// The file side, shared by every generation appending to the same log: one fd, one lock and one
    /// byte budget, so the cap holds however many children write to it.
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private let handle: FileHandle
        private var written = 0
        private let limit: Int

        init(url: URL, limit: Int) throws {
            try FileOps.writeAtomically(Data(), to: url, mode: 0o600)
            handle = try FileHandle(forWritingTo: url)
            self.limit = limit
        }

        deinit { try? handle.close() }

        /// Writes whole lines only, and never past `limit` bytes in total.
        func write(_ line: Data) {
            lock.withLock {
                guard written + line.count <= limit else { return }
                written += line.count
                try? handle.write(contentsOf: line)
            }
        }
    }

    private struct FailureEvent {
        let seq: UInt64
        let timestamp: Date
        let label: String
    }

    private static let maxRecentFailureEvents = 4096

    public let sessionID = UUID()
    private let lock = NSLock()
    private let sink: Sink
    private var pending = Data()
    private var last: String?
    private var seenFailures: [String] = []
    private var seenStrongEvidence: Set<XrayDiagnostics.StrongEvidence> = []
    private var recentFailureEvents: [FailureEvent] = []
    private var nextEventSeq: UInt64 = 0
    private var alarmMinSeq: UInt64 = 0
    private var degradedLatchExpiresAt: Date?
    private let windowSeconds: Int
    private let latchSeconds: Int
    private let clock: () -> Date
    private let onFailureRecorded: (@Sendable () -> Void)?

    /// Creates/truncates `url` as 0600.
    public convenience init(url: URL, limit: Int = 64 * 1024,
                            windowSeconds: Int = XrayDiagnostics.RecentFailureSummary.defaultWindowSeconds,
                            latchSeconds: Int = XrayDiagnostics.RecentFailureSummary.defaultLatchSeconds,
                            clock: @escaping () -> Date = Date.init,
                            onFailureRecorded: (@Sendable () -> Void)? = nil) throws {
        self.init(sink: try Sink(url: url, limit: limit),
                  windowSeconds: max(1, windowSeconds),
                  latchSeconds: max(1, latchSeconds),
                  clock: clock,
                  onFailureRecorded: onFailureRecorded)
    }

    private init(sink: Sink, windowSeconds: Int, latchSeconds: Int, clock: @escaping () -> Date,
                 onFailureRecorded: (@Sendable () -> Void)?) {
        self.sink = sink
        self.windowSeconds = windowSeconds
        self.latchSeconds = latchSeconds
        self.clock = clock
        self.onFailureRecorded = onFailureRecorded
    }

    /// A log for the next child that appends to this one's file under the same byte budget, with its
    /// own line buffer, failure labels, and fresh sliding/latch window (nothing carries over across children).
    public func forkAppending() -> XrayDiagnosticLog {
        XrayDiagnosticLog(sink: sink, windowSeconds: windowSeconds, latchSeconds: latchSeconds,
                          clock: clock, onFailureRecorded: onFailureRecorded)
    }

    /// Distinct failure categories seen so far, in order (memory only; labels from `XrayDiagnostics`).
    public var failures: [String] { lock.withLock { seenFailures } }

    /// High-precision outbound SOCKS5 evidence seen so far for this child (memory only).
    public var strongEvidence: Set<XrayDiagnostics.StrongEvidence> { lock.withLock { seenStrongEvidence } }

    /// Atomic snapshot of this child's diagnostic labels and strong outbound evidence (memory only).
    public var snapshot: XrayDiagnostics.DiagnosticSnapshot {
        lock.withLock {
            XrayDiagnostics.DiagnosticSnapshot(
                sessionID: sessionID,
                failures: seenFailures,
                strongEvidence: seenStrongEvidence
            )
        }
    }

    /// Clears any active degraded latch and advances the alert baseline so earlier failures cannot
    /// arm the degraded state later. In-window categorized counts stay intact for diagnostics export.
    public func resetDegradedWindow() {
        lock.withLock {
            degradedLatchExpiresAt = nil
            alarmMinSeq = nextEventSeq
        }
    }

    /// Categorized failure counts within the in-memory sliding window (labels + counts only).
    public func recentFailures() -> XrayDiagnostics.RecentFailureSummary {
        lock.withLock {
            let now = clock()
            pruneRecentFailuresLocked(now: now)
            expireLatchIfNeededLocked(now: now)
            var upstreamConnect = 0
            var tlsOrAuth = 0
            var byCategory: [String: Int] = [:]
            for event in recentFailureEvents {
                byCategory[event.label, default: 0] += 1
                if XrayDiagnostics.upstreamConnectFailureLabels.contains(event.label) {
                    upstreamConnect += 1
                } else if XrayDiagnostics.tlsOrAuthFailureLabels.contains(event.label) {
                    tlsOrAuth += 1
                }
            }
            return XrayDiagnostics.RecentFailureSummary(
                windowSeconds: windowSeconds,
                upstreamConnectCount: upstreamConnect,
                tlsOrAuthCount: tlsOrAuth,
                byCategory: byCategory,
                isHighFrequencyDegraded: degradedLatchExpiresAt != nil
            )
        }
    }

    /// Seconds remaining until the fixed degraded latch expires (nil when not degraded).
    public func degradedTimeRemaining() -> TimeInterval? {
        lock.withLock {
            let now = clock()
            pruneRecentFailuresLocked(now: now)
            expireLatchIfNeededLocked(now: now)
            guard let expiresAt = degradedLatchExpiresAt else { return nil }
            return min(TimeInterval(latchSeconds), max(0, expiresAt.timeIntervalSince(now)))
        }
    }

    public func feed(_ data: Data) {
        let recordedFailure: Bool = lock.withLock {
            var recorded = false
            pending.append(data)
            while let nl = pending.firstIndex(of: 0x0A) {
                if classify(pending[pending.startIndex..<nl]) { recorded = true }
                pending.removeSubrange(pending.startIndex...nl)
            }
            // A runaway line is classified by its head and dropped, never buffered without bound.
            if pending.count > 16 * 1024 {
                if classify(pending) { recorded = true }
                pending.removeAll()
            }
            return recorded
        }
        if recordedFailure { onFailureRecorded?() }
    }

    /// The child exited: classify any unterminated tail, then record the status (a number only).
    public func finish(status: Int32) {
        let recordedFailure: Bool = lock.withLock {
            var recorded = false
            if !pending.isEmpty {
                if classify(pending) { recorded = true }
                pending.removeAll()
            }
            emit("已退出", detail: " (status \(status))", now: clock())
            return recorded
        }
        if recordedFailure { onFailureRecorded?() }
    }

    private func pruneRecentFailuresLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-TimeInterval(windowSeconds))
        if let firstActive = recentFailureEvents.firstIndex(where: { $0.timestamp > cutoff }) {
            if firstActive > 0 { recentFailureEvents.removeFirst(firstActive) }
        } else {
            recentFailureEvents.removeAll()
        }
    }

    private func expireLatchIfNeededLocked(now: Date) {
        guard let expiresAt = degradedLatchExpiresAt, now >= expiresAt else { return }
        degradedLatchExpiresAt = nil
        // Require fresh threshold-crossing events after latch expiry so in-latch failures cannot
        // immediately re-arm the alert the instant it expires.
        alarmMinSeq = nextEventSeq
    }

    private func classify(_ line: Data) -> Bool {
        let text = String(decoding: line, as: UTF8.self)
        guard let label = XrayDiagnostics.category(of: text) else { return false }
        let now = clock()
        var recordedFailure = false
        if let evidence = XrayDiagnostics.strongEvidence(of: text) {
            seenStrongEvidence.insert(evidence)
        }
        if XrayDiagnostics.failureLabels.contains(label) {
            pruneRecentFailuresLocked(now: now)
            expireLatchIfNeededLocked(now: now)
            let seq = nextEventSeq
            nextEventSeq &+= 1
            recentFailureEvents.append(FailureEvent(seq: seq, timestamp: now, label: label))
            if recentFailureEvents.count > Self.maxRecentFailureEvents {
                recentFailureEvents.removeFirst(recentFailureEvents.count - Self.maxRecentFailureEvents)
            }
            if degradedLatchExpiresAt == nil,
               XrayDiagnostics.tlsOrAuthFailureLabels.contains(label) {
                let alertCount = recentFailureEvents.reduce(into: 0) { count, event in
                    if event.seq >= alarmMinSeq,
                       XrayDiagnostics.tlsOrAuthFailureLabels.contains(event.label) {
                        count += 1
                    }
                }
                if alertCount >= XrayDiagnostics.RecentFailureSummary.tlsOrAuthThreshold {
                    degradedLatchExpiresAt = now.addingTimeInterval(TimeInterval(latchSeconds))
                }
            }
            recordedFailure = true
        }
        // On-disk log collapses consecutive repeats to preserve the 64 KB cap.
        if label != last {
            emit(label, detail: "", now: now)
        }
        return recordedFailure
    }

    private func emit(_ label: String, detail: String, now: Date) {
        last = label
        if XrayDiagnostics.failureLabels.contains(label), !seenFailures.contains(label) { seenFailures.append(label) }
        let ts = ISO8601DateFormatter().string(from: now)
        sink.write(Data("\(ts) xray: \(label)\(detail)\n".utf8))
    }
}
