import Darwin
import Foundation

/// Node checks through a SOCKS5 upstream (the gateway's numeric IPv4 proxy: local Xray or a direct node).
///
/// `cch-nethelper` is the only authority (m1-retake-plan.md §2.2 item 4); Swift opens no socket of
/// its own. Every check is a *complete* exchange, never a first-byte heuristic:
/// - `exitIP` → `probe-exit`: SOCKS5 CONNECT by name (remote DNS), a full TLS handshake with
///   certificate verification (rustls, system roots), then the HTTPS exit lookup. A local Xray accepts
///   CONNECT before dialing out, so only a finished TLS session proves the chain (front, REALITY/TLS
///   to the node, node → target) actually works.
/// - `dnsCheck` → `probe-dns`: the guest's DNS path (TCP 8.8.8.8:53 through the upstream), rejecting
///   fake-ip / reserved answers.
/// - `run` → `probe`: both, for the runtime's (re)connect health check.
/// Failures come back classified (`NetHelperFailure`). There is no plaintext-HTTP fallback.
public struct ProxyProbe: Sendable {
    public struct Endpoint: Sendable, Equatable {
        public var ipv4: String, port: UInt16, user: String?, pass: String?
        public init(ipv4: String, port: UInt16, user: String? = nil, pass: String? = nil) {
            self.ipv4 = ipv4; self.port = port; self.user = user; self.pass = pass
        }
    }

    public struct Result: Sendable, Equatable {
        public var ip: String, location: String, isp: String, latencyMs: Int
        public var countryCode: String?
        public var timezone: String?
        public init(ip: String, location: String, isp: String, latencyMs: Int,
                    countryCode: String? = nil, timezone: String? = nil) {
            self.ip = ip; self.location = location; self.isp = isp; self.latencyMs = latencyMs
            self.countryCode = countryCode
            self.timezone = GeoTimeZone.validated(timezone)
        }
    }

    public enum ProbeError: Error, Equatable, CustomStringConvertible {
        case notIPv4, timeout
        case helperMissing, helper(String)
        /// `cch-nethelper` failed with a classified error.
        case nethelper(NetHelperFailure)

        public var description: String {
            switch self {
            case .notIPv4: return "网络地址必须是 IPv4"
            case .timeout: return "连接超时：网络在限定时间内没有应答"
            case .helperMissing:
                #if DEBUG
                return "缺少 cch-nethelper，无法安全检测出口（请用 app/scripts/build-app.sh 构建完整的 cchouse.app）"
                #else
                return "应用内置网络组件缺失，请重新安装 cchouse。"
                #endif
            case .helper(let s): return "出口检测失败：\(s)"
            case .nethelper(let f): return f.description
            }
        }

        /// The user must change something (node / local proxy settings); retrying the same node won't help.
        public var needsUserAction: Bool {
            switch self {
            case .helperMissing, .notIPv4: return true
            case .nethelper(let f): return f.needsUserAction
            default: return false
            }
        }
    }

    /// nethelper subcommands, one per check.
    public enum Command: String, Sendable {
        case full = "probe", exit = "probe-exit", dns = "probe-dns"
    }

    public var proxy: Endpoint
    private var timeoutOverride: TimeInterval?
    public var timeout: TimeInterval {
        get { timeoutOverride ?? 10 }
        set { timeoutOverride = newValue }
    }

    public init(proxy: Endpoint) {
        self.proxy = proxy
    }

    public init(proxy: Endpoint, timeout: TimeInterval) {
        self.proxy = proxy
        self.timeoutOverride = timeout
    }

    /// Thread-safe external cancellation handle for `runHelper` / `ProxyProbe` operations.
    /// Calling `cancel()` immediately sends `SIGTERM` to the active helper process and escalates
    /// to `SIGKILL` after `sigkillGrace` seconds if it is still running.
    public final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var activeProcess: Process?
        public let sigkillGrace: TimeInterval

        public init(sigkillGrace: TimeInterval = 1.0) {
            self.sigkillGrace = max(0, sigkillGrace)
        }

        public var isCancelled: Bool { lock.withLock { cancelled } }

