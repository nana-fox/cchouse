import CCHCore
import Darwin
import Foundation

/// 「导出诊断包」: a local .zip a user can attach to an issue. Built only from an allow-list of
/// non-secret fields plus category-only logs, then every text file is passed through `Redactor`.
/// Never read: `secrets/` (including plugin tokens), proxy links, `endpoint_label` (host:port), guest console output, exit IPs,
/// e-mail addresses, display names, shared-folder paths. Free text is never copied: errors become
/// `DiagnosticFields.errorCode` categories, the plan a known tier, routes carry no addresses.
struct DiagnosticsExporter {
    struct AccountState {
        var config: AccountConfig
        var vmState: String
        var netConnected: Bool
        var lastError: String?
        var networkError: String? = nil
        var claudeLoggedIn: Bool?
        var claudePlan: String?
        var recentXrayFailures: XrayDiagnostics.RecentFailureSummary? = nil
        var gatewayWeakNetwork: GatewayWeakNetworkDiagnostics? = nil
    }

    let paths: CCHPaths
    let accounts: [AccountState]
    let secretStore: SecretStoreKind
    let appVersion: String
    let appBuild: String
    var screens: [(scale: CGFloat, points: CGSize)] = []
    var redactor = Redactor.forCurrentUser
    /// `netstat -rn -f inet` (injectable for tests).
    var routingTable: () -> String = { DiagnosticsExporter.run("/usr/sbin/netstat", ["-rn", "-f", "inet"]) }

