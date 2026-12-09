import CCHCore

/// Presentation only; power actions retain the existing account-operation gate.
struct WorkspaceScreenSpec: Equatable, Encodable {
    let status: String
    let englishStatus: String
    let isRunning: Bool
    let needsAttention: Bool
    let powerTitle: String
    let powerDisabledReason: String?

    static func derive(vmState: AccountRuntime.VMState, needsBinding: Bool, lifecycleRefusal: String?,
                       startupStatus: String? = nil, awaitingGuestStartup: Bool = false, disconnected: Bool = false) -> Self {
        let status: (String, String)
        if let startupStatus { status = (startupStatus, awaitingGuestStartup || vmState == .starting ? "Starting…" : "Not responding") }
        else if needsBinding { status = ("待绑定代理", "Proxy required") }
        else if disconnected { status = (AccountPhase.pausedDisconnected.label, "Network paused") }
        else {
            switch vmState {
            case .stopped: status = ("已关机", "Stopped")
            case .starting: status = ("正在启动…", "Starting…")
            case .running: status = ("运行中", "Running")
            case .stopping: status = ("正在关机…", "Stopping…")
            }
        }
        return Self(status: status.0, englishStatus: status.1,
                    isRunning: vmState == .running && !needsBinding && !disconnected && startupStatus == nil,
                    needsAttention: needsBinding || disconnected || startupStatus != nil,
                    powerTitle: PowerControlSpec.title(vmState),
                    powerDisabledReason: PowerControlSpec.disabledReason(vmState: vmState, lifecycleRefusal: lifecycleRefusal)
                        ?? (needsBinding && vmState == .stopped ? "绑定代理后即可启动" : nil))
    }

    static func usesTwoColumns(width: Double) -> Bool { width >= 580 }
}
