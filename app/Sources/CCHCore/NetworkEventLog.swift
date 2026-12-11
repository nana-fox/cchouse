import Foundation

/// Bounded, append-only network state transition log (`accounts/<id>/logs/network.log`).
///
/// Only fixed `Event` category labels are ever written — never raw error strings, proxy URIs,
/// credentials, hostnames, or exit IPs. Persists across Xray restarts so disconnect causes remain
/// diagnosable after auto-recovery.
public final class NetworkEventLog: @unchecked Sendable {
    public enum Event: String, CaseIterable, Sendable {
        case connected = "connected"
        case gatewayPaused = "gateway_paused"
        case hostNetworkInvalidated = "host_network_invalidated"
        case hostNetworkRecovered = "host_network_recovered"
        case xrayExited = "xray_exited"
        case connectProbeFailed = "connect_probe_failed"
        case connectSetProxyFailed = "connect_set_proxy_failed"
        case periodicRecheckFailed = "periodic_recheck_failed"
        case manualRecheckFailed = "manual_recheck_failed"
        case recheckNeedsAction = "recheck_needs_action"
        case exitIPChanged = "exit_ip_changed"
        case manualRetry = "manual_retry"
    }

    public static let allLabels: Set<String> = Set(Event.allCases.map(\.rawValue))

    private let url: URL
    private let maxBytes: Int
    private let lock = NSLock()

    public init(url: URL, maxBytes: Int = 64 * 1024) {
        self.url = url
        self.maxBytes = max(maxBytes, 256)
    }

    public func record(_ event: Event, at date: Date = Date()) {
        let ts = ISO8601DateFormatter().string(from: date)
        let line = Data("\(ts) net: \(event.rawValue)\n".utf8)
        lock.withLock {
            appendLocked(line)
        }
    }

    private func appendLocked(_ line: Data) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        var existing = (try? Data(contentsOf: url)) ?? Data()
        existing.append(line)
        if existing.count > maxBytes {
            // Keep the newest half aligned to a line boundary.
            let targetKeep = max(maxBytes / 2, line.count)
            let dropCount = max(0, existing.count - targetKeep)
            var slice = existing.subdata(in: dropCount..<existing.count)
            if let nl = slice.firstIndex(of: UInt8(ascii: "\n")), slice.index(after: nl) < slice.endIndex {
                slice = slice.subdata(in: slice.index(after: nl)..<slice.endIndex)
            }
            existing = slice
            if existing.count > maxBytes {
                existing = line.count <= maxBytes ? line : Data(line.suffix(maxBytes))
            }
            try? existing.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return
        }

        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: existing, attributes: [.posixPermissions: 0o600])
            return
        }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: line)
        } else {
            try? existing.write(to: url, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// Strict allowlist filter for diagnostics export: only `<ISO8601> net: <known-event>` lines survive.
    public static func sanitizedLog(_ raw: String) -> String {
        let iso = ISO8601DateFormatter()
        var kept: [String] = []
        var dropped = 0
        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3,
                  parts[1] == "net:",
                  iso.date(from: String(parts[0])) != nil,
                  allLabels.contains(String(parts[2])) else {
                dropped += 1
                continue
            }
            kept.append(line)
        }
        if dropped > 0 {
            kept.append("# （已省略 \(dropped) 行非标准网络事件日志）")
        }
        return kept.joined(separator: "\n") + (kept.isEmpty ? "" : "\n")
    }
}