        fileprivate func attach(_ process: Process) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                activeProcess = process
                return true
            }
        }

        fileprivate func detach(_ process: Process) {
            lock.withLock {
                if activeProcess === process { activeProcess = nil }
            }
        }

        public func cancel() {
            let process: Process? = lock.withLock {
                cancelled = true
                let p = activeProcess
                activeProcess = nil
                return p
            }
            if let process {
                ProxyProbe.terminateProcess(process, sigkillGrace: sigkillGrace)
            }
        }
    }

    /// Sends `SIGTERM` to `process` and escalates to `SIGKILL` after `sigkillGrace` seconds.
    static func terminateProcess(_ process: Process, sigkillGrace: TimeInterval = 1.0) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, sigkillGrace)) {
            // `Process` tracks this child's wait state and clears `isRunning` once reaped, so the
            // check guards against signalling a recycled PID after the helper has already exited.
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    /// Runtime health check: DNS path + exit IP (`probe`).
    public func run(helper: URL?, cancellation: Cancellation? = nil) throws -> Result {
        try parse(call(.full, helper: helper, cancellation: cancellation))
    }

    /// Wizard steps 1–2: full TLS through the chain + exit IP (`probe-exit`).
    public func exitIP(helper: URL?, cancellation: Cancellation? = nil) throws -> Result {
        try parse(call(.exit, helper: helper, cancellation: cancellation))
    }

    /// Wizard step 3: guest DNS path through the upstream (`probe-dns`).
    public func dnsCheck(helper: URL?, cancellation: Cancellation? = nil) throws {
        _ = try call(.dns, helper: helper, cancellation: cancellation)
    }

    /// JSON request for nethelper (stdin only — credentials never reach argv).
    private func request(timeout: TimeInterval) throws -> Data {
        var req: [String: Any] = ["proxy": "\(proxy.ipv4):\(proxy.port)", "timeout_ms": Int(timeout * 1000)]
        if let u = proxy.user { req["auth"] = ["username": u, "password": proxy.pass ?? ""] }
        return try JSONSerialization.data(withJSONObject: req)
    }

    private func call(_ command: Command, helper: URL?, cancellation: Cancellation? = nil) throws -> Data {
        guard IPv4.isLiteral(proxy.ipv4) else { throw ProbeError.notIPv4 }
        guard let helper else { throw ProbeError.helperMissing }
        let defaultTime: TimeInterval = command == .full ? 20 : 10
        let maximum: TimeInterval = command == .full ? 30 : 15
        let budget = min(max(timeoutOverride ?? defaultTime, 1), maximum)
        let (status, out, err) = try Self.runHelper(
            helper, args: [command.rawValue], stdin: request(timeout: budget), timeout: budget + 5,
            sigkillGrace: cancellation?.sigkillGrace ?? 1.0, cancellation: cancellation
        )
        // nethelper prints fixed messages only (never request fields); classified, capped.
        guard status == 0 else { throw ProbeError.nethelper(NetHelperFailure(stderr: err, status: status)) }
        return out
    }

    private func parse(_ out: Data) throws -> Result {
        guard let o = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
              let ip = o["ip"] as? String, !ip.isEmpty else { throw ProbeError.helper("输出格式错误") }
        let latency = (o["latency_ms"] as? NSNumber)?.intValue ?? 0
        let rawCC = (o["country_code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let countryCode = rawCC.flatMap { cc -> String? in
            cc.utf8.count == 2 && cc.utf8.allSatisfy({ (65...90).contains($0) }) ? cc : nil
        }
        let timezone = GeoTimeZone.validated(o["timezone"] as? String)
        return Result(ip: ip, location: (o["location"] as? String) ?? "", isp: (o["isp"] as? String) ?? "",
                      latencyMs: latency, countryCode: countryCode, timezone: timezone)
    }

    /// Runs `binary args…` with `stdin`, a minimal environment, a hard wall-clock limit, and
    /// optional external cancellation (`SIGTERM` escalating to `SIGKILL` after `sigkillGrace`).
    public static func runHelper(_ binary: URL, args: [String], stdin: Data, timeout: TimeInterval,
                                 sigkillGrace: TimeInterval = 1.0,
                                 cancellation: Cancellation? = nil) throws -> (Int32, Data, Data) {
        if cancellation?.isCancelled == true { throw CancellationError() }
        let p = Process()
        p.executableURL = binary
        p.arguments = args
        p.environment = ["PATH": "/usr/bin:/bin"]
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = errPipe
        do { try p.run() } catch { throw ProbeError.helper("无法运行 cch-nethelper：\(error.localizedDescription)") }
        if let cancellation, !cancellation.attach(p) {
            Self.terminateProcess(p, sigkillGrace: sigkillGrace)
            try? inPipe.fileHandleForWriting.close()
            p.waitUntilExit()
            throw CancellationError()
        }
        defer { cancellation?.detach(p) }
        let killer = DispatchWorkItem { Self.terminateProcess(p, sigkillGrace: sigkillGrace) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        defer { killer.cancel() }
        try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
        try? inPipe.fileHandleForWriting.close()
        var err = Data()
        let errDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            err = (try? errPipe.fileHandleForReading.readToEnd()) ?? Data()
            errDone.signal()
        }
        let out: Data
        do {
            out = try outPipe.fileHandleForReading.readToEnd() ?? Data()
        } catch {
            errDone.wait()
            p.waitUntilExit()
            if cancellation?.isCancelled == true { throw CancellationError() }
            throw error
        }
        errDone.wait()
        p.waitUntilExit()
        if cancellation?.isCancelled == true { throw CancellationError() }
        if p.terminationReason == .uncaughtSignal { throw ProbeError.timeout }
        return (p.terminationStatus, out, err)
    }
}

/// The wizard's three checks, in display order.
public enum NodeCheckStep: Int, CaseIterable, Sendable {
    /// `probe-exit`: complete TLS handshake (verified certificate) through the whole chain.
    case connectivity = 0
    /// Two more `probe-exit` runs: the same, non-reserved exit IP three times.
    case stableIP = 1
    /// `probe-dns`: gateway-path DNS (TCP 8.8.8.8:53 via the node) answers with public addresses.
    case dns = 2

    public var title: String {
        switch self {
        case .connectivity: return "连接网络"
        case .stableIP: return "固定 IP"
        case .dns: return "网址解析"
        }
    }
}

/// One step's display state. `notRun` is final: the check was never executed because an earlier one failed.
public enum NodeCheckState: Equatable, Sendable {
    case waiting, running, ok(String), failed(String), notRun

    public var label: String {
        switch self {
        case .waiting: return "等待"
        case .running: return "检测中…"
        case .ok(let s), .failed(let s): return s
        case .notRun: return "未执行"
        }
    }

    public var isFailed: Bool { if case .failed = self { return true }; return false }
}

/// Wizard failure attribution: which step a failure belongs to, and the resulting row states.
public enum NodeCheckReport {
    /// The step whose check actually failed. Each step runs its own nethelper command, so a failure
    /// belongs to the running step — never to a later row that has not run (step 3 only runs probe-dns).
    /// Exceptions in step 1's `probe-exit`: an HTTP-level lookup failure (`exit_lookup_failed`) means the
    /// TLS chain worked, and a reserved / fake-ip exit (`dns_hijack_fake_ip`) is a bad exit IP — both
    /// are step 2's (出口 IP).
    public static func step(for error: Error, during current: NodeCheckStep) -> NodeCheckStep {
        guard case .nethelper(let f)? = error as? ProxyProbe.ProbeError else { return current }
        switch f.kind {
        case .exitLookup where current == .connectivity, .dnsHijack where current == .connectivity: return .stableIP
        default: return current
        }
    }

    /// Outcome of runtime failure refinement using a single Xray child's strong outbound evidence.
    public enum RuntimeRefinementKind: Equatable, Sendable {
        case unchanged
        case tlsHandshake
        case socksAccountRejected
        case socksAuthMethodUnsupported
    }

    public struct RuntimeRefinement: Sendable {
        public let error: Error
        public let kind: RuntimeRefinementKind

        public init(error: Error, kind: RuntimeRefinementKind) {
            self.error = error
            self.kind = kind
        }
    }

    /// Xray's SOCKS inbound answers CONNECT before dialing, so a REALITY/TLS failure to the node reaches
    /// nethelper only as a closed stream (`upstream_connect_failed`). When the same attempt's Xray
    /// categories prove a handshake failure, report that instead.
    public static func refine(_ error: Error, xrayFailures: [String]) -> Error {
        guard case .nethelper(var f)? = error as? ProxyProbe.ProbeError else { return error }
        if f.kind == .tlsHandshake {
            guard xrayFailures.contains(XrayDiagnostics.realityValidationFailureLabel) else { return error }
            f.code = "tls_handshake_failed"
            f.message = NetHelperFailure.realityValidationMessage
            return ProxyProbe.ProbeError.nethelper(f)
        }
        guard f.kind == .upstreamConnect,
              xrayFailures.contains(where: { $0.contains("REALITY") || $0.contains("TLS") }) else { return error }
        f.kind = .tlsHandshake
        f.code = "tls_handshake_failed"
        if xrayFailures.contains(XrayDiagnostics.realityValidationFailureLabel) {
            f.message = NetHelperFailure.realityValidationMessage
        } else {
            f.message = "上游连接在 TLS/REALITY 握手阶段失败"
        }
        return ProxyProbe.ProbeError.nethelper(f)
    }

    /// Whether a runtime probe error is an eligible ordinary failure (`.upstreamConnect` or `.dnsProbe`)
    /// that may be refined with strong outbound SOCKS5 diagnostics from the same Xray child.
    public static func canRefineForRuntimeSocks(_ error: Error) -> Bool {
        guard case .nethelper(let failure)? = error as? ProxyProbe.ProbeError else { return false }
        return failure.kind == .upstreamConnect || failure.kind == .dnsProbe
    }

    /// Explicit runtime refinement using strong outbound SOCKS5 evidence from the current Xray child.
    /// Does not alter wizard `refine(_:xrayFailures:)` defaults. Native terminal failures (`dnsHijack`,
    /// native `proxyAuth`, `config`, `.helperMissing`, etc.) and TLS/REALITY mixed evidence always take
    /// priority and never trigger SOCKS auth refinement. When refining, the old helper message is replaced
    /// so stale connect/DNS text never contaminates the resulting error or diagnostics code.
    public static func refineForRuntime(
        _ error: Error,
        xrayFailures: [String],
        strongEvidence: Set<XrayDiagnostics.StrongEvidence>
    ) -> RuntimeRefinement {
        guard case .nethelper(var f)? = error as? ProxyProbe.ProbeError,
              f.kind == .upstreamConnect || f.kind == .dnsProbe else {
            return RuntimeRefinement(error: error, kind: .unchanged)
        }
        let hasTLSEvidence = xrayFailures.contains(where: { $0.contains("REALITY") || $0.contains("TLS") })
        if hasTLSEvidence {
            guard f.kind == .upstreamConnect else {
                return RuntimeRefinement(error: error, kind: .unchanged)
            }
            f.kind = .tlsHandshake
            f.code = "tls_handshake_failed"
            f.message = "上游连接在 TLS/REALITY 握手阶段被关闭"
            return RuntimeRefinement(error: ProxyProbe.ProbeError.nethelper(f), kind: .tlsHandshake)
        }
        if strongEvidence.contains(.socksAccountRejected) {
            f.kind = .proxyAuth
            f.code = "proxy_auth_failed"
            f.message = "代理拒绝了用户名或密码"
            return RuntimeRefinement(error: ProxyProbe.ProbeError.nethelper(f), kind: .socksAccountRejected)
        }
        if strongEvidence.contains(.socksAuthMethodUnsupported) {
            f.kind = .config
            f.code = "proxy_auth_method_unsupported"
            f.message = "代理不支持当前认证方式"
            return RuntimeRefinement(error: ProxyProbe.ProbeError.nethelper(f), kind: .socksAuthMethodUnsupported)
        }
        return RuntimeRefinement(error: error, kind: .unchanged)
    }

    /// Short red label for the failed row.
    public static func label(for error: Error) -> String {
        switch error as? ProxyProbe.ProbeError {
        case .nethelper(let f)?: return f.title
        case .timeout?: return "超时"
        case .helperMissing?: return "缺少组件"
        default: return "失败"
        }
    }

    /// States after a failure at `failed`: earlier successes stay, the failed row is red, and every
    /// other row (including a row that was running when the failure struck) is `notRun`.
    public static func states(_ current: [NodeCheckState], failedAt failed: NodeCheckStep, label: String) -> [NodeCheckState] {
        current.enumerated().map { i, s in
            if i == failed.rawValue { return .failed(label) }
            if case .ok = s { return s }
            return .notRun
        }
    }

    /// Full multi-line message for the error bar (complete text, selectable).
    public static func message(for error: Error, at step: NodeCheckStep, xrayDiagnostics: [String] = []) -> String {
        var lines = ["「\(step.title)」未通过：\(error)"]
        if !xrayDiagnostics.isEmpty {
            let reasons = xrayDiagnostics.map(XrayDiagnostics.wizardDisplayReason(for:))
            lines.append("详细原因：" + reasons.joined(separator: "、"))
        }
        return lines.joined(separator: "\n")
    }
}

public enum NodeCheckError: Error, Equatable, CustomStringConvertible {
    case unstableIP([String])
    /// The reported exit is in the gateway's reserved table (fake-ip / private): guest traffic would be refused.
    case reservedExit(String)
    public var description: String {
        switch self {
        case .unstableIP(let ips):
            return "每次测出的 IP 都不同（\(ips.joined(separator: " / "))），这是轮换 IP。请换用固定 IP 的网络。"
        case .reservedExit(let ip):
            return "测出的 IP \(ip) 不是公网地址，通常是本机网络工具开了 fake-ip。请关闭 fake-ip，或换用远程网络。"
        }
    }
}
