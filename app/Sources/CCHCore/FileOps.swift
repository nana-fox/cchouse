import Darwin
import Foundation

public enum FileOps {
    public struct POSIXError: Error, CustomStringConvertible {
        public let op: String, code: Int32
        public var description: String { "\(op): \(String(cString: strerror(code)))" }
    }

    /// APFS copy-on-write clone (fails if `dst` exists or the volume is not APFS).
    public static func clone(_ src: URL, to dst: URL) throws {
        if clonefile(src.path, dst.path, 0) != 0 { throw POSIXError(op: "clonefile", code: errno) }
    }

    /// Atomic replace with the given POSIX mode. The temp file is created with `mode` (never wider, even
    /// briefly), fsync'd, then renamed over `url`.
    public static func writeAtomically(_ data: Data, to url: URL, mode: mode_t = 0o644) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UInt32.random(in: 0...UInt32.max)).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw POSIXError(op: "open", code: errno) }
        var failure: POSIXError?
        fchmod(fd, mode) // umask may have narrowed it; never widen beyond `mode`
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { failure = POSIXError(op: "write", code: errno); return }
                off += n
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = POSIXError(op: "fsync", code: errno) }
        close(fd)
        if failure == nil, rename(tmp.path, url.path) != 0 { failure = POSIXError(op: "rename", code: errno) }
        if let failure {
            unlink(tmp.path)
            throw failure
        }
    }
}

/// Formatting helpers for the UI.
public enum Fmt {
    /// `rate_*_reset` from guestd: Unix seconds (rendered relative / dated) or free text (shown as is).
    public static func resetLabel(_ raw: String?, now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard let secs = Double(raw), secs > 1_000_000_000 else { return raw }
        let at = Date(timeIntervalSince1970: secs)
        let left = Int(at.timeIntervalSince(now))
        if left <= 0 { return "已重置" }
        if left < 3600 { return "\(max(left / 60, 1)) 分钟后重置" }
        if left < 24 * 3600 { return "\(left / 3600) 小时 \(left % 3600 / 60) 分后重置" }
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: at)
        return String(format: "%d月%d日 %02d:%02d 重置", c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    public static func relative(_ date: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(date)
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        let cal = Calendar.current
        let hm = DateFormatter(); hm.dateFormat = "HH:mm"
        if cal.isDate(date, inSameDayAs: now) { return hm.string(from: date) }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(date, inSameDayAs: y) { return "昨天 " + hm.string(from: date) }
        let md = DateFormatter(); md.dateFormat = "M月d日 HH:mm"
        return md.string(from: date)
    }

    /// Bar style matching the design: ≥100 full, ≥80 warn.
    public enum Bar: Equatable { case normal, warn, full }
    public static func bar(_ pct: Double) -> Bar { pct >= 100 ? .full : (pct >= 80 ? .warn : .normal) }
}
