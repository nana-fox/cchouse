import CCHCore
import Darwin
import Foundation

/// Where the upstream SOCKS5 for the gateway comes from.
struct UpstreamEndpoint: Equatable {
    var ipv4: String
    var port: UInt16
    var user: String?
    var pass: String?

    var probeEndpoint: ProxyProbe.Endpoint { .init(ipv4: ipv4, port: port, user: user, pass: pass) }
}

/// Locates the helper binaries. Never falls back to a direct path.
/// Release builds trust only the binaries sealed in the .app bundle (`Contents/Resources/bin`);
/// Debug builds additionally honor `CCH_XRAY` / `CCH_NETHELPER` and Homebrew for development.
enum Helpers {
    static func candidates(_ name: String, env: String,
                           environment: [String: String] = ProcessInfo.processInfo.environment,
                           bundle: Bundle = .main) -> [String] {
        var out: [String] = []
        #if DEBUG
        if let p = environment[env], !p.isEmpty { out.append(p) }
        #endif
        if let res = bundle.resourceURL?.appendingPathComponent("bin/\(name)").path { out.append(res) }
        #if DEBUG
        if let exe = bundle.executableURL?.deletingLastPathComponent().appendingPathComponent(name).path { out.append(exe) }
        out += ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
        #endif
        return out
    }

    static func find(_ name: String, env: String) -> URL? {
        let fm = FileManager.default
        return candidates(name, env: env).lazy.map { URL(fileURLWithPath: $0) }.first { fm.isExecutableFile(atPath: $0.path) }
    }

    static var xray: URL? { find("xray", env: "CCH_XRAY") }
    static var nethelper: URL? { find("cch-nethelper", env: "CCH_NETHELPER") }

    /// Picks a free loopback port (bind :0, read, close).
    static func freeLoopbackPort() -> UInt16? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0
            }
        }
        return ok ? UInt16(bigEndian: addr.sin_port) : nil
    }
}

