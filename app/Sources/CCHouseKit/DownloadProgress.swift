import Foundation

/// Rate over the most recent sample, using monotonic time and the transfer's resume offset.
struct DownloadProgress {
    private var previousBytes: Int64
    private var previousTime: TimeInterval
    private var lastPayloadTime: TimeInterval
    private var latestBytes: Int64
    private(set) var lastRate: Double = 0

    init(received: Int64 = 0, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        previousBytes = received
        previousTime = time
        latestBytes = received
        lastPayloadTime = time
    }

    mutating func sample(received: Int64, complete: Bool,
                         at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        if received > latestBytes { lastPayloadTime = time }
        latestBytes = received
        guard time - previousTime >= 0.25 || complete else { return nil }
        return publish(at: time)
    }

    /// Stops showing the last nonzero rate after a full idle window.
    mutating func expireRate(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        guard (lastRate > 0 || latestBytes != previousBytes), time - lastPayloadTime >= 1 else { return nil }
        // Keep any as-yet unreported bytes visible when the rate drops to zero.
        previousBytes = latestBytes
        previousTime = time
        lastRate = 0
        return 0
    }

    mutating func finishProgress(received: Int64, totalChanged: Bool = false,
                                 at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double? {
        guard received != previousBytes else { return totalChanged ? lastRate : nil }
        latestBytes = received
        return publish(at: time)
    }

    private mutating func publish(at time: TimeInterval) -> Double {
        let elapsed = time - previousTime
        let bytes = max(0, latestBytes - previousBytes)
        previousBytes = latestBytes
        previousTime = time
        lastRate = elapsed > 0 ? Double(bytes) / elapsed : 0
        return lastRate
    }

    /// Schedule ticks on the same serial delegate queue as payload and completion callbacks.
    static func ticker(on queue: OperationQueue, tick: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource()
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
        timer.setEventHandler { queue.addOperation(tick) }
        timer.resume()
        return timer
    }

    static func detail(received: Int64, total: Int64?, bytesPerSecond: Double) -> String {
        "\(amount(received: received, total: total)) · \(rate(bytesPerSecond))"
    }

    /// First setup and base updates: the fixed total counts verified cache and reserves the larger Claude Code
    /// form, so it is not the download size. Rounding never shows the full amount before everything is verified.
    static func preparationDetail(prepared: UInt64, total: UInt64, bytesPerSecond: Double) -> String {
        var received = Int64(clamping: prepared)
        let total = Int64(clamping: total)
        let megabyte: Int64 = 1_000_000
        if received < total, total >= megabyte, megabytes(received) == megabytes(total) { received -= megabyte }
        return "已准备 \(amount(received: received, total: total))（实际下载通常更少） · 下载速度 \(rate(bytesPerSecond))"
    }

    private static func amount(received: Int64, total: Int64?) -> String {
        let receivedMB = received > 0 && megabytes(received) == "0" ? "<1" : megabytes(received)
        return "\(receivedMB) / \(total.map(megabytes) ?? "—") MB"
    }

    private static func megabytes(_ bytes: Int64) -> String { String(format: "%.0f", Double(bytes) / 1_000_000) }

    private static func rate(_ bytesPerSecond: Double) -> String { String(format: "%.1f MB/s", bytesPerSecond / 1_000_000) }
}
