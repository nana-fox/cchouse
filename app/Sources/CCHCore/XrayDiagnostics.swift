import Foundation

/// Xray's stdout/stderr never reaches disk. Each line is reduced to one of a fixed set of
/// diagnostic categories and only that label is logged (Codex P1, rounds 1–2: Xray echoes config
/// fragments on errors, and no redactor reliably covers every JSON-escaped / URL-encoded spelling of
/// a node credential). The raw text is dropped in memory; the log contains only strings from this file.
public enum XrayDiagnostics {
    /// Failure causes, checked in order on error / warning lines; the first match wins.
    /// The supervised child runs at `info` (XrayConfig.withDiagnosticsLogging): Xray reports outbound
    /// dial / handshake failures at that level, so they are classified here instead of vanishing.
    /// Routine Info lines (dialing, detours) carry no error marker and are dropped.
    static let causes: [(needles: [String], label: String)] = [
        (["failed to parse", "failed to load config", "invalid config", "unknown field", "failed to build"], "配置被拒绝"),
        (["received real certificate", "processed invalid connection"], "REALITY 校验失败（收到真实证书：pbk/sni/sid 不匹配或被重定向）"),
        (["reality", "tls", "handshake", "certificate", "x509"], "TLS/REALITY 握手失败"),
        (["authenticat", "invalid user", "unauthorized", "bad password", "auth failed"], "上游认证失败"),
        (["connection refused", "i/o timeout", "timed out", "timeout", "no route", "network is unreachable",
          "failed to dial", "failed to open connection", "connection reset", "eof"], "连接上游失败"),
        (["dns", "lookup"], "域名解析失败"),
    ]
    static let errorMarkers = ["[error]", "error", "failed", "panic", "fatal"]

    /// Every label this type can ever write (tests assert the log contains nothing else).
    public static var allLabels: Set<String> { Set(causes.map(\.label)).union(["其他错误", "警告", "已启动", "已退出"]) }
    /// Labels that describe a failure (shown in the wizard's error bar).
    public static var failureLabels: Set<String> { Set(causes.map(\.label)).union(["其他错误"]) }

    /// The category of one output line, or nil for routine lines (info, access logs).
    public static func category(of line: String) -> String? {
        let l = line.lowercased()
        let cause = causes.first { $0.needles.contains(where: l.contains) }?.label
        if errorMarkers.contains(where: l.contains) { return cause ?? "其他错误" }
        if l.contains(" started") { return "已启动" }
        if l.contains("[warning]") { return cause ?? "警告" }
        return nil
    }
}

/// Category-only, size-capped, 0600 log for an Xray child. Thread-safe.
public final class XrayDiagnosticLog: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var pending = Data()
    private var last: String?
    private var seenFailures: [String] = []
    private var written = 0
    private let limit: Int
    private let clock: () -> Date

    /// Creates/truncates `url` as 0600; with `truncate: false` appends to an existing log instead (the
    /// size cap counts what is already there). Writes always use O_APPEND, so several logs open on the
    /// same file never overwrite each other's lines.
    public init(url: URL, truncate: Bool = true, limit: Int = 64 * 1024,
                clock: @escaping () -> Date = Date.init) throws {
        if truncate || !FileManager.default.fileExists(atPath: url.path) {
            try FileOps.writeAtomically(Data(), to: url, mode: 0o600)
        }
        let fd = open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw FileOps.POSIXError(op: "open", code: errno) }
        var st = stat()
        written = fstat(fd, &st) == 0 ? Int(st.st_size) : 0
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.limit = limit
        self.clock = clock
    }

    deinit { try? handle.close() }

    /// Distinct failure categories seen so far, in order (memory only; labels from `XrayDiagnostics`).
    public var failures: [String] { lock.withLock { seenFailures } }

    public func feed(_ data: Data) {
        lock.withLock {
            pending.append(data)
            while let nl = pending.firstIndex(of: 0x0A) {
                classify(pending[pending.startIndex..<nl])
                pending.removeSubrange(pending.startIndex...nl)
            }
            // A runaway line is classified by its head and dropped, never buffered without bound.
            if pending.count > 16 * 1024 { classify(pending); pending.removeAll() }
        }
    }

    /// The child exited: classify any unterminated tail, then record the status (a number only).
    public func finish(status: Int32) {
        lock.withLock {
            if !pending.isEmpty { classify(pending); pending.removeAll() }
            emit("已退出", detail: " (status \(status))")
        }
    }

    private func classify(_ line: Data) {
        guard let label = XrayDiagnostics.category(of: String(decoding: line, as: UTF8.self)) else { return }
        guard label != last else { return } // collapse repeats
        emit(label, detail: "")
    }

    private func emit(_ label: String, detail: String) {
        last = label
        if XrayDiagnostics.failureLabels.contains(label), !seenFailures.contains(label) { seenFailures.append(label) }
        guard written < limit else { return }
        let ts = ISO8601DateFormatter().string(from: clock())
        let out = Data("\(ts) xray: \(label)\(detail)\n".utf8)
        written += out.count
        try? handle.write(contentsOf: out)
    }
}
