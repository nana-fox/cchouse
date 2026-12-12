import CCHCore
import CCHGateway
import Foundation

/// Runs the host checks through a temporary Xray child and cch-nethelper.
struct NodeProbeRunner: Sendable {
    struct Failure: LocalizedError {
        let step: NodeCheckStep
        let label: String
        let message: String

        var errorDescription: String? { message }
    }

    let pidfileOwner: String

    /// Runs blocking helper commands off the main actor and stops the temporary upstream on cancellation.
    func run(secret: ProxySecret, runDir: URL,
             helper: URL? = Helpers.nethelper,
             startUpstream: (ProxySecret, XraySupervisor) throws -> UpstreamEndpoint = Upstream.start,
             onStep: @MainActor (NodeCheckStep, NodeCheckState) -> Void = { _, _ in }) async throws -> ProxyProbe.Result {
        try Task.checkCancellation()
        // A per-run suffix keeps overlapping checks and account supervisors from sharing files.
        let owner = "\(pidfileOwner)-\(UUID().uuidString)"
        let logURL = runDir.appendingPathComponent("\(owner)-xray.log")
        let xray = XraySupervisor(logURL: logURL, pidfile: XraySupervisor.pidfile(runDir: runDir, owner: owner))
        let cleanupQueue = DispatchQueue(label: "cchouse.node-probe.cleanup", qos: .userInitiated)
        let cleanup: @Sendable () -> Void = {
            xray.stop()
            _ = unlink(logURL.path)
        }
        defer { cleanupQueue.sync(execute: cleanup) }

        func diagnostics() -> [String] {
            usleep(150_000) // let Xray's last lines reach the classifier
            return xray.diagnostics
        }

        var step = NodeCheckStep.connectivity
        do {
            let endpoint = try startUpstream(secret, xray)
            let probe = Self.probe(for: endpoint.probeEndpoint)

            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let first = try Self.checkConnectivity(probe: probe, helper: helper, xrayDiagnostics: diagnostics)
                await onStep(.connectivity, .ok("\(first.latencyMs)ms"))

                step = .stableIP
                await onStep(step, .running)
                try Task.checkCancellation()
                let second = try probe.exitIP(helper: helper)
                try Task.checkCancellation()
                let last = try probe.exitIP(helper: helper)
                let ips = [first.ip, second.ip, last.ip]
                guard Set(ips).count == 1 else { throw NodeCheckError.unstableIP(ips) }
                // Same table the gateway enforces (exported by Rust). IPv6 exits aren't in its scope.
                if ReservedIPv4.parse(last.ip) != nil, ReservedIPv4.isReserved(last.ip) {
                    throw NodeCheckError.reservedExit(last.ip)
                }
                await onStep(step, .ok(last.location.isEmpty ? last.ip : last.location))

                step = .dns
                await onStep(step, .running)
                try Task.checkCancellation()
                try probe.dnsCheck(helper: helper)
                try Task.checkCancellation()
                await onStep(step, .ok("正常"))
                var summary = last
                summary.latencyMs = max(first.latencyMs, second.latencyMs, last.latencyMs)
                if summary.latencyMs != first.latencyMs {
                    await onStep(.connectivity, .ok("\(summary.latencyMs)ms"))
                }
                return summary
            } onCancel: {
                cleanupQueue.async(execute: cleanup)
            }
        } catch {
            // A cancelled task reports CancellationError before classifying a probe failure.
            try Task.checkCancellation()
            let hints = diagnostics()
            let classified = NodeCheckReport.refine(error, xrayFailures: hints)
            let failedStep = NodeCheckReport.step(for: classified, during: step)
            throw Failure(step: failedStep, label: Self.failureLabel(for: classified),
                          message: NodeCheckReport.message(for: classified, at: failedStep, xrayDiagnostics: hints))
        }
    }

    static func probe(for proxy: ProxyProbe.Endpoint) -> ProxyProbe {
        ProxyProbe(proxy: proxy, timeout: 15)
    }

    private static func failureLabel(for error: Error) -> String {
        switch error {
        case XraySupervisor.Failure.missingBinary: return "缺少检测组件"
        case XraySupervisor.Failure.startTimeout: return "检测组件启动超时"
        case is XraySupervisor.Failure: return "检测组件启动失败"
        case NodeCheckError.unstableIP: return "IP 不固定"
        case NodeCheckError.reservedExit: return "IP 不可用"
        default: return NodeCheckReport.label(for: error)
        }
    }

    static func checkConnectivity(probe: ProxyProbe, helper: URL?,
                                  xrayDiagnostics: () -> [String] = { [] }) throws -> ProxyProbe.Result {
        do {
            return try probe.exitIP(helper: helper)
        } catch let error as ProxyProbe.ProbeError {
            guard case .nethelper(let failure) = error, failure.code == "upstream_connect_failed" else { throw error }
            try Task.checkCancellation()
            // Xray may have identified a TLS failure hidden behind a closed SOCKS stream.
            let classified = NodeCheckReport.refine(error, xrayFailures: xrayDiagnostics())
            guard classified as? ProxyProbe.ProbeError == error else { throw classified }
            return try probe.exitIP(helper: helper)
        }
    }
}