/// `cch-nethelper xray-config` — stdin `{"exit":"<uri>","front":"<uri>|null","listen_port":N,"user":"..","pass":".."}`,
/// stdout Xray JSON; exit≠0 (fixed, classified stderr) on any invariant violation. The only producer of
/// Xray configs: the Swift side re-validates the invariants and only swaps in the diagnostics log level.
enum NetHelper {
    static func xrayConfig(binary: URL, secret: ProxySecret, inbound: XrayConfig.Inbound) throws -> Data {
        let req: [String: Any] = ["exit": secret.exit, "front": secret.front ?? NSNull(), "listen_port": Int(inbound.port),
                                  "user": inbound.user, "pass": inbound.pass]
        let (status, out, err) = try ProxyProbe.runHelper(binary, args: ["xray-config"],
                                                          stdin: try JSONSerialization.data(withJSONObject: req), timeout: 10)
        guard status == 0 else { throw ProxyProbe.ProbeError.nethelper(NetHelperFailure(stderr: err, status: status)) }
        guard let obj = try? JSONSerialization.jsonObject(with: out) as? [String: Any] else {
            throw XrayConfig.BuildError.invalid("cch-nethelper 输出格式错误")
        }
        try XrayConfig.validate(obj)
        let patched = XrayConfig.withDiagnosticsLogging(obj)
        try XrayConfig.validate(patched)
        return try JSONSerialization.data(withJSONObject: patched, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

/// One Xray child per account: loopback-only SOCKS inbound with one-time credentials.
/// The config (containing node secrets) is passed on stdin and never written to disk.
/// Thread-safe: `start`/`stop` run on the account's net queue, the termination handler on Foundation's queue.
final class XraySupervisor: @unchecked Sendable {
    enum Failure: Error, CustomStringConvertible {
        case missingBinary, noPort, startTimeout, exited(Int32)
        var description: String {
            switch self {
            case .missingBinary:
                #if DEBUG
                return "未找到内置 xray（请用 app/scripts/build-app.sh 构建完整的 cchouse.app）"
                #else
                return "应用内置网络组件缺失，请重新安装 cchouse。"
                #endif
            case .noPort: return "无法分配本地通信端口，请重试"
            case .startTimeout: return "网络组件启动超时，请重试"
            case .exited(let c): return "网络组件异常退出（错误码 \(c)），请重试"
            }
        }
    }

    /// Every live Xray child of this process, so a forced exit (TerminationSignals) can kill them
    /// from any thread without touching the per-account supervisors.
    private static let childLock = NSLock()
    nonisolated(unsafe) private static var children: Set<pid_t> = []

    static func killAllChildren() {
        let pids = childLock.withLock { () -> Set<pid_t> in let c = children; children.removeAll(); return c }
        for pid in pids { kill(pid, SIGKILL) }
    }

    static var liveChildren: Set<pid_t> { childLock.withLock { children } }

    static func track(_ pid: pid_t) { _ = childLock.withLock { children.insert(pid) } }
    private static func untrack(_ pid: pid_t) { _ = childLock.withLock { children.remove(pid) } }

    /// Per-child handle returned by `startSession`, pinning async probe callbacks to the exact
    /// launched Xray child's `XrayDiagnosticLog` rather than reading mutable `supervisor.diagnostics`.
    struct LaunchSession: Sendable {
        let endpoint: UpstreamEndpoint
        let diagnostics: XrayDiagnosticLog
        let isCurrent: @Sendable () -> Bool
    }

    private let lock = NSLock()
    private var child: (process: Process, sessionID: UUID, onUnexpectedExit: ((Int32) -> Void)?)?
    private var _endpoint: UpstreamEndpoint?
    var endpoint: UpstreamEndpoint? { lock.withLock { _endpoint } }
    private let logURL: URL
    private var _diagnostics: XrayDiagnosticLog?
    private var _onDiagnosticsUpdated: (@Sendable () -> Void)?
    /// Called off-lock when a new child starts or records a categorized failure.
    var onDiagnosticsUpdated: (@Sendable () -> Void)? {
        get { lock.withLock { _onDiagnosticsUpdated } }
        set { lock.withLock { _onDiagnosticsUpdated = newValue } }
    }
    /// True only while the exact child identified by `sessionID` is still the active supervised child.
    func isCurrentSession(_ sessionID: UUID) -> Bool {
        lock.withLock { child?.sessionID == sessionID && _diagnostics?.sessionID == sessionID }
    }

    /// Failure categories the current / last child reported (labels only).
    var diagnostics: [String] { lock.withLock { _diagnostics }?.failures ?? [] }
    /// Categorized recent failure counts within the current child's 60s in-memory sliding window.
    var recentFailures: XrayDiagnostics.RecentFailureSummary {
        lock.withLock { _diagnostics }?.recentFailures() ?? .empty
    }
    /// Seconds remaining until the current child's degraded flag expires (nil when not degraded).
    var degradedTimeRemaining: TimeInterval? {
        lock.withLock { _diagnostics }?.degradedTimeRemaining()
    }
    /// Clears any active degraded latch on the current child and advances its alert baseline so
    /// pre-online / superseded failures cannot trigger post-online degraded banners.
    func resetDegradedWindow() {
        lock.withLock { _diagnostics }?.resetDegradedWindow()
    }
    /// Entered per launched child, left once its exit line is in the log.
    private let finishing = DispatchGroup()

    /// `run/xray-<owner>.pid` (0600): `<pid>\n<start sec>.<start usec>\n<executable path>\n`. Lets the next
    /// launch reap a child orphaned by a crash or SIGKILL of the app (`reapOrphans`), and only that
    /// exact process instance (pid + kernel start time + executable path).
    private let pidfileURL: URL?

    init(logURL: URL, pidfile: URL? = nil) { self.logURL = logURL; self.pidfileURL = pidfile }

    static func pidfile(runDir: URL, owner: String) -> URL { runDir.appendingPathComponent("xray-\(owner).pid") }

    private func writePidfile(_ p: Process) {
        guard let url = pidfileURL, let id = Self.identity(of: p.processIdentifier) else { return }
        try? FileOps.writeAtomically(Data(id.pidfileText.utf8), to: url, mode: 0o600)
    }

    private func removePidfile(for pid: pid_t) {
        guard let url = pidfileURL, let rec = Self.readPidfile(url), rec.pid == pid else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// One process *instance*: a reused pid has a different kernel start time.
    struct ProcessIdentity: Equatable {
        var pid: pid_t
        var startSec: UInt64
        var startUsec: UInt64
        var path: String

        var pidfileText: String { "\(pid)\n\(startSec).\(startUsec)\n\(path)\n" }
    }

    /// Parses the 3-line pidfile. Pre-identity 2-line files (no start time) are rejected: never killed.
    static func readPidfile(_ url: URL) -> ProcessIdentity? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 3, let pid = pid_t(lines[0]), pid > 1, !lines[2].isEmpty else { return nil }
        let start = lines[1].split(separator: ".", omittingEmptySubsequences: false)
        guard start.count == 2, let sec = UInt64(start[0]), let usec = UInt64(start[1]), sec > 0 else { return nil }
        return ProcessIdentity(pid: pid, startSec: sec, startUsec: usec, path: lines[2])
    }

    /// Executable path of a live pid (nil if gone or not inspectable).
    static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }

    /// Kernel start time of a live pid (`proc_pidinfo` PROC_PIDTBSDINFO `pbi_start_tvsec/usec`).
    static func startTime(_ pid: pid_t) -> (sec: UInt64, usec: UInt64)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (info.pbi_start_tvsec, info.pbi_start_tvusec)
    }

    /// The live identity of `pid` (nil if it is gone or not inspectable).
    static func identity(of pid: pid_t) -> ProcessIdentity? {
        guard let start = startTime(pid), let path = executablePath(pid) else { return nil }
        return ProcessIdentity(pid: pid, startSec: start.sec, startUsec: start.usec, path: path)
    }

    /// pid, start time and executable path all still match the record.
    static func stillMatches(_ rec: ProcessIdentity) -> Bool { identity(of: rec.pid) == rec }

    /// Launch-time cleanup: kills Xray processes recorded in `run/xray-*.pid` by a previous app
    /// instance, but only if the pid still runs the *same* `xray` binary (never a reused pid), then
    /// removes the pidfiles. Returns the pids that were killed.
    @discardableResult
    static func reapOrphans(runDir: URL) -> [pid_t] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: runDir.path) else { return [] }
        var killed: [pid_t] = []
        for name in names where name.hasPrefix("xray-") && name.hasSuffix(".pid") {
            let url = runDir.appendingPathComponent(name)
            defer { try? fm.removeItem(at: url) }
            guard let rec = readPidfile(url), !liveChildren.contains(rec.pid),
                  (rec.path as NSString).lastPathComponent == "xray",
                  stillMatches(rec) else { continue }
            kill(rec.pid, SIGTERM)
            let deadline = Date().addingTimeInterval(1)
            while stillMatches(rec) && Date() < deadline { usleep(20_000) }
            // Re-verified right before SIGKILL: the pid may have exited and been reused meanwhile.
            if stillMatches(rec) { kill(rec.pid, SIGKILL) }
            killed.append(rec.pid)
        }
        if !killed.isEmpty { NSLog("cchouse: reaped %d orphaned xray process(es)", killed.count) }
        return killed
    }

    deinit { stop() }

    var isRunning: Bool { lock.withLock { child?.process }?.isRunning ?? false }

    func start(secret: ProxySecret, onUnexpectedExit: ((Int32) -> Void)? = nil) throws -> UpstreamEndpoint {
        try startSession(secret: secret, onUnexpectedExit: onUnexpectedExit).endpoint
    }

    func startSession(secret: ProxySecret, onUnexpectedExit: ((Int32) -> Void)? = nil) throws -> LaunchSession {
        stop()
        guard let xray = Helpers.xray else { throw Failure.missingBinary }
        guard let port = Helpers.freeLoopbackPort() else { throw Failure.noPort }
        let inbound = XrayConfig.Inbound.random(port: port)
        guard let helper = Helpers.nethelper else { throw ProxyProbe.ProbeError.helperMissing }
        let config = try NetHelper.xrayConfig(binary: helper, secret: secret, inbound: inbound)

        let p = Process()
        p.executableURL = xray
        p.arguments = ["run", "-format", "json", "-config", "stdin:"]
        p.environment = ["PATH": "/usr/bin:/bin", "XRAY_LOCATION_ASSET": xray.deletingLastPathComponent().path]
        let diag = try launch(p, config: config, onUnexpectedExit: onUnexpectedExit)

        // Wait for the loopback listener.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if !p.isRunning { throw Failure.exited(p.terminationStatus) }
            if Self.canConnect(port: port) {
                let ep = UpstreamEndpoint(ipv4: "127.0.0.1", port: port, user: inbound.user, pass: inbound.pass)
                lock.withLock { if child?.process === p { _endpoint = ep } }
                let sessionID = diag.sessionID
                return LaunchSession(endpoint: ep, diagnostics: diag) { [weak self] in
                    self?.isCurrentSession(sessionID) ?? false
                }
            }
            usleep(50_000)
        }
        stop()
        throw Failure.startTimeout
    }

    /// Runs `p` as the supervised child: output is drained into the diagnostics log, `config` goes in on
    /// stdin, and an exit that `stop()` did not cause reports `onUnexpectedExit`. Tests launch stand-ins.
    @discardableResult
    func launch(_ p: Process, config: Data, onUnexpectedExit: ((Int32) -> Void)? = nil) throws -> XrayDiagnosticLog {
        let stdin = Pipe()
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        p.standardInput = stdin
        // Xray may echo config fragments (UUIDs, keys, passwords in any escaping) on errors: its output
        // is read through a Pipe and only fixed category labels are logged (XrayDiagnosticLog).
        // A new log replaces the file, so the previous child's exit line must land first. If its
        // termination handler is still busy after 1.5 s, append to the same file instead: own parser
        // state (partial lines never mix), shared byte cap, and no write hits an unlinked inode.
        let previous = lock.withLock { _diagnostics }
        let onFailureRecorded: @Sendable () -> Void = { [weak self] in
            self?.onDiagnosticsUpdated?()
        }
        let diag: XrayDiagnosticLog
        if finishing.wait(timeout: .now() + 1.5) == .timedOut, let previous {
            diag = previous.forkAppending()
        } else {
            launchHook?(.beforeLogReplace)
            diag = try XrayDiagnosticLog(url: logURL, onFailureRecorded: onFailureRecorded)
        }
        lock.withLock { _diagnostics = diag }
        onDiagnosticsUpdated?()
        let output = Pipe()
        p.standardOutput = output; p.standardError = output
        let drained = DispatchSemaphore(value: 0)
        output.fileHandleForReading.readabilityHandler = { h in
            var buf = [UInt8](repeating: 0, count: 16_384)
            var n: Int
            repeat { n = Darwin.read(h.fileDescriptor, &buf, buf.count) } while n < 0 && errno == EINTR
            if n > 0 {
                diag.feed(Data(buf.prefix(n)))
            } else if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK) {
                h.readabilityHandler = nil
                drained.signal()
            }
        }
        let finishing = finishing
        p.terminationHandler = { [weak self] proc in
            Self.untrack(proc.processIdentifier)
            // Revoke first (≤1 s floor): the diagnostics drain below can take its full second.
            if let self {
                let callback = self.lock.withLock { () -> ((Int32) -> Void)? in
                    guard let child = self.child, child.process === proc else { return nil }
                    self.child = nil; self._endpoint = nil
                    return child.onUnexpectedExit
                }
                callback?(proc.terminationStatus)
                self.removePidfile(for: proc.processIdentifier)
            }
            _ = drained.wait(timeout: .now() + 1) // let the last output in before the exit line
            diag.finish(status: proc.terminationStatus)
            finishing.leave()
        }
        // Register the process and its generation's callback together, before run() can report an exit.
        lock.withLock { child = (p, diag.sessionID, onUnexpectedExit); _endpoint = nil }
        launchHook?(.beforeRun)
        finishing.enter()
        do {
            try p.run()
        } catch {
            finishing.leave()
            lock.withLock { if child?.process === p { child = nil } }
            throw error
        }
        Self.track(p.processIdentifier)
        writePidfile(p)
        if !p.isRunning { Self.untrack(p.processIdentifier) } // died before it was tracked
        var stdinWriteError: Error?
        if !config.isEmpty {
            do {
                try stdin.fileHandleForWriting.write(contentsOf: config)
            } catch {
                stdinWriteError = error
            }
        }
        try? stdin.fileHandleForWriting.close()
        if let stdinWriteError {
            // The kernel tears down a fast-exiting child's fds slightly before Foundation flips
            // `p.isRunning` to false; wait briefly so EPIPE maps cleanly to `Failure.exited`.
            if p.isRunning {
                let deadline = Date().addingTimeInterval(0.5)
                while p.isRunning && Date() < deadline { usleep(5_000) }
            }
            if !p.isRunning {
                Self.untrack(p.processIdentifier)
                removePidfile(for: p.processIdentifier)
                lock.withLock { if child?.process === p { child = nil; _endpoint = nil } }
                throw Failure.exited(p.terminationStatus)
            }
            // The child stayed alive without reading its config: halt it so no orphan leaks.
            lock.withLock { if child?.process === p { child = nil; _endpoint = nil } }
            halt(p)
            throw stdinWriteError
        }
        launchHook?(.afterRun)
        // A stop() that took `p` before run() had nothing to terminate: halt the late start here.
        if lock.withLock({ child?.process !== p }) { halt(p) }
        return diag
    }

    enum LaunchPoint { case beforeLogReplace, beforeRun, afterRun }
    /// Tests only: runs on the launching thread at these points, before launch returns.
    var launchHook: ((LaunchPoint) -> Void)?

    func stop() {
        let taken: Process? = lock.withLock {
            let p = child?.process
            child = nil; _endpoint = nil
            return p
        }
        guard let p = taken else { return }
        halt(p)
    }

    /// SIGTERM, up to 1 s for a clean exit, then SIGKILL; forgets the pid either way.
    private func halt(_ p: Process) {
        if p.isRunning {
            p.terminate()
            let deadline = Date().addingTimeInterval(1)
            while p.isRunning && Date() < deadline { usleep(20_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        Self.untrack(p.processIdentifier)
        removePidfile(for: p.processIdentifier)
    }

    static func canConnect(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1"); addr.sin_port = port.bigEndian
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }
}

/// Every upstream — including single-hop numeric-IPv4 SOCKS5 — runs through a supervised Xray child
/// (M2a): one code path, uniform physical-NIC binding of the first hop by cch-nethelper.
enum Upstream {
    static func start(_ secret: ProxySecret, with xray: XraySupervisor) throws -> UpstreamEndpoint {
        try xray.start(secret: secret)
    }
}
