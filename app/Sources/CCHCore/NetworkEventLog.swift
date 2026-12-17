import Darwin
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
        case hostSleepGated = "host_sleep_gated"
        case hostNetworkRecovered = "host_network_recovered"
        case xrayExited = "xray_exited"
        case connectProbeFailed = "connect_probe_failed"
        case connectSetProxyFailed = "connect_set_proxy_failed"
        case periodicRecheckFailed = "periodic_recheck_failed"
        case manualRecheckFailed = "manual_recheck_failed"
        case recheckNeedsAction = "recheck_needs_action"
        case exitIPChanged = "exit_ip_changed"
        case manualRetry = "manual_retry"
        case gatewayWeakOn = "gateway_weak_on"
        case gatewayWeakOffActive = "gateway_weak_off_active"
        case gatewayWeakOffWindow = "gateway_weak_off_window"
        case gatewayWeakReset = "gateway_weak_reset"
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

        // Reject symlinks and non-regular files before any read or write.
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == Darwin.getuid() else {
            Darwin.close(fd)
            return
        }
        _ = Darwin.fchmod(fd, 0o600)

        let currentSize = max(0, Int(st.st_size))
        if currentSize + line.count <= maxBytes {
            writeAll(fd: fd, data: line)
            Darwin.close(fd)
            return
        }

        // Bounded truncation: read only up to maxBytes tail from the validated fd, then atomically replace with 0600.
        let tailLen = min(currentSize, maxBytes)
        let startOffset = off_t(currentSize - tailLen)
        var tail = Data(count: tailLen)
        var readBytes = 0
        if tailLen > 0 {
            readBytes = tail.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress else { return 0 }
                var total = 0
                while total < tailLen {
                    let n = Darwin.pread(fd, base.advanced(by: total), tailLen - total, startOffset + off_t(total))
                    if n <= 0 { break }
                    total += n
                }
                return total
            }
        }
        Darwin.close(fd)
        tail.count = readBytes

        if !tail.isEmpty, tail.last != UInt8(ascii: "\n") {
            tail.append(UInt8(ascii: "\n"))
        }
        tail.append(line)

        let targetKeep = max(maxBytes / 2, line.count)
        let dropCount = max(0, tail.count - targetKeep)
        var slice = tail.subdata(in: dropCount..<tail.count)
        if let nl = slice.firstIndex(of: UInt8(ascii: "\n")), slice.index(after: nl) < slice.endIndex {
            slice = slice.subdata(in: slice.index(after: nl)..<slice.endIndex)
        }
        if slice.count > maxBytes {
            slice = line.count <= maxBytes ? line : Data(line.suffix(maxBytes))
        }
        try? FileOps.writeAtomically(slice, to: url, mode: 0o600)
    }

    private func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var written = 0
            while written < buf.count {
                let n = Darwin.write(fd, base.advanced(by: written), buf.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    /// Strict structural check for an ISO-8601 internet timestamp with no trailing suffix
    /// (`YYYY-MM-DDTHH:MM:SSZ` or `YYYY-MM-DDTHH:MM:SS±HH:MM`). Foundation's `ISO8601DateFormatter`
    /// ignores trailing characters after the timezone specifier, so we reject suffixes explicitly
    /// and always re-format the parsed `Date` when emitting sanitized lines.
    private static func isStrictISO8601Timestamp(_ s: Substring) -> Bool {
        let bytes = Array(s.utf8)
        let count = bytes.count
        guard count == 20 || count == 25 else { return false }
        func isDigit(_ i: Int) -> Bool { bytes[i] >= 0x30 && bytes[i] <= 0x39 }
        guard isDigit(0), isDigit(1), isDigit(2), isDigit(3),
              bytes[4] == 0x2D, // '-'
              isDigit(5), isDigit(6),
              bytes[7] == 0x2D, // '-'
              isDigit(8), isDigit(9),
              bytes[10] == 0x54, // 'T'
              isDigit(11), isDigit(12),
              bytes[13] == 0x3A, // ':'
              isDigit(14), isDigit(15),
              bytes[16] == 0x3A, // ':'
              isDigit(17), isDigit(18) else {
            return false
        }
        if count == 20 {
            return bytes[19] == 0x5A // 'Z'
        }
        return (bytes[19] == 0x2B || bytes[19] == 0x2D) // '+' or '-'
            && isDigit(20) && isDigit(21)
            && bytes[22] == 0x3A // ':'
            && isDigit(23) && isDigit(24)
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
                  isStrictISO8601Timestamp(parts[0]),
                  let parsedDate = iso.date(from: String(parts[0])),
                  let event = Event(rawValue: String(parts[2])) else {
                dropped += 1
                continue
            }
            kept.append("\(iso.string(from: parsedDate)) net: \(event.rawValue)")
        }
        if dropped > 0 {
            kept.append("# （已省略 \(dropped) 行非标准网络事件日志）")
        }
        return kept.joined(separator: "\n") + (kept.isEmpty ? "" : "\n")
    }

    /// Reads at most `maxBytes` from the tail of `url` without following symlinks, then allowlist-filters.
    public static func readSanitized(at url: URL, maxBytes: Int = 64 * 1024) -> String? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let size = max(0, Int(st.st_size))
        let len = min(size, max(maxBytes, 1))
        var data = Data(count: len)
        if len > 0 {
            let offset = off_t(size - len)
            let readBytes = data.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress else { return 0 }
                var total = 0
                while total < len {
                    let n = Darwin.pread(fd, base.advanced(by: total), len - total, offset + off_t(total))
                    if n <= 0 { break }
                    total += n
                }
                return total
            }
            data.count = readBytes
        }
        return sanitizedLog(String(decoding: data, as: UTF8.self))
    }
}
