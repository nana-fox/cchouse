import AppKit
import CCHCore
import SwiftUI

struct AccountStatusSpec: Equatable {
    enum Dot: String, Encodable {
        case neutral, online, degraded, disconnected

        var sidebarColor: Color {
            switch self {
            case .neutral: Palette.grayDot
            case .online: Palette.green
            case .degraded: Palette.amber
            case .disconnected: Palette.red
            }
        }

        var statusBarColor: NSColor {
            switch self {
            case .neutral: .systemGray
            case .online: .systemGreen
            case .degraded: .systemOrange
            case .disconnected: .systemRed
            }
        }
    }

    let dot: Dot
    let halo: Bool
    let short: String
    let long: String
    let menuText: String

    static func derive(vmState: AccountRuntime.VMState, phase: AccountPhase, mode: NetworkMode,
                       pendingBinding: Bool = false, probe: AccountConfig.Probe? = nil, awaitingStartup: Bool = false,
                       startupFailed: Bool = false, connecting: Bool = false, verifyingExit: Bool = false,
                       networkDegraded: Bool = false, stopFailed: Bool = false) -> Self {
        let power = PowerControlSpec(vmState: vmState, awaitingGuest: awaitingStartup, stopFailed: stopFailed)
        if let progress = power.progress { return neutral(progress, long: power.progressDetail) }
        if startupFailed { return neutral("未响应") }
        if verifyingExit { return neutral("正在核对出口…") }
        if connecting { return neutral("正在连接…") }

        let network = networkLabel(mode: mode, pendingBinding: pendingBinding, probe: probe)
        switch phase {
        case .stopped:
            return neutral(AccountPhase.stopped.label, long: "\(network) · \(AccountPhase.stopped.label)",
                           menu: pendingBinding ? network : AccountPhase.stopped.label)
        case .offline:
            return neutral("已就绪 · \(AccountPhase.offline.label)", menu: "运行中")
        case .pausedDisconnected:
            let text = AccountPhase.pausedDisconnected.label
            return .init(dot: .disconnected, halo: false, short: text, long: text, menuText: text)
        case .online:
            guard mode != .fixedNode || (!pendingBinding && probe != nil) else {
                return neutral(network, menu: pendingBinding ? network : "运行中")
            }
            if mode == .fixedNode, networkDegraded {
                let text = "\(network) · 连接不稳定"
                return .init(dot: .degraded, halo: false, short: text, long: text, menuText: "连接不稳定")
            }
            return .init(dot: .online, halo: true, short: network, long: network, menuText: "运行中")
        }
    }

    static func statusBarTitle(_ accounts: [(name: String, status: Self)]) -> (text: String, dot: Dot) {
        if let first = accounts.first(where: { $0.status.dot == .disconnected }) {
            return ("\(first.name) \(first.status.short)", first.status.dot)
        }
        let online = accounts.filter { $0.status.dot == .online || $0.status.dot == .degraded }.count
        let hasDegraded = accounts.contains { $0.status.dot == .degraded }
        return ("\(online) 个环境在线", hasDegraded ? .degraded : (online > 0 ? .online : .neutral))
    }

    static func networkLabel(mode: NetworkMode, pendingBinding: Bool, probe: AccountConfig.Probe?) -> String {
        switch mode {
        case .offline: return AccountPhase.offline.label
        case .hostDirect: return "本机网络"
        case .fixedNode:
            if pendingBinding { return "待绑定网络" }
            guard let probe else { return "未检测" }
            return usableLocation(probe.location) ?? "位置未知"
        }
    }

    // The probe returns either a country code or "city, CC". Never infer a country from a city.
    static func flag(for location: String) -> String? {
        guard let code = location.components(separatedBy: ",").last?.trimmingCharacters(in: .whitespaces),
              code.utf8.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) }),
              Locale.Region.isoRegions.contains(Locale.Region(code)) else { return nil }
        return code.unicodeScalars.compactMap { UnicodeScalar(0x1F1E6 + $0.value - 65) }.map(String.init).joined()
    }

    private static func usableLocation(_ location: String) -> String? {
        let city = location.split(separator: ",", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return city.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func neutral(_ short: String, long: String? = nil, menu: String? = nil) -> Self {
        .init(dot: .neutral, halo: false, short: short, long: long ?? short, menuText: menu ?? short)
    }
}

extension AccountRuntime {
    var accountStatus: AccountStatusSpec {
        // The running VM can still be offline after a hot binding.
        let activeMode = vmState == .running ? bootedMode ?? mode : mode
        let phase = self.phase
        let networkDisplay = fixedNetworkDisplayState
        return .derive(vmState: vmState, phase: phase, mode: activeMode,
                       pendingBinding: NodeWizard.needsBinding(self), probe: displayedProbe,
                       awaitingStartup: awaitingGuestStartup, startupFailed: guestStartupError != nil,
                       connecting: networkDisplay == .connecting,
                       verifyingExit: networkDisplay == .wakeVerifying,
                       networkDegraded: networkDegraded, stopFailed: stopWedged)
    }

    var workspaceExitFlag: String? {
        guard accountStatus.dot == .online, (bootedMode ?? mode) == .fixedNode,
              let location = displayedProbe?.location else { return nil }
        return AccountStatusSpec.flag(for: location)
    }

    var workspaceSidebarStatus: String { accountStatus.long }
    var workspaceToolbarStatus: String { accountStatus.short }
    var workspaceStatusDot: Color { accountStatus.dot.sidebarColor }
    var workspaceStatusHalo: Bool { accountStatus.halo }

    var startupStatusLabel: String? {
        guard awaitingGuestStartup || guestStartupError != nil else { return nil }
        return accountStatus.short
    }
}
