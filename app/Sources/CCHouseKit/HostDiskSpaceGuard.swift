import Darwin
import Foundation

/// Instantaneously writable blocks on the data volume. Purgeable space is not a reserve.
struct HostDiskSpaceGuard {
    static let warningEnterBytes: UInt64 = 5 << 30
    static let warningExitBytes: UInt64 = 6 << 30
    static let criticalBytes: UInt64 = 2 << 30
    static let startRefusal = "Mac 可用空间不足 2 GiB，文件可能无法保存。请释放空间，或在 cchouse 中确认启动。"
    static let maintenanceRefusal = "Mac 可用空间不足 2 GiB，请释放空间后重试。"
    static let cloneRefusal = "Mac 可用空间不足 2 GiB，暂时无法新建或重置环境。请释放空间后重试。"

    static func availableBytes(_ url: URL) -> UInt64? {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { return nil }
        let (bytes, overflow) = info.f_bavail.multipliedReportingOverflow(by: UInt64(info.f_bsize))
        return overflow ? nil : bytes
    }

    static func formatGiB(_ bytes: UInt64) -> String {
        String(format: "%.1f GiB", Double(bytes) / Double(1 << 30))
    }

    enum Level: Equatable {
        case normal, low(availableBytes: UInt64), critical(availableBytes: UInt64)
    }

    private(set) var level = Level.normal

    mutating func update(availableBytes bytes: UInt64) -> Level {
        if bytes < Self.criticalBytes {
            level = .critical(availableBytes: bytes)
        } else if bytes < (level == .normal ? Self.warningEnterBytes : Self.warningExitBytes) {
            level = .low(availableBytes: bytes)
        } else {
            level = .normal
        }
        return level
    }
}