    static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: d)
    }

    /// Builds the bundle in a private temp directory and zips it to `dest` (replaced if present).
    func export(to dest: URL) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("cchouse-diag-" + UUID().uuidString, isDirectory: true)
        let dir = work.appendingPathComponent("cchouse-diagnostics", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        try collect(into: dir)
        let destDir = dest.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let tmpZip = destDir.appendingPathComponent(".\(dest.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmpZip) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--norsrc", "--keepParent", dir.path, tmpZip.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        _ = chmod(tmpZip.path, 0o600)
        guard rename(tmpZip.path, dest.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func collect(into dir: URL) throws {
        func write(_ name: String, _ text: String) throws {
            try FileOps.writeAtomically(Data(redactor.redact(text).utf8), to: dir.appendingPathComponent(name), mode: 0o600)
        }
        func json(_ obj: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        }
        let labels = accounts.indices.map { "account-\($0 + 1)" }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("logs"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])

        try write("README.txt", """
        cchouse 诊断包（本地生成，零遥测，不会自动上传）
        包含：App 版本、macOS/机型/架构、显示缩放、系统组件 manifest 摘要、各环境非敏感状态、Xray 与网络固定类别日志、网关弱网统计、路由摘要、磁盘占用。
        不包含：secrets/ 节点密钥和扩展令牌、节点链接与 host:port、任何 IP 地址（含网关）、邮箱、环境显示名、共享文件夹路径、错误原文（仅类别码）、环境控制台输出。
        磁盘占用按 APFS 克隆统计：各环境与基础镜像共享数据块，实际总占用远小于各项之和。
        环境以 account-1、account-2… 编号。

        """)

        var summary: [String: Any] = [
            "app_version": appVersion, "app_build": appBuild,
            "macos": ProcessInfo.processInfo.operatingSystemVersionString,
            "arch": Self.machine(), "hw_model": Self.sysctl("hw.model") ?? "unknown",
            "cpu_count": ProcessInfo.processInfo.processorCount,
            "memory_gib": Int(ProcessInfo.processInfo.physicalMemory >> 30),
            "secret_store": secretStore.rawValue,
            "generated_at": ISO8601DateFormatter().string(from: Date()),
            "screens": screens.map { ["scale": Double($0.scale), "points": "\(Int($0.points.width))x\(Int($0.points.height))"] },
            "base_installed": FileManager.default.fileExists(atPath: paths.baseDisk.path),
        ]
        var usage: [String: Any] = ["base_bytes": DiskUsage.allocatedBytes(paths.baseDir),
                                    "accounting": "APFS clone accounting: accounts share the base's blocks; the real total is far below the sum"]
        for (i, a) in accounts.enumerated() { usage[labels[i] + "_bytes"] = DiskUsage.allocatedBytes(paths.accountDir(a.config.id)) }
        summary["disk_usage"] = usage
        try write("summary.json", try json(summary))

        try write("base-manifest.json", try json(Self.manifestSummary(try? Data(contentsOf: paths.baseManifest))))

        var list: [[String: Any]] = []
        for (i, a) in accounts.enumerated() {
            let c = a.config
            let networkErrorCode = DiagnosticFields.errorCode(a.networkError)
            let generalErrorCode = DiagnosticFields.errorCode(a.lastError)
            let lastErrorCode = networkErrorCode ?? generalErrorCode
            var o: [String: Any] = [
                "label": labels[i], "network_mode": c.network.rawValue, "cpus": c.cpus, "memory_mib": c.memoryMiB,
                "base_version": c.baseVersion ?? NSNull(),
                "shared_folders": c.sharedFolders.count, "shared_folders_read_only": c.sharedFolders.filter(\.readOnly).count,
                "clipboard_sync": c.clipboardSync, "same_path": c.samePath, "created_at": ISO8601DateFormatter().string(from: c.createdAt),
                "vm_state": a.vmState, "net_connected": a.netConnected,
                "fixed_node_locked": FileManager.default.fileExists(atPath: paths.fixedNodeLock(c.id).path),
                "last_error_code": lastErrorCode ?? NSNull(),
                "network_error_code": networkErrorCode ?? NSNull(),
                "general_error_code": generalErrorCode ?? NSNull(),
                "claude_logged_in": a.claudeLoggedIn ?? NSNull(), "claude_plan": DiagnosticFields.plan(a.claudePlan) ?? NSNull(),
            ]
            if let p = c.proxy { o["proxy"] = ["protocol": p.proto, "mode": p.mode] }
            if let probe = c.lastProbe {
                o["last_probe"] = ["exit_ip": Redactor.keepsIPv4(probe.ip) ? "private" : "public(已打码)",
                                   "latency_ms": probe.latencyMs, "checked_at": ISO8601DateFormatter().string(from: probe.checkedAt)]
            }
            if let recent = a.recentXrayFailures {
                var categories: [String: Int] = [:]
                for (label, count) in recent.byCategory
                where count > 0 && XrayDiagnostics.failureLabels.contains(label) {
                    categories[label] = count
                }
                o["xray_recent_failures"] = [
                    "window_seconds": recent.windowSeconds,
                    "upstream_connect_count": recent.upstreamConnectCount,
                    "tls_or_auth_count": recent.tlsOrAuthCount,
                    "high_frequency_degraded": recent.isHighFrequencyDegraded,
                    "by_category": categories,
                ]
            }
            if let gw = a.gatewayWeakNetwork {
                var gwJSON: [String: Any] = [
                    "has_snapshot": gw.snapshot != nil,
                    "gateway_degraded": gw.gatewayDegraded,
                    "xray_degraded": gw.xrayDegraded,
                    "effective_degraded": gw.effectiveDegraded,
                    "banner_dismissed": gw.bannerDismissed,
                    "poll_failure_count": gw.pollFailureCount,
                    "generation_mismatch_count": gw.generationMismatchCount,
                ]
                if let snap = gw.snapshot {
                    let retained = Array(snap.samples.suffix(GatewayHealthSnapshotCache.maxSampleCount))
                    let wasCapped = snap.samples.count > GatewayHealthSnapshotCache.maxSampleCount
                    gwJSON["generation"] = snap.generation
                    gwJSON["total_rounds"] = snap.totalRounds
                    gwJSON["last_admit_ms"] = snap.lastAdmitMs
                    gwJSON["recovered_after_seq"] = snap.recoveredAfterSeq
                    gwJSON["active_slow_cold_count"] = snap.activeSlowColdCount
                    gwJSON["next_window_expiry_ms"] = snap.nextWindowExpiryMs ?? NSNull()
                    gwJSON["snapshot_age_ms"] = snap.snapshotAgeMs
                    gwJSON["window_sample_count"] = snap.windowSampleCount
                    gwJSON["earliest_seq"] = (wasCapped ? retained.first?.seq : snap.earliestSeq) ?? NSNull()
                    gwJSON["truncated"] = snap.truncated || wasCapped
                    gwJSON["samples"] = retained.map { sample -> [String: Any] in
                        [
                            "seq": sample.seq,
                            "age_ms": sample.ageMs,
                            "trigger": sample.trigger.diagnosticLabel,
                            "had_warm": sample.hadWarm,
                            "started_cold": sample.startedCold,
                            "winner": sample.winner.diagnosticLabel,
                            "first_proof_ms": sample.firstProofMs,
                            "queue_wait_ms": sample.queueWaitMs,
                        ]
                    }
                } else {
                    gwJSON["generation"] = NSNull()
                    gwJSON["total_rounds"] = 0
                    gwJSON["last_admit_ms"] = NSNull()
                    gwJSON["recovered_after_seq"] = 0
                    gwJSON["active_slow_cold_count"] = 0
                    gwJSON["next_window_expiry_ms"] = NSNull()
                    gwJSON["snapshot_age_ms"] = NSNull()
                    gwJSON["window_sample_count"] = 0
                    gwJSON["earliest_seq"] = NSNull()
                    gwJSON["truncated"] = false
                    gwJSON["samples"] = []
                }
                o["gateway_weak_network"] = gwJSON
            }
            list.append(o)
            // Xray log: only well-formed category lines (XrayDiagnostics) survive; capped, and redacted again.
            if let data = try? Data(contentsOf: paths.logsDir(c.id).appendingPathComponent("xray.log")) {
                try write("logs/\(labels[i])-xray.log", XrayDiagnostics.sanitizedLog(String(decoding: data.suffix(64 * 1024), as: UTF8.self)))
            }
            if let clean = NetworkEventLog.readSanitized(at: paths.logsDir(c.id).appendingPathComponent("network.log")) {
                try write("logs/\(labels[i])-network.log", clean)
            }
        }
        try write("accounts.json", try json(list))
        try write("routing.txt", Self.routingSummary(routingTable()))
    }

    static func manifestSummary(_ data: Data?) -> [String: Any] { DiagnosticFields.manifest(data) }

    static func routingSummary(_ table: String) -> String { DiagnosticFields.routes(table) }

    static func machine() -> String {
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func run(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        return String(decoding: data.prefix(256 * 1024), as: UTF8.self)
    }
}
